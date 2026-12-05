import Foundation

// MARK: - Cancellation handshake (plan §6.4, r2-6, r3-4, r4-4)
//
// Requester:
//   1. take `<pin>.cancel.lock` (short flock);
//   2. read the attempt: `.complete` for its generation → already_complete;
//      no live attempt → not_running; otherwise write
//      `cancel.d/<requestId>.json` (temp, rename): one file per requester;
//   3. release; then wait up to 15 s for `cancel.d/<requestId>.ack` to say
//      `stopped` (else `cancel_pending` with the last state).
// Supervisor: checks `cancel.d/` every second; acknowledges `accepted`, then
// `stopped` (or `survivors_unconfirmed`) only once its worker group is
// confirmed gone. Publication takes `cancel.lock` and renames `.complete`
// into place only when no request names the attempt, so a request is seen
// before publication or answered `already_complete` after it.
// `/stop` never cancels a download.

struct PackCancelRequest: Codable, Equatable, Sendable {
    var attemptId: String
    var requestId: String
    var requester: PackProcessRef
    var at: Date
}

struct PackCancelAck: Codable, Equatable, Sendable {
    /// `stopped_retained`: the supervisor stopped but kept the attempt (an
    /// unresolved disk-image attach or a failed cleanup): nothing was removed.
    enum State: String, Codable, Sendable { case accepted, stopped, stoppedRetained = "stopped_retained", survivorsUnconfirmed = "survivors_unconfirmed" }
    /// Why a `stopped_retained` attempt was kept (M1b Codex note 3): an
    /// unresolved disk-image attach, or a cleanup that failed.
    enum RetainedReason: String, Codable, Sendable { case attachUnresolved = "attach_unresolved", cleanupFailed = "cleanup_failed" }
    var state: State
    var pids: [Int32] = []
    var reason: RetainedReason?
    var detail: String?
    var at: Date
}

enum PackCancel {
    static func dir(_ ref: PackPinRef) -> URL { PackStorePaths.pinFile(ref, "cancel.d") }
    static func lockURL(_ ref: PackPinRef) -> URL { PackStorePaths.pinFile(ref, "cancel.lock") }
    static let ackTimeout: TimeInterval = 15

    static func takeCancelLock(_ ref: PackPinRef) throws -> PackFlock {
        try PackFS.ensureDir(PackStorePaths.packDir(ref.pack))
        switch PackFlock.take(lockURL(ref), mode: .exclusive, create: true, timeout: 10) {
        case .locked(let f): return f
        case .busy: throw PackStoreError("\(ref.stem).cancel.lock is busy")
        case .absent: throw PackStoreError("\(ref.stem).cancel.lock could not be created")
        case .failed(let why): throw PackStoreError(why)
        }
    }

    enum RequestOutcome: Equatable {
        case alreadyComplete(generation: Int)
        case notRunning
        case requested(requestId: String, attemptId: String)
    }

    /// The attempt is live when its record names a supervisor that is alive
    /// (same pid and start time) and the install lock is held.
    static func liveAttempt(_ ref: PackPinRef) -> PackAttemptRecord? {
        guard let a = try? PackStore.attempt(ref), let sup = a.supervisor, sup.isAlive else { return nil }
        if let b = a.bootId, let now = RuntimeProcessIdentity.bootId(), b != now { return nil }
        switch PackFlock.take(PackStorePaths.pinFile(ref, "lock"), mode: .exclusive, create: false) {
        case .busy: return a
        default: return nil       // our probe got it (released at once): nobody holds it
        }
    }

    static func request(_ ref: PackPinRef) throws -> RequestOutcome {
        let lock = try takeCancelLock(ref)
        defer { lock.release() }
        if let a = try? PackStore.attempt(ref),
           RuntimeFS.kind(PackStorePaths.genSidecar(ref, a.generation, "complete").path) == .regular {
            return .alreadyComplete(generation: a.generation)
        }
        guard let a = liveAttempt(ref) else { return .notRunning }
        let req = PackCancelRequest(attemptId: a.attemptId, requestId: RuntimeFS.randomHex(8), requester: .current, at: Date())
        try PackFS.ensureDir(dir(ref))
        try PackFS.writeJSON(req, dir(ref).appendingPathComponent("\(req.requestId).json"))
        // The attempt already reached its final state: answer now, under the
        // same lock its supervisor wrote that state with.
        if let final = try? PackFS.readJSON(PackCancelAck.self, finalURL(ref, attemptId: a.attemptId)) {
            ack(ref, requestId: req.requestId, final.state, pids: final.pids, reason: final.reason, detail: final.detail, holdingCancelLock: true)
        }
        return .requested(requestId: req.requestId, attemptId: a.attemptId)
    }

