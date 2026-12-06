import Foundation
#if canImport(Network)
import Network
#endif

// MARK: - The pack owner (plan §6.4): the running assistant owns every download
//
// Downloads start only here: in the running assistant (skill loader, setup,
// menu, Mac app, launchers and `briglia-toolchain` over its socket), or in a
// foreground owner that `briglia toolchain install <pack>` creates when no
// assistant is reachable. Launchers never download; they ask and exit 75.
// Both kinds of owner share the store's per-pin install lock, so a pin is
// never installed twice at once.
//
// One job per pack at a time (a second request joins it). A request carries
// the asker's pin-table digest; a different table answers
// `release_mismatch` (an assistant not yet restarted after /upgrade).
// Readiness is cached for at most 60 s and dropped on publication, on
// `fix`/`remove`, on a launcher rewrite and on any `__pack-run` report; the
// cache never protects anything (§6.5).

final class PackOwner: @unchecked Sendable {
    /// The running assistant's owner (this binary's compiled pins).
    static let shared = PackOwner(table: PackPinTable.compiled)

    enum Origin: String, Codable, Sendable {
        /// A launcher found the pack missing (an explicit need: proceeds on
        /// any network).
        case launcher
        /// `briglia toolchain install`, setup-api `packs.ensure`, the menu.
        case explicit
        /// Background prefetch and lazy updates (§5.3, D9): wait while the
        /// network is constrained or expensive.
        case background
        var waitsForCheapNetwork: Bool { self == .background }
    }

    struct Answer: Equatable {
        enum State: String { case ready, installing, failed, releaseMismatch = "release_mismatch", unsupported, notInstalled = "not_installed" }
        var state: State
        var pack: String
        var phase: String?
        var percent: Int?
        var etaSeconds: Int?
        var report: PackFailureReport?
        var generation: Int?
        /// True only when this request itself started the job (a second
        /// request joins it). In-process only: never in the socket JSON.
        var startedNow = false

        var json: [String: Any] {
            var o: [String: Any] = ["state": state.rawValue, "pack": pack, "wait": "briglia-toolchain wait \(pack)"]
            if let phase { o["phase"] = phase }
            if let percent { o["percent"] = percent }
            if let etaSeconds { o["eta_seconds"] = etaSeconds }
            if let generation { o["generation"] = generation }
            if let report, let d = try? JSONEncoder().encode(report),
               let r = try? JSONSerialization.jsonObject(with: d) { o["report"] = r }
            return o
        }

        static func decode(_ o: [String: Any]) -> Answer? {
            guard let s = o["state"] as? String, let state = State(rawValue: s), let pack = o["pack"] as? String else { return nil }
            var a = Answer(state: state, pack: pack)
            a.phase = o["phase"] as? String
            a.percent = (o["percent"] as? NSNumber)?.intValue
            a.etaSeconds = (o["eta_seconds"] as? NSNumber)?.intValue
            a.generation = (o["generation"] as? NSNumber)?.intValue
            if let r = o["report"], let d = try? JSONSerialization.data(withJSONObject: r) {
                a.report = try? JSONDecoder().decode(PackFailureReport.self, from: d)
            }
            return a
        }
    }

    final class Job {
        let pack: String
        var origin: Origin
        let retryRefusal: Bool
        let startedAt = Date()
        var phase = "starting"
        var bytes: Int64 = 0
        var total: Int64 = 0
        var rateStart: (Date, Int64)?
        var result: PackInstallResult?
        /// Set by `cancel` (an explicit removal of the pack or of a pack in
        /// its closure): the job starts no further supervisor.
        var cancelled = false
        /// Stops the supervisor this job launched last (SIGTERM = cancel).
        var stopSupervisor: (() -> Void)?
        init(pack: String, origin: Origin, retryRefusal: Bool) { self.pack = pack; self.origin = origin; self.retryRefusal = retryRefusal }
    }

