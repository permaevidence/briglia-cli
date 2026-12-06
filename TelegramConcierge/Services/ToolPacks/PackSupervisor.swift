import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The install supervisor (plan §4.1 "Supervisor", §4.6, §6.4, §7.3, §10)
//
// `briglia __pack-supervise` is dispatched first in `main` (no assistant
// start-up, no settings, no profile). Its coordinator writes one request
// line to its stdin and keeps the pipe open: EOF is the parent-death signal
// and cancels the install. The supervisor holds `<pin>.lock` (close-on-exec)
// for the whole attempt and reports `PROGRESS` and one `RESULT` line on
// stdout.
//
// Under the lock: re-check `.complete` and `.refused`; recover this pin's
// dead attempt; sweep stale reservations of other pins; reserve the disk;
// allocate g<N>; download and verify every artifact; extract; validate;
// strip quarantine; compare members; make the payload read-only; run the
// self-test; publish under `cancel.lock`. Failure or cancellation: confirm
// the worker group gone, detach a disk image, discard g<N>, delete the
// scratch, release the reservation, acknowledge cancel requests, end the
// record. When a group cannot be proven gone, everything is left for
// recovery.

struct PackInstallRequest: Codable, Equatable, Sendable {
    var pack: String
    var pinsDigest: String
    var hints: [PackAddressHint] = []
    var retryRefusal: Bool = false
    /// `fix` (§7.2): re-validate every member hash of the newest complete
    /// generation; on a mismatch build g<N+1> and retire the old one.
    var repair: Bool = false

    init(pack: String, pinsDigest: String, hints: [PackAddressHint] = [], retryRefusal: Bool = false, repair: Bool = false) {
        self.pack = pack; self.pinsDigest = pinsDigest; self.hints = hints; self.retryRefusal = retryRefusal; self.repair = repair
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        pack = try c.decode(String.self, forKey: .pack)
        pinsDigest = try c.decode(String.self, forKey: .pinsDigest)
        hints = try c.decodeIfPresent([PackAddressHint].self, forKey: .hints) ?? []
        retryRefusal = try c.decodeIfPresent(Bool.self, forKey: .retryRefusal) ?? false
        repair = try c.decodeIfPresent(Bool.self, forKey: .repair) ?? false
    }
}

struct PackInstallResult: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable { case installed, alreadyComplete = "already_complete", failed, cancelled }
    var outcome: Outcome
    var pack: String
    var generation: Int?
    var report: PackFailureReport?
    /// Set once per refusal (§7.3): the owner notice text. The running
    /// assistant queues it on the ordered notice queue (M1c).
    var refusalNotice: String?
    var attemptId: String?
    var seconds: Double?
}

struct PackProgressRecord: Codable, Equatable, Sendable {
    var phase: String
    var bytes: Int64
    var total: Int64
    var attemptId: String?
    var updatedAt: Date
}

final class PackSupervisorFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var _parentGone = false, _term = false, _requested = false
    var parentGone: Bool { get { lock.lock(); defer { lock.unlock() }; return _parentGone } set { lock.lock(); _parentGone = newValue; lock.unlock() } }
    var term: Bool { get { lock.lock(); defer { lock.unlock() }; return _term } set { lock.lock(); _term = newValue; lock.unlock() } }
    var requested: Bool { get { lock.lock(); defer { lock.unlock() }; return _requested } set { lock.lock(); _requested = newValue; lock.unlock() } }
    var cancel: Bool { parentGone || term || requested }
}

enum PackSupervisor {
    static let flags = PackSupervisorFlags()

