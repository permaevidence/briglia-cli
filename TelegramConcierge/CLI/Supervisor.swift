import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `briglia daemon --all` (MULTI_ASSISTANT_PLAN §4.3): one terminal window
/// runs every assistant with `autostart`.
///
/// - `briglia-shared/supervisor.lock` (non-blocking): one supervisor.
/// - A profile whose assistant lease is held by someone else (a terminal
///   chat, systemd) is "running elsewhere" and left alone.
/// - Children: `briglia __setsid-exec <briglia> --profile <n> daemon` with
///   `BRIGLIA_SUPERVISED=1` (own session and process group). Each child writes
///   its own `<data root>/logs/daemon.log`, so losing the supervisor never
///   loses a log. `--all` shows those lines with a `[Name]` prefix.
/// - Exit 0 = stopped on purpose (SIGTERM, `profiles stop`): not restarted.
///   Anything else: restart after 1 s, 5 s, 30 s, 5 min; 5 failures within
///   10 minutes park that assistant.
/// - Terminal --all retains its group shutdown. Extras-only asks each
///   registered worker to close itself and waits for confirmed exit.
/// - Loads no resources, holds no profile state, never runs the
///   leftover-child sweep. Only an extras-only runner re-execs, after an
///   update (`followUpdate`).
final class Supervisor {
    struct Settings {
        var registryPaths: AssistantRegistry.Paths = .live
        var executable: URL = UpgradeService.executableURL
        var backoff: [TimeInterval] = Supervisor.defaultBackoff
        var parkAfter = 5
        var parkWindow: TimeInterval = 600
        var stopGrace: TimeInterval = 30
        var tick: TimeInterval = 0.5
        var output: (String) -> Void = { print($0); fflush(stdout) }
        /// Started by the menu's Assistants page (`--extras-only`, §28.3):
        /// never runs the default assistant (that one belongs to its own
        /// window or menu).
        var extrasOnly = false
        var launch: ExtrasRunner.Launch?
        var independent = false
        /// Set when this runner replaced itself after an update: the extras
        /// (`mark`) that were stopped on purpose and stay stopped.
        var stopped: [String]?
        var serviceOwns: (String) -> Bool = ExtrasBoot.serviceOwns
        var working: (DirectoryIdentity) -> Bool = {
            DirectoryActivity.extra($0, executable: UpgradeService.executableURL.path) == .working
        }
        var otherWindow: (AssistantRegistry.Paths) -> Bool = ExtrasRunner.otherWindow
    }

    static var defaultBackoff: [TimeInterval] {
        if adaCLIVersion.hasSuffix("-dev"), let raw = ProcessInfo.processInfo.environment["BRIGLIA_TEST_SUPERVISOR_BACKOFF"] {
            let v = raw.split(separator: ",").compactMap { Double($0) }
            if !v.isEmpty { return v }
        }
        return [1, 5, 30, 300]
    }

    static let supervisedKey = "BRIGLIA_SUPERVISED"
    static let stoppedKey = "BRIGLIA_SUPERVISOR_STOPPED"
    static func mark(_ generation: String, _ revision: Int) -> String { "\(generation):\(revision)" }

    /// Development builds only: a file whose appearance stops this
    /// supervisor as a SIGTERM does (its assistants first). The selftests
    /// stop the supervisor they started this way, without signalling a
    /// process that is not their child. Inert in a release build.
    static var testStopFile: String? {
        guard adaCLIVersion.hasSuffix("-dev") else { return nil }
        return ProcessInfo.processInfo.environment["BRIGLIA_TEST_SUPERVISOR_STOP_FILE"]
    }

    final class Child {
        let profile: String
        var display: String
        var process: Process?
        var logURL: URL
        var logOffset: UInt64 = 0
        var partial = Data()
        var failures: [Date] = []
        var nextStart: Date? = Date()
        var state: String = "starting"   // running | stopped | parked | elsewhere | waiting
        /// The record generation and start revision this child was armed for
        /// (§28.6 S4-P5): a newer revision re-arms a stopped/parked child; a
        /// different generation is a different assistant (remove + re-add).
        var generation = ""
        var revision = 0
        var recovered: ExtrasRunner.Worker?
        /// What it waits for, as last said.
        var told = ""
        init(profile: String, display: String, logURL: URL) { self.profile = profile; self.display = display; self.logURL = logURL }
    }