    let table: PackPinTable
    /// The binary the supervisor runs as (tests: the selftest binary).
    var binary: String?
    /// The supervisor's environment (tests only; nil = inherited).
    var environment: [String: String]?
    /// Where refusal notices go (§7.3): the assistant's ordered owner
    /// notice outbox. A foreground owner prints them instead.
    var refusalSink: ((String) -> Void)?
    /// Constrained/expensive network (macOS `NWPathMonitor`; never on Linux).
    var networkIsConstrained: () -> Bool = { PackNetwork.shared.isConstrained }
    /// Large downloads hold a keep-awake assertion (§6.4).
    static let keepAwakeBytes: Int64 = 20_000_000

    private let lock = NSLock()
    private let done = NSCondition()
    private var jobs: [String: Job] = [:]
    private var lastFailure: [String: (at: Date, report: PackFailureReport)] = [:]
    private var cache: [String: (at: Date, readiness: PackReadiness)] = [:]
    static let cacheSeconds: TimeInterval = 60
    /// A launcher request soon after a failed attempt answers that failure
    /// instead of starting again (an offline machine is not hammered).
    static let failureHoldSeconds: TimeInterval = 30

    init(table: PackPinTable) { self.table = table }

    // MARK: readiness (cached ≤ 60 s, never a lease)

    func readiness(_ pack: String) -> PackReadiness {
        lock.lock()
        if let c = cache[pack], Date().timeIntervalSince(c.at) < Self.cacheSeconds { lock.unlock(); return c.readiness }
        lock.unlock()
        let r = PackStore.isReady(pack, table: table)
        lock.lock(); cache[pack] = (Date(), r); lock.unlock()
        return r
    }

    /// Drops the cached readiness (nil = every pack).
    func invalidate(_ pack: String? = nil) {
        lock.lock()
        if let pack { cache[pack] = nil } else { cache.removeAll() }
        lock.unlock()
    }

    // MARK: requests

    func request(_ pack: String, pins: String, origin: Origin, retryRefusal: Bool = false) -> Answer {
        guard pins == table.digest else {
            return Answer(state: .releaseMismatch, pack: pack,
                          report: .make(pack, step: .download, cause: .release_mismatch,
                                        details: ["reason": "the running Briglia carries different pins than the program that asked (it was updated and not restarted yet)"],
                                        next: ["restart Briglia (send /restart)", "briglia toolchain install \(pack)"]))
        }
        // A report from `__pack-run` or a new need: never answer from a stale cache.
        invalidate(pack)
        lock.lock()
        if let job = jobs[pack] {
            if !origin.waitsForCheapNetwork { job.origin = origin }      // an explicit need lifts the wait
            let a = installingAnswer(job)
            lock.unlock()
            return a
        }
        lock.unlock()
        refreshLaunchersIfDue()
        // A fresh read may show a selection another process changed: the
        // record follows it (round-2 review, R4).
        recordSelections()
        var r = readiness(pack)
        // The pack itself may be ready while a dependency is not (or the
        // closure conflicts): the launcher's admission needs the whole
        // closure, so the answer does too.
        if r.isReady {
            switch PackStore.resolveClosure(pack, table: table) {
            case .ok: break
            case .failed(let rep): return Answer(state: .failed, pack: pack, report: rep)
            case .notReady(let dep, let dr):
                switch dr {
                case .notInstalled: r = .notInstalled            // ensure installs dependencies first
                default:
                    if let rep = PackRun.localReport(pack, missing: dep, dr) { return Answer(state: .failed, pack: pack, report: rep) }
                    r = .notInstalled
                }
            }
        }
        switch r {
        case .ready(let sel, _) where !sel.viaPrevious || origin == .launcher:
            return Answer(state: .ready, pack: pack, generation: sel.gen.generation)
        case .distroReady:
            return Answer(state: .ready, pack: pack)
        case .unknownPack:
            return Answer(state: .failed, pack: pack, report: .make(pack, step: .dependency, cause: .store_error,
                                                                     details: ["reason": "this Briglia has no pack called \(pack)"],
                                                                     next: ["briglia-toolchain status"]))
        case .unsupported:
            return Answer(state: .unsupported, pack: pack, report: .make(pack, step: .dependency, cause: .store_error,
                                                                          details: ["reason": "\(pack) is not available on this platform"]))
        case .distroMissing(let tools):
            return Answer(state: .failed, pack: pack, report: .distroMissing(pack, tools: tools))
        case .refused(let ref) where !retryRefusal:
            return Answer(state: .failed, pack: pack, report: .make(pack, ref: ref, step: .refused, cause: .hash_mismatch_repeated,
                                                                     details: ["reason": "an earlier download did not match its fingerprint twice"],
                                                                     userAction: "Briglia refused this download twice. Check the network, then run `briglia-toolchain retry \(pack)`.",
                                                                     next: ["briglia-toolchain retry \(pack)"]))
        case .damaged(let sel, let why):
            return Answer(state: .failed, pack: pack, report: .make(pack, ref: sel.gen.pin, step: .unpack, cause: .store_error,
                                                                     details: ["reason": "the installed version is damaged: \(why)", "generation": "g\(sel.gen.generation)"],
                                                                     next: ["briglia-toolchain fix \(pack)"]))
        default:
            break
        }
        if origin == .launcher, let f = recentFailure(pack) {
            return Answer(state: .failed, pack: pack, report: f)
        }
        // Background requests (start-up convergence, the legacy python
        // bridge on every briglia-python run) never restart a pack that
        // failed recently: an offline machine is not hammered.
        if origin == .background, let f = recentFailure(pack, hold: Self.backgroundFailureHoldSeconds) {
            return Answer(state: .failed, pack: pack, report: f)
        }
        return start(pack, origin: origin, retryRefusal: retryRefusal)
    }