    enum WaitOutcome: Equatable {
        case stopped
        /// Stopped, but its attempt was kept (nothing removed), with the
        /// supervisor's reason when it gave one.
        case stoppedRetained(PackCancelAck.RetainedReason?, String?)
        case survivorsUnconfirmed([Int32])
        /// No `stopped` within the timeout; the last acknowledgement seen.
        case pending(String)
        /// The attempt published meanwhile (its supervisor never saw us).
        case alreadyComplete
    }

    static func wait(_ ref: PackPinRef, requestId: String, attemptId: String, timeout: TimeInterval = ackTimeout) -> WaitOutcome {
        let ackURL = dir(ref).appendingPathComponent("\(requestId).ack")
        let reqURL = dir(ref).appendingPathComponent("\(requestId).json")
        let end = Date().addingTimeInterval(timeout)
        var last = "none"
        // A final answer ends the request; a pending one stays for the
        // supervisor (or, once stale, for recovery).
        func done(_ w: WaitOutcome) -> WaitOutcome { try? PackFS.unlinkFile(ackURL); try? PackFS.unlinkFile(reqURL); return w }
        while true {
            if let ack = try? PackFS.readJSON(PackCancelAck.self, ackURL) {
                last = ack.state.rawValue
                switch ack.state {
                case .stopped: return done(.stopped)
                case .stoppedRetained: return done(.stoppedRetained(ack.reason, ack.detail))
                case .survivorsUnconfirmed: return done(.survivorsUnconfirmed(ack.pids))
                case .accepted: break
                }
            } else if RuntimeFS.kind(reqURL.path) == .absent {
                // Recovery deleted it as stale: the attempt is over.
                return done(.stopped)
            }
            if let a = try? PackStore.attempt(ref), a.attemptId == attemptId,
               RuntimeFS.kind(PackStorePaths.genSidecar(ref, a.generation, "complete").path) == .regular {
                return done(.alreadyComplete)
            }
            if Date() >= end { return .pending(last) }
            usleep(100_000)
        }
    }

    /// Request, then wait: `remove`, the menu and the Mac app use this.
    static func cancelAndWait(_ ref: PackPinRef, timeout: TimeInterval = ackTimeout) throws -> WaitOutcome? {
        switch try request(ref) {
        case .alreadyComplete: return .alreadyComplete
        case .notRunning: return nil
        case .requested(let rid, let aid): return wait(ref, requestId: rid, attemptId: aid, timeout: timeout)
        }
    }

    // MARK: supervisor side

    static func finalURL(_ ref: PackPinRef, attemptId: String) -> URL { dir(ref).appendingPathComponent("\(attemptId).final") }

    /// Written under `cancel.lock` by the final pass of an attempt that is
    /// kept (survivors, unresolved attach); recovery clears it as stale.
    static func writeFinal(_ ref: PackPinRef, attemptId: String, _ a: PackCancelAck) {
        try? PackFS.ensureDir(dir(ref))
        try? PackFS.writeJSON(a, finalURL(ref, attemptId: attemptId))
    }

    static func requests(_ ref: PackPinRef, attemptId: String) -> [PackCancelRequest] {
        PackFS.names(in: dir(ref)).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap {
            try? PackFS.readJSON(PackCancelRequest.self, dir(ref).appendingPathComponent($0))
        }.filter { $0.attemptId == attemptId }
    }

    /// Acknowledgements move only forward (round-1 review, R7): a final
    /// `stopped`/`survivors_unconfirmed` is never replaced. Every write
    /// happens under `cancel.lock` (`holdingCancelLock`: the caller has it).
    static func ack(_ ref: PackPinRef, requestId: String, _ state: PackCancelAck.State, pids: [Int32] = [],
                    reason: PackCancelAck.RetainedReason? = nil, detail: String? = nil, holdingCancelLock: Bool = false) {
        var lock: PackFlock?
        if !holdingCancelLock {
            guard let l = try? takeCancelLock(ref) else { return }
            lock = l
        }
        defer { lock?.release() }
        let url = dir(ref).appendingPathComponent("\(requestId).ack")
        if let old = try? PackFS.readJSON(PackCancelAck.self, url), old.state != .accepted { return }
        try? PackFS.writeJSON(PackCancelAck(state: state, pids: pids, reason: reason, detail: detail, at: Date()), url)
    }

    /// Under the install lock: requests and acks that name another attempt
    /// (or cannot be read) are stale.
    static func clearStale(_ lock: PackInstallLock, keepAttempt: String?) {
        let d = dir(lock.ref)
        for name in PackFS.names(in: d) where !name.hasPrefix(".") {
            let url = d.appendingPathComponent(name)
            if name.hasSuffix(".json"), let r = try? PackFS.readJSON(PackCancelRequest.self, url), r.attemptId == keepAttempt { continue }
            if name.hasSuffix(".ack") {
                let req = d.appendingPathComponent(String(name.dropLast(4)) + ".json")
                if let r = try? PackFS.readJSON(PackCancelRequest.self, req), r.attemptId == keepAttempt { continue }
            }
            try? PackFS.unlinkFile(url)
        }
    }
}