    let settings: Settings
    private var children: [String: Child] = [:]
    private var stopping = false
    /// Closing because the first assistant asked for it.
    private var leaving = false
    private var lock: ProfileFileLock?
    private var extras: ExtrasRunner.Session?
    private(set) var finished = false
    private var notStarted: [String] = []
    /// The release of this image, read before an update replaces the files.
    private let running = ReleaseSequence.compiled
    /// The installed release this runner already tried to follow.
    private var followed = 0
    /// The first assistant while there is no list: the same one on every pass.
    private let alone = AssistantRegistry.newRecord(name: AssistantProfile.defaultName, displayName: AssistantName.current())
    /// For `--all`: whom to run, by the last list that could be read.
    private var known: [AssistantRegistry.Record] = []
    private var opened = false
    private var trouble: String?
    /// `takeOver`: for whom it waits, when our own runner was last seen, and
    /// since when nobody can be named.
    private var awaited: [String]?
    private var ownSeen: TimeInterval?
    private var unnamedSince: TimeInterval?

    init(settings: Settings = Settings()) {
        var settings = settings
        if settings.extrasOnly {
            // Its lines go to a file, and it can run for months.
            let (write, paths) = (settings.output, settings.registryPaths)
            settings.output = { write($0); AssistantControl.tidySupervisorLog(paths, over: 1 << 20) }
        }
        self.settings = settings
    }

    enum Start: Equatable { case ok, refused(String) }
    static let another = Start.refused("Another `briglia daemon --all` is already running on this computer.")

    func acquire() -> Start {
        guard settings.extrasOnly || settings.launch == nil else { return .refused("Invalid runner mode.") }
        let url = settings.registryPaths.root.appendingPathComponent(ExtrasRunner.lockName)
        if settings.extrasOnly {
            do { _ = try ExtrasRunner.directory(settings.registryPaths) }
            catch { return .refused("The private assistants directory is unavailable.") }
            // A lock that is busy now is no reason to give up: somebody looks
            // at it, or an earlier runner is ending. No address is published
            // before the session exists, so look again, but for less than the
            // five seconds a starter waits for it.
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            switch UpgradeFiles.take(url, waitSeconds: 3) {
            case .acquired(let l):
                while true {
                    do {
                        extras = try ExtrasRunner.Session(paths: settings.registryPaths, lock: l,
                                                          launch: settings.launch, independent: settings.independent)
                        return .ok
                    } catch where Self.passing(error) && ProcessInfo.processInfo.systemUptime < deadline {
                        usleep(50_000)
                    } catch { return .refused("Cannot establish extras runner ownership: \(error)") }
                }
            case .busy: return Self.another
            case .failed(let why): return .refused(why)
            }
        }
        do { try PrivateStorage.ensureDirectory(settings.registryPaths.root, mode: 0o700) } catch { return .refused("\(error)") }
        while true {
            if let start = takeOver(url) { return start }
            usleep(200_000)
        }
    }

    /// One look, for `--all`. nil: not yet. A first assistant that is open in
    /// another window has its own runner for the others. That one makes way
    /// as it does for the Mac app: when none of them works, and only while
    /// this process is alive. Nobody else is asked.
    func takeOver(_ url: URL) -> Start? {
        switch ProfileFileLock.take(url) {
        case .acquired(let l): lock = l; return .ok
        case .failed(let why): return .refused(why)
        case .busy: break
        }
        let now = ProcessInfo.processInfo.systemUptime
        switch ExtrasRunner.holder(settings.registryPaths) {
        case .ours(let main):
            ownSeen = now
            ExtrasRunner.Leave.ask(now: false, paths: settings.registryPaths)
            if awaited == nil { settings.output("Your other assistants already run in the background. They move into this window.") }
            let names = working(main)
            if !names.isEmpty, names != awaited {
                settings.output("Waiting for \(names.joined(separator: ", ")) to finish. Ctrl-C leaves everything as it was.")
            }
            awaited = names
            return nil
        case .service:
            return .refused("Your assistants already run in the background, as a service. Nothing was changed. To run them in this window, stop it first: `systemctl --user stop briglia`")
        case .app:
            return .refused("The Mac app looks after your assistants. Nothing was changed. To run them in this window, choose “Stop using the app” in its settings first.")
        case .other: return Self.another
        case .unnamed:
            // Ours has just ended: its lock is free in a moment, or somebody
            // else was faster.
            if let ownSeen, now - ownSeen < 5 { return nil }
            let since = unnamedSince ?? now
            unnamedSince = since
            if now - since < 3, !settings.otherWindow(settings.registryPaths) { return nil }
            return Self.another
        }
    }