    static func emit(_ tag: String, _ json: Data) {
        var line = Data(tag.utf8); line.append(0x20); line.append(json); line.append(0x0a)
        line.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let n = write(STDOUT_FILENO, p.baseAddress! + off, p.count - off)
                if n < 0 { if errno == EINTR { continue }; return }
                off += n
            }
        }
    }

    static func finish(_ r: PackInstallResult) -> Never {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        emit("RESULT", (try? enc.encode(r)) ?? Data("{}".utf8))
        exit(r.outcome == .failed ? 1 : r.outcome == .cancelled ? 2 : 0)
    }

    static func readRequest() -> PackInstallRequest? {
        var buf = [UInt8]()
        var byte: UInt8 = 0
        while buf.count < 1 << 20 {
            let n = read(STDIN_FILENO, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            if byte == 0x0a { break }
            buf.append(byte)
        }
        return try? JSONDecoder().decode(PackInstallRequest.self, from: Data(buf))
    }

    /// stdin EOF = the coordinator is gone (§4.1 item 4).
    static func watchParent() {
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while true {
                let n = read(STDIN_FILENO, &byte, 1)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { flags.parentGone = true; return }
            }
        }
    }

    static func main(_ args: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        // Selftests pause here: a SIGTERM now is lost (ignored, no source
        // yet), which is why cancellation travels as stdin EOF (M1c R2).
        PackSeams.pause("supervisor-before-signals")
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        termSource.setEventHandler { flags.term = true }
        termSource.resume()
        guard let req = readRequest() else {
            finish(PackInstallResult(outcome: .failed, pack: "", report: .make("", step: .download, cause: .store_error,
                                                                              details: ["reason": "no install request on stdin"])))
        }
        watchParent()
        PackSeams.crash("supervisor-start")
        let started = Date()
        var r = PackSupervisorRun(request: req).run()
        r.seconds = Date().timeIntervalSince(started)
        finish(r)
    }
}

final class PackSupervisorRun {
    let request: PackInstallRequest
    let table = PackPinTable.compiled
    let selfPath = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path
    var ref: PackPinRef!
    var lock: PackInstallLock!
    var attemptId: String?
    var seenRequests = Set<String>()
    let seenLock = NSLock()
    var lastProgress = Date.distantPast
    var runner: PackWorkerRunner?
    /// Set with the final acknowledgements: requests that arrive later get
    /// that answer, not `accepted` (round-1 review, Q5).
    var finalState: (PackCancelAck.State, [Int32], PackCancelAck.RetainedReason?, String?)?

    init(request: PackInstallRequest) { self.request = request }

    func fail(_ step: PackFailureReport.Step, _ cause: PackFailureReport.Cause, _ details: [String: String] = [:],
              userAction: String? = nil, next: [String] = []) -> PackInstallResult {
        var rep = PackFailureReport.make(request.pack, ref: ref, step: step, cause: cause, details: details, userAction: userAction, next: next)
        if cause == .missing_system_tool, rep.userAction == nil, let tool = details["tool"],
           let action = PackRecipeFailure.missingToolAction(tool, pack: request.pack) {
            rep.userAction = action
            rep.userMustAct = true
            rep.nextActions = ["briglia-toolchain install \(request.pack)"]
        }
        if rep.nextActions.isEmpty { rep.nextActions = ["briglia-toolchain status \(request.pack)"] }
        return PackInstallResult(outcome: cause == .cancelled ? .cancelled : .failed, pack: request.pack, report: rep, attemptId: attemptId)
    }

