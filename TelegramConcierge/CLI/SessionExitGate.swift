import Foundation

/// (0.2.80) The one decision between a long-lived session's upgrade-barrier
/// watcher (`MemberEntry.startSessionBarrierWatch`, its own thread), an
/// operation that ends through its own answer (setup-api's wait-mode
/// sign-in) and setup-api's response path. Under one lock:
///
/// - the watcher records that the barrier is ending this session, which
///   closes admission whether or not wait mode has registered yet;
/// - wait mode registers before it starts anything, and is refused once the
///   watcher has decided (it then starts and answers nothing);
/// - the response path asks before writing (a forced exit begun: write
///   nothing) and reports after writing, when the exit status is chosen: 75
///   when the barrier is ending a registered wait mode, the answer's own
///   otherwise.
///
/// Only wait mode registers. For every other verb and session the gate
/// changes nothing: the watcher exits as it always has.
final class SessionExitGate: @unchecked Sendable {
    nonisolated(unsafe) static var shared = SessionExitGate()

    enum WatcherAction {
        /// No registered wait mode: the watcher's existing exit.
        case exitNow
        /// Run this, then (false: its bound passed) force the exit.
        case handshake(@Sendable () -> Bool)
        /// The answer is written and its exit status chosen: it exits.
        case answerOwnsExit
    }

    private let condition = NSCondition()
    private var ending = false
    private var forced = false
    private var handshake: (@Sendable () -> Bool)?
    private var writing = false
    private var answered = false

    /// Wait mode, before it starts anything. False: the barrier is already
    /// ending this session (start nothing, answer nothing).
    func register(_ handshake: @escaping @Sendable () -> Bool) -> Bool {
        condition.lock(); defer { condition.unlock() }
        if ending { return false }
        self.handshake = handshake
        return true
    }

    /// The watcher, on seeing an open barrier: the barrier ends this
    /// session from now on; what to do next.
    func watcherDecides() -> WatcherAction {
        condition.lock(); defer { condition.unlock() }
        ending = true
        guard let handshake else { return .exitNow }
        return answered ? .answerOwnsExit : .handshake(handshake)
    }

    /// The handshake's wait, on the watcher's thread (never the main
    /// actor's): true once the answer is written, within `seconds`.
    func waitAnswered(seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        condition.lock(); defer { condition.unlock() }
        while !answered {
            if !condition.wait(until: deadline) { return answered }
        }
        return true
    }

    /// The watcher, when a handshake's bound passed: the forced exit begins.
    /// A response that has not begun writing will write nothing; one that is
    /// writing gets up to `grace` seconds to finish first.
    func watcherForces(grace: Double = 2) {
        let deadline = Date().addingTimeInterval(grace)
        condition.lock(); defer { condition.unlock() }
        forced = true
        while writing && !answered {
            if !condition.wait(until: deadline) { break }
        }
    }

    /// setup-api, before it writes its answer. False: a forced barrier exit
    /// is under way (write nothing; it ends the process).
    func beginAnswer() -> Bool {
        condition.lock(); defer { condition.unlock() }
        if forced { return false }
        writing = true
        return true
    }

    /// setup-api, once its answer is written: the exit status.
    func answerWritten(normal: Int32) -> Int32 {
        condition.lock(); defer { condition.unlock() }
        writing = false
        answered = true
        condition.broadcast()
        return handshake != nil && ending ? 75 : normal
    }
}