    /// The assistants of a runner that work just now.
    private func working(_ main: String) -> [String] {
        (ExtrasRunner.registry(settings.registryPaths).map(ExtrasRunner.enabled) ?? []).filter {
            settings.working(.init(profile: $0.name, generation: $0.generation, main: main, name: $0.displayName))
        }.map(\.displayName)
    }

    /// Somebody else held a lock at that instant, or an update is running.
    static func passing(_ error: Error) -> Bool {
        (error as? ExtrasRunner.Failure) == .busy || (error as? EnrollmentWait) == .updating
    }

    static func logURL(profile: String) -> URL {
        let root = profile == AssistantProfile.defaultName ? MachinePaths.defaultDataRoot() : AssistantProfile.extraDataRoot(profile)
        return root.appendingPathComponent("logs", isDirectory: true).appendingPathComponent("daemon.log")
    }

    func records() -> [AssistantRegistry.Record] {
        if settings.extrasOnly {
            guard let doc = ExtrasRunner.registry(settings.registryPaths) else { return [] }
            return ExtrasRunner.enabled(doc)
        }
        do {
            let doc = try AssistantRegistry.read(settings.registryPaths)
            known = doc?.records.filter { $0.state == "active" && $0.autostart } ?? [alone]
            if !opened {
                for r in doc?.records ?? [] where r.state == "active" && !r.autostart {
                    settings.output("[\(r.displayName)] · is off, so it isn’t started. Turn it on in `briglia menu`.")
                }
            }
            opened = doc != nil
            say(trouble: nil)
        } catch { say(trouble: "\(error)") }   // not the same as "no list"
        return known
    }

    /// What keeps every assistant from being started, once.
    private func say(trouble why: String?) {
        if let why, why != trouble { settings.output("No new assistant can be started right now: \(why)") }
        trouble = why
    }

    func leaseDirectory(_ r: AssistantRegistry.Record) -> URL {
        r.name == AssistantProfile.defaultName ? MemberLeases.defaultDirectory()
            : settings.registryPaths.root.appendingPathComponent("members/\(r.name)/\(r.generation)", isDirectory: true)
    }