    /// What a waiting caller sees: the job's progress, or the readiness.
    func status(_ pack: String) -> Answer {
        let cl = closure(of: pack)
        lock.lock()
        if let job = jobs[pack] { let a = installingAnswer(job); lock.unlock(); return a }
        // A dependency's own job or failure is this pack's too (round-2, R3).
        if let (p, job) = cl.sorted().compactMap({ p in jobs[p].map { (p, $0) } }).first {
            var a = installingAnswer(job)
            a.pack = pack
            a.phase = "\(a.phase ?? "starting") \(p)"
            lock.unlock()
            return a
        }
        let f = lastFailure[pack] ?? cl.sorted().compactMap { lastFailure[$0] }.first
        lock.unlock()
        invalidate(pack)
        defer { recordSelections() }
        let r = readiness(pack)
        // Ready means the whole dependsOn closure is (round-1 review, R3):
        // a failed dependency is not masked by the pack's own generation.
        if r.isReady {
            switch PackStore.resolveClosure(pack, table: table) {
            case .ok: break
            case .failed(let rep): return Answer(state: .failed, pack: pack, report: rep)
            case .notReady(let dep, let dr):
                if let f { return Answer(state: .failed, pack: pack, report: f.report) }
                if let rep = PackRun.localReport(pack, missing: dep, dr) { return Answer(state: .failed, pack: pack, report: rep) }
                return Answer(state: .notInstalled, pack: pack)
            }
        }
        switch r {
        case .ready(let sel, _): return Answer(state: .ready, pack: pack, generation: sel.gen.generation)
        case .distroReady: return Answer(state: .ready, pack: pack)
        case .unsupported: return Answer(state: .unsupported, pack: pack)
        default:
            if let f { return Answer(state: .failed, pack: pack, report: f.report) }
            return Answer(state: .notInstalled, pack: pack)
        }
    }

    var activePacks: [String] {
        lock.lock(); defer { lock.unlock() }
        return jobs.keys.sorted()
    }

    /// Blocks until the pack's current job ends (or `timeout`); nil when it
    /// is still running. (`finish` takes `lock`, then signals under `done`;
    /// the check below happens while holding `done`, so no end is missed.)
    func waitForJob(_ pack: String, timeout: TimeInterval) -> PackInstallResult? {
        let end = Date().addingTimeInterval(timeout)
        done.lock()
        defer { done.unlock() }
        while true {
            lock.lock()
            let running = jobs[pack] != nil
            let fin = finished[pack]
            lock.unlock()
            if !running { return fin }
            if Date() >= end { return nil }
            _ = done.wait(until: min(end, Date().addingTimeInterval(1)))
        }
    }