    func run() -> PackInstallResult {
        guard table.digest == request.pinsDigest else {
            return fail(.download, .release_mismatch, ["reason": "this Briglia binary carries different pins than the one that asked"],
                        next: ["restart Briglia", "briglia toolchain install \(request.pack)"])
        }
        guard let pin = table.pin(request.pack), let platform = table.platform, let pp = pin.platform(platform),
              pp.provider == .private, let digest = pin.digest(for: platform) else {
            return fail(.download, .store_error, ["reason": "\(request.pack) is not a private pack on this platform"])
        }
        ref = PackPinRef(pack: pin.id, version: pin.version, digest: digest)
        guard pp.installedBytes > 0, pp.peakBytes > 0, !pp.artifacts.isEmpty else {
            return fail(.download, .store_error, ["reason": "the pin carries no sizes or artifacts"])
        }
        // The install lock (close-on-exec): wait while another installer has it.
        while true {
            if PackSupervisor.flags.cancel { return fail(.download, .cancelled) }
            switch PackInstallLock.acquire(ref, timeout: 0.5) {
            case .acquired(let l): lock = l
            case .busy:
                if let p = try? PackFS.readJSON(PackProgressRecord.self, PackStorePaths.pinFile(ref, "progress")) { progress(p.phase, p.bytes, p.total, write: false) }
                continue
            case .failed(let why): return fail(.permission, .no_permission, ["reason": why])
            }
            break
        }
        defer { lock.release() }
        let refused: Bool
        do { refused = try PackStore.refusalUnderLock(lock) != nil } catch { return fail(.refused, .store_error, ["reason": "\(error)"]) }
        // `retry` of a refusal that a failed repair left beside a complete
        // generation (round-1 review, R1) is a repair too: the old
        // generation is checked, and rebuilt when damaged.
        let retrying = refused && request.retryRefusal
        if let g = PackStore.highestSelectable(ref) {
            guard request.repair || retrying else { return PackInstallResult(outcome: .alreadyComplete, pack: pin.id, generation: g) }
            // `fix`: recovery first (it clears orphaned installer workers),
            // then the full hash check; a clean generation is left as it is.
            let rec = PackRecovery.recover(lock)
            if var rep = rec.report {
                rep.pack = pin.id
                return PackInstallResult(outcome: .failed, pack: pin.id, report: rep)
            }
            guard let damage = PackRepair.damage(ref, generation: g, pinned: pp.members, membersDigest: pp.membersDigest) else {
                if retrying {
                    do { try PackStore.clearRefusalForRetry(lock) } catch { return fail(.refused, .store_error, ["reason": "\(error)"]) }
                }
                return PackInstallResult(outcome: .alreadyComplete, pack: pin.id, generation: g)
            }
            repairing = (g, damage)
            progress("repair", 0, 1)
        }
        var strict = false
        do {
            if refused {
                guard request.retryRefusal else {
                    return fail(.refused, .hash_mismatch_repeated, ["reason": "an earlier download did not match its fingerprint twice"],
                                userAction: "Briglia refused this download twice. Check the network, then run `briglia-toolchain retry \(pin.id)`.",
                                next: ["briglia-toolchain retry \(pin.id)"])
                }
                try PackStore.clearRefusalForRetry(lock)
                strict = true
            }
        } catch { return fail(.refused, .store_error, ["reason": "\(error)"]) }
        let rec = PackRecovery.recover(lock)
        if var rep = rec.report {
            rep.pack = pin.id
            return PackInstallResult(outcome: .failed, pack: pin.id, report: rep)
        }
        PackRecovery.sweepStaleReservations(except: ref)
        let aid = RuntimeFS.randomHex(8)
        attemptId = aid
        switch PackStore.reserve(lock, attemptId: aid, peakBytes: pp.peakBytes) {
        case .admitted: break
        case .diskFull(let rep), .blocked(let rep): return PackInstallResult(outcome: .failed, pack: pin.id, report: rep)
        case .failed(let why): return fail(.disk, .store_error, ["reason": why])
        }
        let gen: (generation: Int, dir: URL)
        do { gen = try PackStore.allocateGeneration(lock, attemptId: aid, supervisor: .current) } catch {
            try? PackStore.releaseReservation(lock, attemptId: aid)
            return fail(.unpack, .store_error, ["reason": "\(error)"])
        }
        let scratch = PackRecovery.scratchDir(ref, attemptId: aid)
        watchCancelRequests()
        let runner = PackWorkerRunner(lock: lock, selfPath: selfPath, shouldCancel: { PackSupervisor.flags.cancel })
        self.runner = runner
        do {
            try PackFS.ensureDir(scratch)
            PackSeams.crash("after-allocate")
            try build(pin: pin, pp: pp, gen: gen, scratch: scratch, runner: runner, strict: strict)
            return try publish(pin: pin, pp: pp, gen: gen, scratch: scratch)
        } catch let f as PackRecipeFailure {
            return abandon(gen: gen.generation, scratch: scratch, failure: f)
        } catch let refusal as PackRefusalRaised {
            return abandon(gen: gen.generation, scratch: scratch, failure: refusal.failure, refusal: refusal)
        } catch {
            return abandon(gen: gen.generation, scratch: scratch, failure: PackRecipeFailure(step: .unpack, cause: .store_error, details: ["reason": "\(error)"]))
        }
    }

    // MARK: building the candidate