    /// One pass: reconcile the registry with the children, restart what
    /// crashed (with backoff), tail the logs.
    func tick(now: Date = Date()) {
        guard !finished else { return }
        // A worker kept across `followUpdate` can still be our own child.
        for child in children.values where child.process == nil {
            if let worker = child.recovered { _ = waitpid(worker.pid, nil, WNOHANG) }
        }
        if settings.extrasOnly, extras == nil, acquire() != .ok { return }
        defer { publishNotStarted() }
        let wanted: [AssistantRegistry.Record]
        if let extras {
            do {
                try extras.refresh()
                if extras.launch?.binding != nil {
                    if let request = extras.pending, request.stop || request.command != nil {
                        do { try accept(request, in: extras, now: now) }
                        catch {
                            try extras.respond(stopped: false, failure: error as? ExtrasRunner.Failure ?? .busy) {
                                status(extras)
                            }
                            return
                        }
                    }
                } else if extras.stopRequested { stopping = true }
                followLeave(extras)
                // This also covers a client interrupted between launching
                // a drain and delivering its shutdown challenge.
                if stopping || extras.launch?.drainOnly == true, let binding = extras.launch?.binding,
                   let current = HostIntent.read().value, current.counter > (extras.stopCounter ?? binding.counter),
                   (try? binding.admit(running: true, counter: current.counter)) != nil {
                    finished = true
                    return
                }
                if stopping {
                    let done = try extras.drain() && !children.values.contains { $0.process?.isRunning == true }
                    try extras.respond(stopped: done) { status(extras) }
                    if done, leaving, ExtrasRunner.Leave.read(for: extras.endpoint, in: extras.dir) == nil {
                        // Whoever asked is gone, and nobody takes over.
                        (stopping, leaving) = (false, false)
                        children.removeAll()
                        return
                    }
                    finished = done
                    return
                }
                let doc = ExtrasRunner.registry(settings.registryPaths)
                try extras.respond(stopped: false) { status(extras) }
                say(trouble: doc == nil ? "the list of assistants can’t be read — run `briglia doctor`" : nil)
                guard settings.launch?.drainOnly != true, let doc,
                      doc.record(AssistantProfile.defaultName)?.generation == extras.main else { return }
                if settings.launch?.binding != nil {
                    guard let intent = HostIntent.read().value, intent.desired == HostIntent.running,
                          intent.counter == extras.armedCounter else { return }
                }
                wanted = ExtrasRunner.enabled(doc)
            } catch {
                if !extras.valid { finished = true }
                else if !stopping, !Self.passing(error) { say(trouble: "the runner’s own files can’t be used (\(error))") }
                return
            }
        } else {
            wanted = records()
        }
        // A record no longer wanted (autostart off: Stop on the Assistants
        // page; removed) drops its idle child, so turning autostart on again
        // starts it afresh instead of leaving a "stopped" child that is never
        // retried (§28.3).
        let wantedNames = Set(wanted.map(\.name))
        for (name, child) in children where !wantedNames.contains(name) && child.process?.isRunning != true {
            // Taken over, and still ending. An On that comes now is only
            // noticed by the start revision that this child remembers.
            if child.recovered?.gone == false { continue }
            drainLog(child)
            if child.process != nil { say(child, "stopped") }
            children.removeValue(forKey: name)
        }
        for r in wanted {
            // It got its place in the list while it ran, and is still the same one.
            if let first = children[r.name], first.generation == alone.generation { first.generation = r.generation }
            if let old = children[r.name], old.generation != r.generation, old.process?.isRunning != true {
                drainLog(old)
                children.removeValue(forKey: r.name)
            }
            let child = children[r.name] ?? {
                let c = Child(profile: r.name, display: r.displayName, logURL: Self.logURL(profile: r.name))
                c.generation = r.generation
                c.revision = r.startRevision ?? 0
                if settings.stopped?.contains(Self.mark(c.generation, c.revision)) == true {
                    c.state = "stopped"
                    c.nextStart = nil
                }
                children[r.name] = c
                return c
            }()
            child.display = r.displayName
            if let extras, child.process?.isRunning != true,
               let slot = extras.slots[r.name], let worker = slot.worker,
               !worker.gone {
                // This includes the setsid fallback where the process we
                // launched was a shim. Never infer ownership from a name.
                if extras.owns(slot), slot.ticket.generation == r.generation {
                    if child.process == nil, child.recovered == nil { skipLog(child) }
                    child.recovered = worker
                    child.state = "running"
                } else { child.state = "elsewhere" }
                continue
            }
            if let recovered = child.recovered {
                child.recovered = nil
                if child.process == nil {
                    if let slot = extras?.slots[r.name], slot.worker == recovered, slot.cleanExit, !slot.stop {
                        child.state = "stopped"
                        child.nextStart = nil
                    } else {
                        failed(child, now: now, reason: "worker exited")
                    }
                    continue
                }
            }
            // A Start issued after this child stopped or parked re-arms it.
            // (Consumed only once the old process has gone, so a Start racing a
            // Stop's exit is not lost.)
            if (r.startRevision ?? 0) > child.revision, child.process == nil {
                child.revision = r.startRevision ?? 0
                if child.nextStart == nil {
                    child.failures = []
                    child.state = "waiting"
                    child.nextStart = now
                    say(child, "start requested")
                }
            }
            if let p = child.process {
                if p.isRunning { continue }
                child.process = nil
                let status = p.terminationStatus
                let byOurSignal = p.terminationReason == .uncaughtSignal && stopping
                if status == 0 || byOurSignal {
                    child.state = "stopped"
                    child.nextStart = nil
                    say(child, "stopped")
                    continue
                }
                // Exit 75 (KEYLESS_WEB_AND_LIVE_MENU plan B.9): temporarily
                // kept off (the menu's Telegram pairing step, an update, a
                // busy worker ledger). Retry after a fixed 15 s; not a
                // failure, never parks, no backoff index.
                if status == 75 && p.terminationReason == .exit {
                    child.state = "waiting"
                    child.nextStart = now.addingTimeInterval(15)
                    say(child, "kept off for a moment; retrying in 15 s")
                    continue
                }
                failed(child, now: now, reason: "exited (status \(status))")
                continue
            }
            guard let due = child.nextStart, due <= now, !stopping else { continue }
            if extras != nil, UpgradeBarrier.current()?.isActive == true {
                waits(child, "an update is running", since: due, now: now)
                continue
            }
            // Without a list the first assistant has no lease yet, only its lock.
            if !MemberLeases.users(leaseDirectory(r), assistantsOnly: true).isEmpty
                || (r.generation == alone.generation && UnleasedInstances.probe(MachinePaths.defaultDataRoot()) == .held)
                || (extras != nil && settings.serviceOwns(r.name)) {
                if child.state != "elsewhere" { say(child, "running elsewhere (a terminal or a service) — left alone") }
                child.state = "elsewhere"
                child.nextStart = now.addingTimeInterval(10)
                continue
            }
            if let why = spawn(child) { waits(child, why, since: due, now: now) }
        }
        for c in children.values { drainLog(c) }
    }