    private var finished: [String: PackInstallResult] = [:]

    // MARK: launchers (§6.5: rewritten when the binary or the tools change)

    /// The live launcher context; set by the assistant's startup (nil in a
    /// foreground owner, which writes no launchers).
    var launcherContext: (() -> PackLaunchers.Context)?
    private var lastLauncherSync = Date.distantPast

    /// At most once a minute, from requests and `/status`: a launcher pointing
    /// at a binary that moved, or placeholders that the developer tools made
    /// unnecessary, are brought up to date (a rewrite drops the cache).
    func refreshLaunchersIfDue() {
        lock.lock()
        guard let ctx = launcherContext, Date().timeIntervalSince(lastLauncherSync) >= 60 else { lock.unlock(); return }
        lastLauncherSync = Date()
        lock.unlock()
        let r = PackLaunchers.sync(ctx())
        if !r.written.isEmpty || !r.removed.isEmpty { invalidate() }
    }

    // MARK: jobs

    private func installingAnswer(_ job: Job) -> Answer {
        var a = Answer(state: .installing, pack: job.pack, phase: job.phase)
        if job.total > 0 {
            let pct = Int((Double(job.bytes) / Double(job.total) * 100).rounded(.down))
            a.percent = job.phase == "download" ? min(pct, 99) : 99
            if job.phase == "download", let (t0, b0) = job.rateStart, job.bytes > b0 {
                let rate = Double(job.bytes - b0) / max(Date().timeIntervalSince(t0), 0.001)
                a.etaSeconds = Int((Double(job.total - job.bytes) / rate).rounded(.up))
            }
        } else { a.percent = 0 }
        return a
    }

    private func recentFailure(_ pack: String, hold: TimeInterval = PackOwner.failureHoldSeconds) -> PackFailureReport? {
        lock.lock(); defer { lock.unlock() }
        guard let f = lastFailure[pack], Date().timeIntervalSince(f.at) < hold else { return nil }
        return f.report
    }

    /// How long a background request waits after a failed attempt.
    static let backgroundFailureHoldSeconds: TimeInterval = 600

    /// Jobs this owner started (selftests check that requests join).
    private(set) var jobsStarted = 0

    private func start(_ pack: String, origin: Origin, retryRefusal: Bool) -> Answer {
        lock.lock()
        if let job = jobs[pack] {
            // Joined between the first check and here: an explicit need still
            // lifts a background job's wait for a cheap network.
            if !origin.waitsForCheapNetwork { job.origin = origin }
            let a = installingAnswer(job); lock.unlock(); return a
        }
        let job = Job(pack: pack, origin: origin, retryRefusal: retryRefusal)
        jobs[pack] = job
        jobsStarted += 1
        finished[pack] = nil
        var a = installingAnswer(job)
        a.startedNow = true
        lock.unlock()
        Thread.detachNewThread { [self] in self.run(job) }
        return a
    }

    private func artifactBytes(_ pack: String) -> Int64 {
        guard let platform = table.platform, let pp = table.pin(pack)?.platform(platform) else { return 0 }
        return pp.artifacts.reduce(0) { $0 + $1.size }
    }

    /// Cancels every job whose pack is `pack` or needs it (its dependsOn
    /// closure): they start no further supervisor (round-1 review, R2). A
    /// supervisor already running for `pack` is stopped by `remove`'s own
    /// cancel handshake. Returns the cancelled jobs' packs.
    @discardableResult
    func cancel(_ pack: String) -> [String] {
        lock.lock()
        var out: [String] = []
        var stops: [() -> Void] = []
        for (p, job) in jobs where p == pack || closure(of: p).contains(pack) {
            job.cancelled = true
            if let s = job.stopSupervisor { stops.append(s) }
            out.append(p)
        }
        lock.unlock()
        // A supervisor already launched is cancelled too (round-2 review,
        // R2): together with the check in `launched`, a cancellation can no
        // longer slip between the stop check and the launch.
        for s in stops { s() }
        return out.sorted()
    }