    func build(pin: PackPin, pp: PackPlatformPin, gen: (generation: Int, dir: URL), scratch: URL,
               runner: PackWorkerRunner, strict: Bool) throws {
        let extractor = PackExtractor(runner: runner, scratch: scratch, gen: gen.dir, pp: pp)
        let total = pp.artifacts.reduce(Int64(0)) { $0 + $1.size }
        // Wheels belong to a lock (the python pack, §4.2); a pin with one and
        // not the other is refused before anything is downloaded.
        let hasWheels = pp.artifacts.contains { $0.kind == "wheel" }
        if hasWheels || pp.lockSha256 != nil || pp.lockText != nil, let why = PackPythonRecipe.lockProblem(pp) {
            throw PackRecipeFailure(step: .download, cause: .store_error, details: ["reason": why])
        }
        var before: Int64 = 0
        for (i, a) in pp.artifacts.enumerated() {
            if PackSupervisor.flags.cancel { throw PackRecipeFailure(step: .download, cause: .cancelled, details: [:]) }
            let file = scratch.appendingPathComponent("a\(i)")
            let base = before
            progress("download", base, total)
            switch PackFetch.run(a, hints: request.hints, to: file, strict: strict, shouldCancel: { PackSupervisor.flags.cancel },
                                 progress: { [weak self] p in self?.progress("download", base + p.bytes, total) }) {
            case .verified: break
            case .refused(let actual, let urls):
                throw PackRefusalRaised(actual: actual, urls: urls, artifact: a)
            case .failed(let f):
                var d = f.details
                d["artifact"] = a.name
                throw PackRecipeFailure(step: f.cause == .hash_mismatch ? .hash : .download, cause: f.cause, details: d,
                                        userAction: f.cause == .network_blocked ? "This network is blocking downloads; try another Wi-Fi." : nil)
            }
            PackSeams.crash("after-download")
            before += a.size
            if a.kind == "wheel" {
                try PackPythonRecipe.stageWheel(a, file: file, scratch: scratch)
                continue
            }
            progress("unpack", before, total)
            try extractor.extract(a, index: i, file: file)
            try? FileManager.default.removeItem(at: file)
            PackSeams.crash("after-extract")
        }
        if pp.lockSha256 != nil {
            progress("packages", total, total)
            if PackSupervisor.flags.cancel { throw PackRecipeFailure(step: .unpack, cause: .cancelled, details: [:]) }
            try PackPythonRecipe.install(pp, gen: gen.dir, scratch: scratch, runner: runner)
        }
        try PackGeneratedFiles.write(pp.generated, into: gen.dir)
        try PackPayload.validate(gen.dir, bound: pp.installedBytes * 5 / 4)
        try PackQuarantine.strip(gen.dir)
        if !pp.members.isEmpty {
            let actual = try PackPayload.members(gen.dir)
            if let why = PackPayload.compare(actual, pinned: pp.members) {
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "the payload differs from its pinned members: \(why)"])
            }
        } else if let want = pp.membersDigest {
            // §32.3: the same exact comparison, through the digest of the list.
            let actual = try PackPayload.members(gen.dir)
            if let why = PackPayload.compareDigest(actual, digest: want, count: pp.memberCount) {
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "the payload differs from its pinned members: \(why)"])
            }
        }
        try PackFS.makeReadOnly(gen.dir)
        progress("selftest", total, total)
        PackSeams.crash("before-selftest")
        let st = PackSelfTestRunner.run(pin.selfTest, gen: gen.dir, scratch: scratch, runner: runner)
        if let f = st.failure { throw f }
        selfTestSeconds = st.seconds
    }

    var selfTestSeconds: Double = 0
    /// `fix` found this generation damaged; the new one replaces it.
    var repairing: (generation: Int, damage: String)?

    // MARK: publication (serialised with cancel requests, §6.4)

    func publish(pin: PackPin, pp: PackPlatformPin, gen: (generation: Int, dir: URL), scratch: URL) throws -> PackInstallResult {
        let members = pp.members.isEmpty ? try PackPayload.members(gen.dir) : pp.members
        let marker = PackCompleteMarker(pack: pin.id, version: pin.version, pinDigest: ref.digest, generation: gen.generation,
                                        platform: table.platform!.rawValue, members: members,
                                        selfTest: .init(result: "passed", seconds: selfTestSeconds), dependsOn: [], publishedAt: Date())
        PackSeams.pause("before-publish")
        // Nothing is published while any worker of this attempt is unproven.
        if let left = runner?.unconfirmed, !left.isEmpty {
            return abandon(gen: gen.generation, scratch: scratch,
                           failure: PackRecipeFailure(step: .unpack, cause: .survivors_unconfirmed,
                                                      details: ["pids": left.map { "\($0.pid)" }.joined(separator: ",")]))
        }
        let cl = try PackCancel.takeCancelLock(ref)
        if !PackCancel.requests(ref, attemptId: attemptId!).isEmpty || PackSupervisor.flags.cancel {
            cl.release()
            return abandon(gen: gen.generation, scratch: scratch, failure: PackRecipeFailure(step: .unpack, cause: .cancelled, details: [:]))
        }
        do { try PackStore.publish(lock, marker: marker) } catch {
            cl.release()
            throw error
        }
        cl.release()
        // A repair retires every older selectable generation of this pin
        // (never moved, never deleted: §7.2 `fix`).
        if repairing != nil {
            for g in PackStore.generations(of: ref) where g.generation < gen.generation && g.selectable {
                try? PackStore.retire(lock, generation: g.generation, replacedBy: gen.generation)
            }
        }
        PackSeams.crash("after-publish")
        PackSeams.pause("after-publish")
        try? PackRecovery.removeScratch(scratch)
        try? PackStore.releaseReservation(lock, attemptId: attemptId!)
        try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, "progress"))
        try? PackStore.clearAttempt(lock)
        return PackInstallResult(outcome: .installed, pack: pin.id, generation: gen.generation, attemptId: attemptId)
    }

    // MARK: failure and cancellation

    func abandon(gen: Int, scratch: URL, failure: PackRecipeFailure, refusal: PackRefusalRaised? = nil) -> PackInstallResult {
        let aid = attemptId!
        var result = fail(failure.step, failure.cause, failure.details, userAction: failure.userAction)
        // Whatever cause ended the attempt, a worker group that was not
        // proven gone keeps everything for recovery (round-1 review, R4).
        let left = runner?.unconfirmed ?? []
        if failure.cause == .survivors_unconfirmed || !left.isEmpty {
            let pids = left.map(\.pid) + (failure.details["pids"] ?? "").split(separator: ",").compactMap { Int32($0) }
            if failure.cause != .survivors_unconfirmed {
                result = fail(.unpack, .survivors_unconfirmed, ["pids": pids.map(String.init).joined(separator: ","),
                                                                "ended_by": failure.cause.rawValue],
                              userAction: PackRecoveryOutcome(kind: .survivors(left)).report?.userAction)
            }
            finalAcks(.survivorsUnconfirmed, pids: pids, clear: false)
            PackSeams.pause("after-final-acks")
            return result
        }
        if let unresolved = PackRecovery.resolveDiskImage(scratch, lock: lock, record: PackStorePaths.pinFile(ref, "attempt.json")) {
            finalAcks(.stoppedRetained, clear: false, reason: .attachUnresolved, detail: unresolved)
            return fail(.unpack, .attach_unresolved, ["reason": unresolved],
                        userAction: "An interrupted disk-image install may still be completing. Restarting the Mac resolves it.")
        }
        PackSeams.crash("abandon-start")
        do {
            _ = try PackStore.discardAttemptGeneration(lock)
            try PackRecovery.removeScratch(scratch)
            try PackStore.releaseReservation(lock, attemptId: aid)
            try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, "progress"))
            if let refusal {
                try PackStore.recordRefusal(lock, actualSha256: refusal.actual, urls: refusal.urls)
                let name = table.pin(request.pack)?.names["en"] ?? request.pack
                result.refusalNotice = "Briglia refused a download of \(name): the file did not match its fingerprint twice. This can mean tampering or a network problem. Nothing was installed."
            }
        } catch {
            finalAcks(.stoppedRetained, clear: false, reason: .cleanupFailed, detail: "\(error)")
            return fail(.unpack, .store_error, ["reason": "cleanup after \(failure.cause.rawValue) failed: \(error)"])
        }
        finalAcks(.stopped, clear: true)
        return result
    }

    /// Final acknowledgements under `cancel.lock`; with `clear`, the attempt
    /// record ends in the same critical section, so a late requester reads
    /// `not_running`.
    func finalAcks(_ state: PackCancelAck.State, pids: [Int32] = [], clear: Bool,
                   reason: PackCancelAck.RetainedReason? = nil, detail: String? = nil) {
        guard let aid = attemptId, let cl = try? PackCancel.takeCancelLock(ref) else { return }
        defer { cl.release() }
        seenLock.lock(); finalState = (state, pids, reason, detail); seenLock.unlock()
        // A retained attempt stays "live" until this process exits: requests
        // admitted after this pass get this answer at once (round-2, C2).
        if !clear { PackCancel.writeFinal(ref, attemptId: aid, PackCancelAck(state: state, pids: pids, reason: reason, detail: detail, at: Date())) }
        for r in PackCancel.requests(ref, attemptId: aid) {
            PackCancel.ack(ref, requestId: r.requestId, state, pids: pids, reason: reason, detail: detail, holdingCancelLock: true)
        }
        if clear { try? PackStore.clearAttempt(lock) }
    }

    // MARK: cancel requests and progress

    func watchCancelRequests() {
        guard let aid = attemptId, let ref else { return }
        if PackSeams.env("BRIGLIA_PACK_TEST_NO_CANCEL_WATCHER") != nil { return }   // selftests only
        Thread.detachNewThread { [self] in
            while self.lock.isHeld {
                for r in PackCancel.requests(ref, attemptId: aid) {
                    self.seenLock.lock()
                    let fresh = self.seenRequests.insert(r.requestId).inserted
                    let final = self.finalState
                    self.seenLock.unlock()
                    if let final { PackCancel.ack(ref, requestId: r.requestId, final.0, pids: final.1, reason: final.2, detail: final.3) }
                    else if fresh { PackCancel.ack(ref, requestId: r.requestId, .accepted) }
                    PackSupervisor.flags.requested = true
                }
                sleep(1)
            }
        }
    }

    func progress(_ phase: String, _ bytes: Int64, _ total: Int64, write: Bool = true) {
        guard Date().timeIntervalSince(lastProgress) >= 1 || bytes == total else { return }
        lastProgress = Date()
        let p = PackProgressRecord(phase: phase, bytes: bytes, total: total, attemptId: attemptId, updatedAt: Date())
        if write, ref != nil { try? PackFS.writeJSON(p, PackStorePaths.pinFile(ref, "progress")) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(p) { PackSupervisor.emit("PROGRESS", d) }
    }
}