    /// A moment's wait is nothing to tell. One that lasts is told once.
    private func waits(_ child: Child, _ why: String, since due: Date, now: Date) {
        guard now.timeIntervalSince(due) >= 5, child.told != why else { return }
        child.told = why
        say(child, "not started yet: \(why)")
    }

    /// Our own runner makes way for the one of the Mac app, or for `--all`,
    /// when none of its assistants works, and at once after an Off in the app.
    private func followLeave(_ extras: ExtrasRunner.Session) {
        guard settings.independent, !stopping || leaving, let main = extras.main,
              let leave = ExtrasRunner.Leave.read(for: extras.endpoint, in: extras.dir) else { return }
        if !stopping {
            guard leave.now || working(main).isEmpty else { return }
            settings.output("Turning the other assistants off here. Somebody else looks after them from now on…")
        }
        extras.whenIdle = !leave.now
        (stopping, leaving) = (true, true)
    }

    /// Executed on the supervisor queue. The client cannot decide that a
    /// child is still parked, or bump a revision another runner might see.
    private func accept(_ request: ExtrasRunner.Request, in session: ExtrasRunner.Session, now: Date) throws {
        guard let launch = session.launch, let binding = launch.binding, let command = request.command,
              request.matches(launch, session.endpoint), session.valid,
              request.stop == (command.action == .stop || command.action == .drain)
        else { throw ExtrasRunner.Failure.stale }
        let admission = try binding.admit(running: !request.stop, counter: command.counter)
        defer { withExtendedLifetime(admission) {} }
        guard session.valid, try ExtrasRunner.read(ExtrasRunner.Endpoint.self, ExtrasRunner.address, in: session.dir) == session.endpoint
        else { throw ExtrasRunner.Failure.stale }
        if request.stop {
            guard command.action != .drain || session.launch?.drainOnly == true else { throw ExtrasRunner.Failure.stale }
            session.stopCounter = command.counter
            stopping = true
            return
        }
        guard !stopping, session.launch?.drainOnly == false else { throw ExtrasRunner.Failure.busy }
        switch command.action {
        case .start:
            session.armedCounter = command.counter
        case .retry:
            guard session.armedCounter == command.counter, let profile = command.profile,
                  let record = admission.doc.record(profile), record.generation == command.generation,
                  record.autostart, record.state == "active" else { throw ExtrasRunner.Failure.stale }
            if session.retries[command.id] == command.original { return }
            guard try ExtrasRunner.occupants(record).isEmpty,
                  let row = status(session).children.first(where: { $0.profile == profile }), row.state == .parked,
                  let child = children[profile] else { throw ExtrasRunner.Failure.stale }
            try admission.verify()
            try Self.retry(command, record: record, child: child, delivered: &session.retries, now: now)
        default: throw ExtrasRunner.Failure.invalid
        }
    }

    static func retry(_ command: ExtrasRunner.Command, record: AssistantRegistry.Record, child: Child,
                      delivered: inout [String: ExtrasRunner.Command], now: Date) throws {
        guard command.valid, command.action == .retry, record.name == command.profile,
              command.generation == record.generation, record.state == "active", record.autostart,
              child.profile == record.name, child.generation == record.generation else { throw ExtrasRunner.Failure.stale }
        if let prior = delivered[command.id] {
            guard prior == command.original else { throw ExtrasRunner.Failure.stale }
            return
        }
        guard !command.replay, child.state == "parked", child.nextStart == nil, child.process == nil, child.recovered == nil,
              child.revision == (record.startRevision ?? 0) else { throw ExtrasRunner.Failure.stale }
        delivered[command.id] = command
        child.failures.removeAll()
        child.state = "waiting"
        child.nextStart = now
    }