    /// Cancels, then waits (bounded) until those jobs ended, so a removal
    /// that follows finds no attempt still starting.
    /// How long `pack_cancel` waits for cancelled jobs (selftests shorten it).
    var cancelWaitSeconds: TimeInterval = 20

    func cancelAndWait(_ pack: String, timeout: TimeInterval? = nil) -> (cancelled: [String], ended: Bool) {
        let timeout = timeout ?? cancelWaitSeconds
        let c = cancel(pack)
        let end = Date().addingTimeInterval(timeout)
        var ended = true
        for p in c where waitForJob(p, timeout: max(0, end.timeIntervalSinceNow)) == nil {
            lock.lock(); let running = jobs[p] != nil; lock.unlock()
            if running { ended = false }
        }
        return (c, ended)
    }

    /// Selftests: called right before a supervisor launch (after the stop
    /// check), to pause a job exactly there.
    var willLaunchHookForTesting: ((String) -> Void)?

    func closure(of pack: String) -> Set<String> {
        var seen = Set<String>(), todo = [pack]
        while let p = todo.popLast() {
            guard seen.insert(p).inserted, let pin = table.pin(p) else { continue }
            todo += pin.dependsOn
        }
        return seen
    }

    private func isCancelled(_ job: Job) -> Bool { lock.lock(); defer { lock.unlock() }; return job.cancelled }

    private func run(_ job: Job) {
        // Background prefetch and lazy updates wait for an ordinary network
        // (§6.4); an explicit need lifts the wait (`request` upgrades origin).
        while !isCancelled(job) {
            lock.lock(); let waits = job.origin.waitsForCheapNetwork; lock.unlock()
            guard waits, networkIsConstrained() else { break }
            lock.lock(); job.phase = "waiting_for_network"; lock.unlock()
            for _ in 0..<30 {
                usleep(1_000_000)
                lock.lock(); let still = job.origin.waitsForCheapNetwork && !job.cancelled; lock.unlock()
                if !still { break }
            }
        }
        var activity: NSObjectProtocol?
        #if os(macOS)
        if artifactBytes(job.pack) >= Self.keepAwakeBytes {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                             reason: "Briglia is downloading \(table.pin(job.pack)?.names["en"] ?? job.pack)")
        }
        #endif
        lock.lock(); job.phase = "download"; lock.unlock()
        var hooks = PackInstaller.LaunchHooks()
        hooks.willLaunch = { [weak self] p in self?.willLaunchHookForTesting?(p) }
        hooks.launched = { [weak self] _, stop in
            guard let self else { stop(); return }
            self.lock.lock()
            job.stopSupervisor = stop
            let cancelled = job.cancelled
            self.lock.unlock()
            if cancelled { stop() }
        }
        let r = PackInstaller.ensure(job.pack, table: table, retryRefusal: job.retryRefusal, binary: binary, environment: environment,
                                     shouldStop: { [weak self] in self?.isCancelled(job) ?? true }, hooks: hooks,
                                     onProgress: { [weak self] _, p in self?.progress(job, p) })
        #if os(macOS)
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        #endif
        finish(job, r)
    }

    private func progress(_ job: Job, _ p: PackProgressRecord) {
        lock.lock()
        job.phase = p.phase
        job.bytes = p.bytes
        job.total = p.total
        if job.rateStart == nil, p.phase == "download" { job.rateStart = (Date(), p.bytes) }
        lock.unlock()
    }

    private func finish(_ job: Job, _ r: PackInstallResult) {
        invalidate()
        // The selection record and the notice come before anyone waiting is
        // woken: a waiter sees the whole outcome.
        recordSelections()
        // §4.2 "Migration": the complete python pack retires this profile's
        // venv of earlier releases (marked, never deleted).
        if job.pack == PythonPack.id, r.outcome == .installed || r.outcome == .alreadyComplete {
            PythonPack.retireLegacyIfPackReady(table)
        }
        if let notice = r.refusalNotice { refusalSink?(notice) }
        lock.lock()
        job.result = r
        if r.outcome == .failed || r.outcome == .cancelled, let rep = r.report { lastFailure[job.pack] = (Date(), rep) } else { lastFailure[job.pack] = nil }
        finished[job.pack] = r
        jobs[job.pack] = nil
        lock.unlock()
        done.lock(); done.broadcast(); done.unlock()
    }

    /// `pinned/<pid>-<start>.json` (§4.1): rewritten whenever this process's
    /// selection changes. Never creates the store: with nothing installed
    /// there is nothing to record.
    func recordSelections() {
        guard let platform = table.platform, RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return }
        // Sampling, writing and remembering are one step (round-2 review,
        // R4): a slower invocation can never write an older selection over
        // a newer one, and what is remembered is what was written.
        recordLock.lock(); defer { recordLock.unlock() }
        var sels: [String: PackStore.Selection] = [:]
        for pin in table.pins { if let s = PackStore.select(pin, platform: platform) { sels[pin.id] = s } }
        let now = sels.mapValues(\.gen)
        guard recorded != now else { return }
        recordHookForTesting?()
        // Nothing selected any more (everything removed): the old record
        // must not keep naming what this process no longer uses.
        if sels.isEmpty {
            PackStore.removeOwnPinnedRecord()
        } else {
            guard (try? PackStore.writePinnedRecord(table: table, selections: sels)) != nil else { return }
        }
        recorded = now
    }

    private let recordLock = NSLock()

    /// Selftests: refresh as if nothing had been written yet.
    func recordSelectionsForcedForTesting() {
        recordLock.lock(); recorded = nil; recordLock.unlock()
        recordSelections()
    }
    /// Selftests: runs between sampling and writing the record.
    var recordHookForTesting: (() -> Void)?

    /// What this process last wrote to `pinned/` (nil: nothing yet).
    private var recorded: [String: PackGenRef]?
}