struct PackRefusalRaised: Error {
    var actual: [String]
    var urls: [String]
    var artifact: PackArtifact
    var failure: PackRecipeFailure {
        PackRecipeFailure(step: .refused, cause: .hash_mismatch_repeated,
                          details: ["artifact": artifact.name, "sha256_expected": artifact.sha256,
                                    "sha256_actual": actual.joined(separator: ","), "url": urls.joined(separator: " ")],
                          userAction: "Briglia refused this download: it did not match its fingerprint twice. This can mean tampering or a network problem. Check the network, then run `briglia-toolchain retry`.")
    }
}

// MARK: - `fix`: the full hash check of a published generation (§6.2, §7.2)

enum PackRepair {
    /// nil when every member of `g<generation>` matches its pinned type,
    /// size, SHA-256 and link target, and nothing else is present; otherwise
    /// the first difference. Pinned members are the compiled ones, or the
    /// marker's for a pin whose members are recorded at install (python).
    /// `membersDigest` (§32.3): the marker's recorded list must still have
    /// the compiled digest before it is trusted for the comparison.
    static func damage(_ ref: PackPinRef, generation: Int, pinned: [PackMember], membersDigest: String? = nil) -> String? {
        let dir = PackStorePaths.genDir(ref, generation)
        guard RuntimeFS.kind(dir.path) == .directory else { return "the version folder is missing" }
        let want: [PackMember]
        if !pinned.isEmpty { want = pinned } else if let m = PackStore.marker(PackGenRef(pin: ref, generation: generation)) {
            if let membersDigest, PackPayload.membersDigest(m.members) != membersDigest {
                return "the .complete marker's member list does not match the pinned members digest"
            }
            want = m.members
        } else { return "the .complete marker cannot be read" }
        let actual: [PackMember]
        do { actual = try PackPayload.members(dir) } catch { return "the payload cannot be read: \(error)" }
        return PackPayload.compare(actual, pinned: want)
    }
}