    private func failed(_ child: Child, now: Date, reason: String) {
        child.failures = child.failures.filter { now.timeIntervalSince($0) < settings.parkWindow } + [now]
        if child.failures.count >= settings.parkAfter {
            child.state = "parked"
            child.nextStart = nil
            say(child, "stopped after \(child.failures.count) crashes in \(Int(settings.parkWindow / 60)) minutes — parked. Check its log: \(child.logURL.path)")
            return
        }
        let delay = settings.backoff[min(child.failures.count - 1, settings.backoff.count - 1)]
        child.nextStart = now.addingTimeInterval(delay)
        child.state = "waiting"
        say(child, "\(reason); restarting in \(Int(delay)) s")
    }

    /// One crash that the next restart may cure is not a failed start. A
    /// list that cannot be written now is tried again on the next pass.
    private func publishNotStarted() {
        let list = children.values.filter {
            $0.state == "parked" || ($0.state == "waiting" && $0.failures.count > 1)
        }.map(\.generation).sorted()
        guard list != notStarted, (try? ExtrasRunner.NotStarted.write(list, settings.registryPaths)) != nil else { return }
        notStarted = list
    }

    func status(_ session: ExtrasRunner.Session) -> ExtrasRunner.Status {
        let doc = ExtrasRunner.registry(settings.registryPaths)
        let available = doc != nil && doc?.record(AssistantProfile.defaultName)?.generation == session.main
        let rows = (available ? doc?.records ?? [] : []).compactMap { r -> ExtrasRunner.Row? in
            guard AssistantProfile.isUsableExtraName(r.name), r.state == "active" else { return nil }
            let child = children[r.name]
            var state: ExtrasRunner.State = !r.autostart ? .disabled
                : (stopping || session.launch?.drainOnly == true ? .stopped : .starting)
            var instance: String?
            if let slot = session.slots[r.name], let worker = slot.worker, !worker.gone {
                if slot.ticket.generation != r.generation || !session.owns(slot) { state = .elsewhere }
                else if worker.enrolled(slot.ticket, paths: settings.registryPaths) {
                    state = stopping || slot.stop ? .stopping : .running
                    instance = worker.instance
                } else { state = worker.lease == nil ? .starting : .unknown }
            } else {
                let users = MemberLeases.users(leaseDirectory(r), assistantsOnly: true)
                if users.contains(where: { $0.probe == .unknown }) {
                    state = .unknown
                } else if !users.isEmpty || settings.serviceOwns(r.name) {
                    state = .elsewhere
                } else if r.autostart, !stopping, let child, child.generation == r.generation {
                    state = child.state == "running" ? .starting : ExtrasRunner.State(rawValue: child.state) ?? .unknown
                }
            }
            if session.launch?.binding != nil {
                // A failed listing, an unleased holder or an additional
                // member must never make this row look parked or Off.
                if let users = try? ExtrasRunner.occupants(r) {
                    if instance != nil && (users.count != 1 || users.first?.uuid != session.slots[r.name]?.worker?.lease) {
                        state = .unknown
                        instance = nil
                    } else if !users.isEmpty && instance == nil && state != .starting && state != .unknown {
                        state = .elsewhere
                    }
                } else {
                    state = .unknown
                    instance = nil
                }
            }
            return .init(profile: r.name, generation: r.generation, enabled: r.autostart,
                         state: state, instance: instance)
        }
        return .init(instance: session.endpoint.instance, mainGeneration: session.main ?? "",
                     drainOnly: session.launch?.drainOnly == true, stopping: stopping,
                     registryAvailable: available, children: rows)
    }