// MARK: - Network cost (macOS): background work waits while it is constrained

final class PackNetwork: @unchecked Sendable {
    /// Starts observing and returns the object to keep alive; each
    /// observation reports "constrained or expensive".
    typealias Source = (@escaping @Sendable (Bool) -> Void) -> AnyObject

    static let shared = PackNetwork(source: systemSource)
    private let lock = NSLock()
    /// nil until the first observation (round-1 review, R5: unknown is not
    /// "unmetered").
    private var observed: Bool?
    private var keeper: AnyObject?
    private var started = false
    private let source: Source?
    /// How long a caller waits for the first observation.
    var firstObservationWait: TimeInterval = 2

    init(source: Source?) { self.source = source }

    /// Low Data Mode or an expensive (hotspot, cellular) path. Until the
    /// monitor has reported once (it usually does within milliseconds) the
    /// answer is "constrained": background work waits, explicit work never
    /// asks. Without a monitor (Linux) the network is never constrained.
    var isConstrained: Bool {
        if PackSeams.env("BRIGLIA_PACK_TEST_CONSTRAINED") != nil { return true }
        guard let source else { return false }
        lock.lock()
        let start = !started
        started = true
        lock.unlock()
        // Started outside the lock: a source may report synchronously.
        if start {
            let k = source { [weak self] v in
                guard let self else { return }
                self.lock.lock(); self.observed = v; self.lock.unlock()
            }
            lock.lock(); keeper = k; lock.unlock()
        }
        let end = Date().addingTimeInterval(firstObservationWait)
        while true {
            lock.lock(); let o = observed; lock.unlock()
            if let o { return o }
            if Date() >= end { return true }
            usleep(20_000)
        }
    }

    static var systemSource: Source? {
        #if canImport(Network)
        return { report in
            let m = NWPathMonitor()
            m.pathUpdateHandler = { path in report(path.isConstrained || path.isExpensive) }
            m.start(queue: DispatchQueue.global(qos: .utility))
            return m
        }
        #else
        return nil
        #endif
    }
}