    /// Nil when it started or failed, which is said here. Otherwise what it
    /// still waits for: the next pass tries again.
    private func spawn(_ child: Child) -> String? {
        guard !settings.extrasOnly || (extras != nil && AssistantProfile.isUsableExtraName(child.profile)) else { return "its name can’t be used" }
        let p = Process()
        // An assistant with a life of its own: none of a host's or of
        // another instance's variables (host contract).
        var env = HostContext.independentEnvironment()
        env.removeValue(forKey: ExtrasRunner.launchKey)
        env.removeValue(forKey: ExtrasRunner.workerKey)
        env.removeValue(forKey: AssistantProfile.environmentKey)
        env[Self.supervisedKey] = "1"
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        skipLog(child)
        do {
            let admission: ExtrasRunner.Admission?
            if let binding = settings.launch?.binding {
                guard settings.launch?.drainOnly == false, let counter = extras?.armedCounter,
                      let permit = try? binding.admit(running: true, counter: counter, forSpawn: true),
                      let record = permit.doc.record(child.profile),
                      record.generation == child.generation, record.autostart,
                      (try? ExtrasRunner.occupants(record).isEmpty) == true else { return "its start couldn’t be confirmed" }
                admission = permit
            } else { admission = nil }
            defer { withExtendedLifetime(admission) {} }
            let binary: URL
            if let admission {
                guard let image = admission.workerImage else { return "the installed Briglia couldn’t be checked" }
                binary = image.url
            } else {
                binary = try extras == nil ? settings.executable : ExtrasBoot.executable(fallback: settings.executable)
            }
            p.executableURL = binary
            p.arguments = ["__setsid-exec", "--", binary.path, "--profile", child.profile, "daemon"]
            if let extras {
                let ticket = try extras.reserve(child, admission: admission)
                var grant = ticket.grant(settings.launch)
                grant.binding = admission?.binding
                env[ExtrasRunner.workerKey] = String(decoding: try JSONEncoder().encode(grant), as: UTF8.self)
            }
            p.environment = env
            try admission?.verify()
            try p.run()
            child.process = p
            child.state = "running"
            child.nextStart = nil
            child.told = ""
            say(child, "started (pid \(p.processIdentifier))")
        } catch {
            if extras != nil {
                // Busy comes only from before the launch, so nothing has
                // started. The child stays due and the next pass looks again.
                if Self.passing(error) { return (error as? EnrollmentWait) == .updating ? "an update is running" : "its files are still in use" }
                failed(child, now: Date(), reason: "could not start: \(error)")
                return nil
            }
            child.nextStart = Date().addingTimeInterval(settings.backoff.last ?? 300)
            say(child, "could not start: \(error)")
        }
        return nil
    }

    /// Only what is written from now on is new.
    private func skipLog(_ child: Child) {
        let size = (try? FileManager.default.attributesOfItem(atPath: child.logURL.path)[.size]) as? NSNumber
        child.logOffset = size?.uint64Value ?? 0
    }

    /// `--all` shows in its window what the assistants print. The other
    /// runner has no window. Its log is outside their folders, so it would
    /// still be there after a wipe or a deletion.
    func drainLog(_ child: Child) {
        if settings.extrasOnly { return }
        guard let h = try? FileHandle(forReadingFrom: child.logURL) else { return }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        if end < child.logOffset { child.logOffset = 0 }       // rotated
        guard end > child.logOffset else { return }
        try? h.seek(toOffset: child.logOffset)
        let data = (try? h.read(upToCount: Int(min(end - child.logOffset, 1 << 20)))) ?? Data()
        child.logOffset += UInt64(data.count)
        child.partial.append(data)
        while let nl = child.partial.firstIndex(of: 0x0a) {
            let line = String(decoding: child.partial[child.partial.startIndex..<nl], as: UTF8.self)
            child.partial.removeSubrange(child.partial.startIndex...nl)
            settings.output("[\(child.display)] \(line)")
        }
    }

    private func say(_ child: Child, _ text: String) { settings.output("[\(child.display)] · \(text)") }

    /// Only Terminal --all signals its own process groups. An incomplete
    /// cooperative stop remains disarmed and is retried by the next tick.
    func stopAll() {
        if settings.launch?.binding != nil, extras?.stopCounter == nil {
            // A signal is never a starter authorization. The workers
            // remain enrolled for authenticated reconciliation.
            finished = true
            return
        }
        stopping = true
        leaving = false
        extras?.whenIdle = false
        if settings.extrasOnly {
            let deadline = ProcessInfo.processInfo.systemUptime + settings.stopGrace
            while !finished && ProcessInfo.processInfo.systemUptime < deadline {
                tick()
                if !finished { Thread.sleep(forTimeInterval: 0.1) }
            }
            return
        }
        let running = children.values.compactMap { $0.process }.filter { $0.isRunning }
        for p in running { kill(-p.processIdentifier, SIGTERM); kill(p.processIdentifier, SIGTERM) }
        let deadline = Date().addingTimeInterval(settings.stopGrace)
        while Date() < deadline, running.contains(where: { $0.isRunning }) { Thread.sleep(forTimeInterval: 0.1) }
        for p in running where p.isRunning { kill(-p.processIdentifier, SIGKILL); kill(p.processIdentifier, SIGKILL) }
        for c in children.values { drainLog(c) }
        // It starts the others only when it starts itself.
        if let first = children[AssistantProfile.defaultName], first.state == "elsewhere", !running.isEmpty {
            settings.output("\(first.display) goes on in its own window. The others stay off until \(first.display) or `briglia daemon --all` is started again.")
        }
    }

    /// Closing for somebody who takes over.
    var closing: Bool { leaving }
    var snapshot: [String: String] { children.mapValues { $0.state } }

    /// After an update a runner of the extras goes on as the installed
    /// version, in place: our own one, and the one of the Mac app, for which
    /// it stays the same runner. Its workers restarted by themselves and
    /// stand in the ledger, where the new image finds them. `--all` belongs
    /// to its Terminal window.
    private func followUpdate() {
        guard settings.independent || settings.launch?.binding != nil, !stopping, !finished, let extras,
              case .value(let new) = UpgradeBarrier.readFile(UpgradeBarrier.Paths.live.installed, as: UpgradeBarrier.Installed.self),
              new.sequence > max(running, followed), UpgradeBarrier.current()?.isActive != true,
              // The new image would cancel a launch that has no claim yet.
              children.values.allSatisfy({ $0.process?.isRunning != true || extras.slots[$0.profile]?.worker != nil })
        else { return }
        if let launch = settings.launch {
            guard let input = try? extras.successor(launch)?.input() else { return }
            withExtendedLifetime(input) { _ = dup2(input.fileDescriptor, STDIN_FILENO) }
        }
        followed = new.sequence
        let stopped = children.values.filter { $0.state == "stopped" }.map { Self.mark($0.generation, $0.revision) }
        setenv(ExtrasRunner.launchKey, settings.launch == nil ? "independent" : "stdin", 1)
        // The comma in front keeps the value from being empty.
        setenv(Self.stoppedKey, "," + stopped.joined(separator: ","), 1)
        UpgradeBarrier.reexecIfOlder()
        unsetenv(ExtrasRunner.launchKey)
        unsetenv(Self.stoppedKey)
    }

    /// The foreground loop of `briglia daemon --all`.
    func runForever() -> Never {
        if settings.extrasOnly { AssistantControl.tidySupervisorLog(settings.registryPaths) }
        settings.output(settings.extrasOnly
            ? "Briglia is running the other assistants."
            : "Briglia supervisor — every assistant on this computer. Ctrl-C stops them all.")
        let queue = DispatchQueue(label: "briglia.supervisor")
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            s.setEventHandler { [self] in
                settings.output(settings.extrasOnly ? "Turning the other assistants off…" : "Stopping every assistant…")
                stopAll()
                if !settings.extrasOnly { exit(0) }
            }
            s.resume()
            sources.append(s)
        }
        // A closed window is like Ctrl-C. Under `nohup` it changes nothing.
        // A handler, unlike "ignore", isn't passed on to the assistants.
        if !settings.extrasOnly, unsafeBitCast(signal(SIGHUP, SIG_IGN), to: Int.self) != unsafeBitCast(SIG_IGN, to: Int.self) {
            signal(SIGHUP) { _ in kill(getpid(), SIGTERM) }
        }
        while true {
            let done = withExtendedLifetime(sources) { queue.sync { tick(); followUpdate(); return finished } }
            if done { exit(0) }
            if let stop = Self.testStopFile, FileManager.default.fileExists(atPath: stop), !queue.sync(execute: { stopping }) {
                settings.output(settings.extrasOnly ? "Turning the other assistants off…" : "Stopping every assistant…")
                queue.sync { stopAll() }
                if !settings.extrasOnly { exit(0) }
            }
            Thread.sleep(forTimeInterval: settings.tick)
        }
    }
}

/// A supervised daemon writes its own log file (stdout and stderr), so the
/// log survives the supervisor (§4.3).
enum SupervisedLog {
    static func redirectIfSupervised() {
        guard ProcessInfo.processInfo.environment[Supervisor.supervisedKey] == "1" else { return }
        let url = StoragePaths.dataRoot.appendingPathComponent("logs", isDirectory: true).appendingPathComponent("daemon.log")
        try? PrivateStorage.ensureDirectory(url.deletingLastPathComponent(), mode: 0o700)
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue, size > 10 << 20 {
            try? FileManager.default.removeItem(atPath: url.path + ".1")
            try? FileManager.default.moveItem(atPath: url.path, toPath: url.path + ".1")
        }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        fflush(stdout); fflush(stderr)
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)
        setvbuf(stdout, nil, _IOLBF, 0)
    }
}
