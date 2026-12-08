import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Ending this Briglia on request: the app-socket requests `quit` and
/// `quit_cancel`, and the browser menu's Stop under a host.
///
/// (The older request `stop` keeps its meaning: it interrupts the task in
/// progress and the process goes on.)
///
/// **The latest-attempt rule.** A sender numbers its attempts with a
/// sequence number that only grows. This process keeps ONE value: the
/// attempt with the highest number it has seen, and what it decided for it.
/// A request is decided in one step on the main actor, with no suspension
/// between the checks and their effect:
///
///  1. a number lower than the kept one: `superseded`, nothing happens;
///  2. the kept number again: the kept decision again, nothing happens (a
///     sender that got no reply asks again, on any connection, and gets its
///     one decision);
///  3. another instance's id: `stale`;
///  4. a quit was already accepted: refused, `closing`;
///  5. a hand-over while `/restart` would be refused: refused, `busy:<which>`;
///  6. a stop "if idle" while a task runs: refused, `busy:task`, and nothing
///     is written;
///  7. otherwise accepted: admission closes; a hosted Briglia asked to stop
///     writes the intent (`HostIntent`), and if that cannot be made durable
///     the answer is refused, `intent_write_failed`, with admission open
///     again; then the reply, then a running task is stopped, then the
///     ordinary graceful shutdown with its exit record, in that order
///     whatever else arrives, inside one deadline counted from here.
///
/// A cancel closes its attempt as refused (`cancelled`) unless that attempt
/// was accepted; an older cancel changes nothing.
///
/// One kept value cannot be evicted. The in-place restart loses it together
/// with every connection of the old image, so nothing sent to the old image
/// can take effect later; and after an accepted quit there is no in-place
/// restart at all (`refusesReexec`).
@MainActor
final class HostQuit {
    static let shared = HostQuit()

    struct Decision: Equatable {
        /// `accepted`, `refused`, `stale`, `superseded` (and `cancelled`
        /// for the answer to a cancel).
        var decision: String
        /// Only with `refused`.
        var reason: String?

        static let accepted = Decision(decision: "accepted", reason: nil)
        static let stale = Decision(decision: "stale", reason: nil)
        static let superseded = Decision(decision: "superseded", reason: nil)
        static func refused(_ reason: String) -> Decision { Decision(decision: "refused", reason: reason) }
        static let cancelled = refused("cancelled")
    }

    struct Request: Equatable {
        var attempt: String
        var seq: Int64
        var instanceID: String
        /// false: a hand-over.
        var stop: Bool
        /// false: "the sender saw no task".
        var confirmed: Bool
    }

    /// What the decision step needs from the running assistant. The real one
    /// is `Surface.live(manager)`; selftests pass their own.
    struct Surface {
        var instanceID: String
        var hosted: Bool
        var taskActive: @MainActor () -> Bool
        /// Why `/restart` would be refused now, or nil.
        var restartBlocker: @MainActor () -> String?
        /// Only after the stop is accepted: it refuses waiting settings
        /// writers, which a refused stop must leave alone.
        var closeAdmission: @MainActor () -> Void
        var writeStopIntent: @MainActor (_ requestID: String) -> HostIntent.StopWrite
    }

    private(set) var latest: (seq: Int64, attempt: String, decision: Decision)?
    private(set) var acceptedAttempt: String?
    /// What was accepted is a stop (a hand-over accepted first can still
    /// be followed by the page's Stop; never the other way round).
    private(set) var acceptedStop = false

    // The accepted request owns the shutdown. Its order is fixed: the reply
    // leaves, then a running task is stopped (with its stop on record),
    // then the graceful shutdown is asked for. Whatever else wants the
    // process to end meanwhile (a restart that gives way, a signal) changes
    // nothing in that order. After an accepted quit the teardown closes
    // nothing while an answer is still owed (`seal`), and from then on no
    // quit is admitted. Without an accepted quit nothing is owed: a
    // shutdown that a signal started waits for none of this.
    private var openDeliveries = Set<Int>()
    /// Results of settings saves on their way to their callers (the socket,
    /// the page, a phone).
    private var openSaves = Set<Int>()
    private var lastDelivery = 0
    /// Accepted requests between their reply and the end of their task stop.
    private var carrying = 0
    /// The teardown is committed to closing: no quit or Stop is admitted.
    private(set) var sealed = false
    /// A signal arrived after a quit was accepted. It only joined.
    private(set) var joinedBySignal = false
    /// When the first quit was accepted (system uptime).
    private(set) var acceptedAt: Double?
    /// How long the page's answer to Stop may take to leave before the
    /// teardown stops waiting for it.
    static let deliveryLimitSeconds: Double = 5
    /// The same for an answer on the socket.
    static let socketReplySeconds: Double = 2
    /// How long, from the acceptance, the shutdown waits for a settings
    /// save that was admitted before it: longer than the longest thing a
    /// writer waits for itself (the mail poller it replaces: 10 s).
    static let writerLimitSeconds: Double = 12
    /// What is left after the writer's limit for a save's answer to reach
    /// its caller.
    static let saveReplySeconds: Double = 2
    /// The ONE bound of an accepted quit, counted from its acceptance and
    /// never moved: by then the process has exited (exit 0 all the same).
    static let gracefulLimitSeconds: Double = 16
    /// By when the cleanup of the child processes is over: what follows it
    /// (the exit record, the exit) has the rest of the bound.
    static let cleanupLimitSeconds: Double = 15
    /// What the forced end may spend on its children.
    static let forcedCleanupSeconds: Double = 1
    /// When the forced end starts, so that its cleanup is over by
    /// `cleanupLimitSeconds`: after the writer's limit plus the save's
    /// answer.
    static let forceAfterSeconds: Double = cleanupLimitSeconds - forcedCleanupSeconds
    /// The last resort: a thread of its own ends the process here, whatever
    /// still holds the main actor (a synchronous step of the cleanup, a
    /// write that does not return). `HostExitPlan.armHardStop`.
    static let hardStopSeconds: Double = 15.5
    /// What the hard stop gives the final record before it ends the process.
    static let hardStopRecordSeconds: Double = 0.25

    /// Until when the shutdown waits for a settings writer after an
    /// accepted quit (system uptime); nil without one.
    var writerDeadline: Double? { acceptedAt.map { $0 + Self.writerLimitSeconds } }

    /// A quit was accepted in this process: it is closing.
    var accepted: Bool { acceptedAttempt != nil }

    /// Read from any thread (the restart path, status lines).
    nonisolated static var refusesReexec: Bool { HostExitPlan.closing }

    static let closingText = "Briglia is shutting down. / Briglia si sta chiudendo."

    // MARK: The decision

    func quit(_ request: Request, on surface: Surface) -> Decision {
        if let kept = latest {
            if request.seq < kept.seq { return .superseded }
            if request.seq == kept.seq { return kept.decision }
        }
        let decision = decide(request, on: surface)
        latest = (request.seq, request.attempt, decision)
        return decision
    }

    private func decide(_ request: Request, on surface: Surface) -> Decision {
        if request.instanceID != surface.instanceID { return .stale }
        if accepted { return .refused("closing") }
        if !request.stop, let blocker = surface.restartBlocker() { return .refused("busy:\(blocker)") }
        if request.stop, !request.confirmed, surface.taskActive() { return .refused("busy:task") }
        if let refusal = accept(requestID: request.attempt, stop: request.stop, on: surface) { return refusal }
        return .accepted
    }

    /// Row 7 up to the reply: the intent written, admission closed. nil:
    /// accepted. Both happen in this one step on the main actor, so nothing
    /// is admitted in between; the fallible write goes first, and only an
    /// accepted stop touches admission (closing it refuses settings writers
    /// that were waiting, which cannot be undone).
    private func accept(requestID: String, stop: Bool, on surface: Surface) -> Decision? {
        var counter: Int?
        if surface.hosted, stop {
            switch surface.writeStopIntent(requestID) {
            case .written(let c), .alreadyDone(let c): counter = c
            case .failed:
                // Also over a `stopped` that is already there: without a
                // new generation the stop could lose to a write prepared
                // against the old one.
                return .refused("intent_write_failed")
            }
        }
        surface.closeAdmission()
        acceptedAttempt = requestID
        acceptedStop = stop
        if acceptedAt == nil {
            let now = ProcessInfo.processInfo.systemUptime
            acceptedAt = now
            HostExitPlan.setDeadline(now + Self.cleanupLimitSeconds)
            Self.deadlineHandler?()
        }
        HostExitPlan.set(reason: stop ? .stop : .handover, requestID: requestID, intentCounter: counter)
        resumeAcceptanceWaiters()
        return nil
    }

    private var acceptanceWaiters: [CheckedContinuation<Void, Never>] = []

    private func resumeAcceptanceWaiters() {
        let waiting = acceptanceWaiters
        acceptanceWaiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    /// Development builds only (the restart's pause seam): returns when a
    /// quit is accepted, or after `limitMilliseconds`.
    func waitUntilAccepted(limitMilliseconds: UInt64) async {
        guard !accepted else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            acceptanceWaiters.append(continuation)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: limitMilliseconds * 1_000_000)
                self.resumeAcceptanceWaiters()
            }
        }
    }

    func cancel(attempt: String, seq: Int64) -> Decision {
        if let kept = latest {
            if seq < kept.seq { return .superseded }
            if seq == kept.seq, kept.decision == .accepted { return .accepted }
        }
        latest = (seq, attempt, .cancelled)
        return Decision(decision: "cancelled", reason: nil)
    }

    enum PillOutcome: Equatable {
        /// This press recorded the stop (a new generation, its own id).
        case recorded
        /// A stop was accepted before: the same outcome, nothing written.
        case alreadyStopping
        /// The intent could not be written: nothing is closed by this press.
        case notRecorded
        /// The process is already closing its page and socket for another
        /// reason (a hand-over, a signal): this press is not admitted and
        /// nothing is written.
        case closing
    }

    /// Stop in the browser menu under a host: row 7 as a confirmed stop,
    /// with an id of its own for each press. A page that says "stopping"
    /// has a recorded stop behind it, also when a hand-over was accepted
    /// before the press: the stop is then written over it (the intent, and
    /// the exit record's reason and id), so the host does not start Briglia
    /// again after the page said it stops.
    func stopPill(on surface: Surface) -> PillOutcome {
        // Sealed: the page's server is closing, so no press can be owed
        // its answer any more. None is admitted, also over an earlier stop.
        if sealed { return .closing }
        if accepted, acceptedStop { return .alreadyStopping }
        return accept(requestID: "pill-" + HostContext.newInstanceID(), stop: true, on: surface) == nil ? .recorded : .notRecorded
    }

    /// Selftests only.
    func resetForTesting() {
        latest = nil
        acceptedAttempt = nil
        acceptedStop = false
        openDeliveries.removeAll()
        openSaves.removeAll()
        carrying = 0
        sealed = false
        joinedBySignal = false
        acceptedAt = nil
        HostExitPlan.reset()
    }

    // MARK: The shutdown's owner

    /// An answer to an accepted quit is on its way (its reply, the same
    /// reply asked again, the answer to its cancel, the page's answer to
    /// Stop). Until `endDelivery` (or the limit) the teardown closes neither
    /// the page's server nor the socket. Once the teardown is sealed nothing
    /// is registered any more (0).
    func beginDelivery(limitSeconds: Double = HostQuit.deliveryLimitSeconds) -> Int {
        guard !sealed else { return 0 }
        lastDelivery += 1
        let id = lastDelivery
        openDeliveries.insert(id)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(limitSeconds * 1_000_000_000))
            self.endDelivery(id)
        }
        return id
    }

    func endDelivery(_ id: Int) { openDeliveries.remove(id) }

    /// The result of a settings save is on its way to its caller, from the
    /// request's arrival until the result is written. It has no limit of
    /// its own: after an accepted quit it is owed until that quit's one
    /// deadline; without an accepted quit it holds nothing up.
    func beginSave() -> Int {
        guard !sealed else { return 0 }
        lastDelivery += 1
        openSaves.insert(lastDelivery)
        return lastDelivery
    }

    func endSave(_ id: Int) { openSaves.remove(id) }

    /// The same for a page served by this process: the answer to one of
    /// its actions, from the request to the response's write.
    nonisolated static let pageAnswers = QuickSetupHTTPServer.OwedAnswer(
        begin: { await MainActor.run { HostQuit.shared.beginSave() } },
        end: { id in await MainActor.run { HostQuit.shared.endSave(id) } })

    /// An answer on the socket that tells its sender this process is
    /// closing, owed through its write (bounded). Nothing is carried out
    /// for it.
    private func owe(_ client: ClientHandle) {
        let token = beginDelivery(limitSeconds: Self.socketReplySeconds)
        Task { @MainActor in
            await client.whenWritten(timeout: Self.socketReplySeconds)
            self.endDelivery(token)
        }
    }

    /// A signal while a quit is accepted: on record, and nothing else. The
    /// accepted request carries its own order through (reply, task stop,
    /// shutdown) and its one deadline bounds it.
    func signalJoined() { joinedBySignal = true }

    /// The teardown's step before it closes the page's server and the
    /// socket. After an accepted quit: every answer that is owed is out
    /// (a quit's answer bounded by its own limit, a save's result by the
    /// quit's deadline) and every accepted request is past its task stop.
    /// Without an accepted quit nothing is owed and nothing is waited for
    /// (a signal's shutdown is what it always was). In the same step the
    /// teardown is sealed: a quit or Stop that arrives later is not
    /// admitted, it sees its connection end.
    func seal() async {
        while acceptedAt != nil, !(openDeliveries.isEmpty && openSaves.isEmpty && carrying == 0) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        sealed = true
    }

    /// Before the interactive chat closes anything on its own exit (its
    /// input ended, `/quit`): an accepted quit that is being carried out
    /// goes first, as before a signal's teardown. Sealed from here: a quit
    /// that arrives while the chat closes is not admitted (nothing it could
    /// be told would still reach it). Without an accepted quit this waits
    /// for nothing.
    func settleBeforeOwnExit() async {
        await seal()
    }

    var deliveriesOpenForTesting: Int { openDeliveries.count }
    var carryingForTesting: Int { carrying }
    var savesOpenForTesting: Int { openSaves.count }

    // MARK: The socket requests

    /// `quit` and `quit_cancel`, decided and answered here without a
    /// suspension. A request with a missing or invalid field decides nothing.
    func handle(type: String, object: [String: Any], ref: String?, manager: ConversationManager, client: ClientHandle) {
        func invalid(_ what: String) {
            var event: [String: Any] = ["type": "error", "message": "\(type): \(what)"]
            if let ref { event["ref"] = ref }
            client.send(event)
        }
        guard let attempt = object["attempt"] as? String, !attempt.isEmpty, attempt.utf8.count <= 128 else { return invalid("missing attempt") }
        // (A JSON `true` is a number to the decoder; it is not a sequence.)
        guard let number = object["seq"] as? NSNumber, String(cString: number.objCType) != "c",
              number.doubleValue == Double(number.int64Value), number.int64Value > 0 else { return invalid("missing seq") }
        let seq = number.int64Value
        var reply: [String: Any] = ["attempt": attempt, "seq": seq]
        if let ref { reply["ref"] = ref }

        // The teardown is already closing connections: a quit is not
        // admitted any more (nothing decided, nothing kept, no reply), and
        // a cancel gets no answer either (one sent now could not be owed:
        // the exit may overtake it). The sender sees its connection end and
        // learns the outcome from the exit record.
        if sealed { return }

        if type == "quit_cancel" {
            let decision = cancel(attempt: attempt, seq: seq).decision
            reply["type"] = "quit_cancel_result"
            reply["decision"] = decision
            client.send(reply)
            // "accepted": the attempt is being carried out. The sender
            // must get that answer before its connection ends.
            if decision == Decision.accepted.decision { owe(client) }
            return
        }

        guard let instance = object["instance_id"] as? String, !instance.isEmpty else { return invalid("missing instance_id") }
        guard let intent = object["intent"] as? String, intent == "stop" || intent == "handover" else { return invalid("intent must be stop or handover") }
        guard let condition = object["condition"] as? String, condition == "idle" || condition == "confirmed" else {
            return invalid("condition must be idle or confirmed")
        }
        // A hand-over is always "if idle".
        guard intent == "stop" || condition == "idle" else { return invalid("a handover is sent with condition idle") }

        let wasAccepted = accepted
        let decision = quit(Request(attempt: attempt, seq: seq, instanceID: instance, stop: intent == "stop", confirmed: condition == "confirmed"),
                            on: .live(manager))
        reply["type"] = "quit_result"
        reply["decision"] = decision.decision
        reply["reason"] = decision.reason ?? NSNull()
        client.send(reply)
        if !wasAccepted, accepted {
            carryOut(manager: manager) { await client.whenWritten(timeout: Self.socketReplySeconds) }
        } else if decision == .accepted {
            // The kept decision, asked again (its first reply was lost,
            // often on a new connection): this answer is owed like the
            // first, and nothing is carried out twice.
            owe(client)
        }
    }

    /// Row 7 after the decision, owned by the accepted request, in this
    /// order and no other: its reply leaves (`delivery` returns when it is
    /// out, or gave up), then a running task is stopped as `/stop` stops it
    /// (its stop is on record before anything ends), then the graceful
    /// shutdown is asked for. Registered in the step of the decision, so
    /// nothing gets ahead of the reply; a signal meanwhile only joins.
    func carryOut(manager: ConversationManager, delivery: @escaping @MainActor () async -> Void) {
        let token = beginDelivery()
        carrying += 1
        Task { @MainActor in
            await delivery()
            self.endDelivery(token)
            if manager.hostTaskActive, manager.beginSwitchSensitive() {
                await manager.stopActiveExecution(notify: ConversationManager.appChannelAddress)
                manager.endSwitchSensitive()
            }
            self.carrying -= 1
            if self.carrying == 0 { Self.requestShutdown() }
        }
    }

    /// Arms the one deadline of an accepted quit (installed by the chat or
    /// daemon session; called once, when the first quit is accepted): the
    /// forced end on the main actor at `forceAfterSeconds`, and the hard
    /// stop on a thread of its own at `hardStopSeconds`.
    nonisolated(unsafe) static var deadlineHandler: (@MainActor () -> Void)?

    /// The session's deadline handler: both, counted from the acceptance.
    static func armDeadlines(forcedEnd: (UInt64) -> Void) {
        forcedEnd(UInt64(forceAfterSeconds * 1_000_000_000))
        if let at = shared.acceptedAt {
            HostExitPlan.armHardStop(at: at + hardStopSeconds, recordSeconds: hardStopRecordSeconds)
        }
    }

    /// The process's graceful shutdown (the one a SIGTERM takes), installed
    /// by the chat or daemon session.
    nonisolated(unsafe) static var shutdownHandler: (@MainActor () -> Void)?

    static func requestShutdown() {
        if let handler = shutdownHandler { handler(); return }
        FileHandle.standardError.write(Data("[HostQuit] no shutdown path is installed; the accepted quit cannot end this process\n".utf8))
    }

    /// Selftests only: counts the restarts that gave way.
    nonisolated(unsafe) static var parkedForTesting = 0

    /// The last suspension before an in-place restart's exec (every exec
    /// path awaits it on the line before the exec). After an accepted quit
    /// the restart only gives way: it never reaches its exec, and it starts
    /// nothing. The shutdown belongs to the accepted request, which first
    /// gets its reply out and lets a settings save finish.
    static func parkIfClosing() async {
        guard refusesReexec else { return }
        parkedForTesting += 1
        FileHandle.standardError.write(Data("[HostQuit] a quit was accepted: the restart gives way and does not replace this process\n".utf8))
        while true { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }
}

extension HostQuit.Surface {
    @MainActor
    static func live(_ manager: ConversationManager) -> HostQuit.Surface {
        HostQuit.Surface(
            instanceID: HostContext.instanceID,
            hosted: HostContext.isHosted,
            taskActive: { manager.hostTaskActive },
            restartBlocker: { manager.hostRestartBlocker() },
            closeAdmission: {
                manager.pauseAdmission()
                manager.archiveExitPending = true
                manager.phoneExitPending = true
            },
            writeStopIntent: { HostIntent.writeStop(requestID: $0) })
    }
}

extension ConversationManager {
    /// A task is in progress, as `/restart`'s first guard sees it. The same
    /// reading answers `host_status` and decides a stop "if idle".
    var hostTaskActive: Bool { activeRunId != nil || activeProcessingTask != nil }

    /// Why `/restart` would be refused now, or nil: the guards of the
    /// `/restart` command, in its order, read without doing anything.
    func hostRestartBlocker() -> String? {
        if admissionPaused { return "update" }
        if isRestoringMind { return "memory" }
        if hostTaskActive { return "task" }
        if runMode == .starting { return "starting" }
        if stalledConfirmUpdateId != nil { return "storage" }
        if maintenanceActivities.contains(where: { $0.kind == .summarizingHistory }) || archiveRecoveryTask != nil { return "archiving" }
        if backgroundPruneEngaged, backgroundPruneBlocksExit { return "prune" }
        return nil
    }
}

/// What the exit record of this process's controlled end will say. Set when
/// a quit is accepted; a shutdown without one is a signal's. Thread-safe:
/// the shutdown paths read it from wherever they run.
enum HostExitPlan {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var plan: (reason: HostExitRecord.Reason, requestID: String, intentCounter: Int?)?
    /// By when the cleanup of the child processes is over after an accepted
    /// quit (system uptime): set once, with the first acceptance.
    nonisolated(unsafe) private static var exitDeadline: Double?
    nonisolated(unsafe) private static var hardStopArmed = false
    /// The final record: 0 not begun, 1 being written, 2 done.
    private static let recordState = NSCondition()
    nonisolated(unsafe) private static var recordProgress = 0
    /// Selftests (in this process): what the hard stop does instead of
    /// ending the process.
    nonisolated(unsafe) static var hardStopForTesting: (() -> Void)?

    static func setDeadline(_ uptime: Double) {
        lock.lock(); defer { lock.unlock() }
        if exitDeadline == nil { exitDeadline = uptime }
    }

    static var deadline: Double? { lock.lock(); defer { lock.unlock() }; return exitDeadline }

    /// What the cleanup of child processes may take. Without an accepted
    /// quit: `ordinary`, as ever. After one: no more than what is left of
    /// its bound, so the exit itself stays inside it (no new wait starts
    /// when the settling is over).
    static func cleanupBudget(ordinary: Double) -> Double {
        guard let deadline else { return ordinary }
        return min(ordinary, max(0, deadline - ProcessInfo.processInfo.systemUptime))
    }

    static func set(reason: HostExitRecord.Reason, requestID: String, intentCounter: Int?) {
        lock.lock(); defer { lock.unlock() }
        plan = (reason, requestID, intentCounter)
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        plan = nil
        exitDeadline = nil
        hardStopArmed = false
        recordState.lock(); recordProgress = 0; recordState.unlock()
    }

    /// The last resort of an accepted quit's one bound, armed once: at
    /// `uptime` a thread of its own (the main actor may be held by a long
    /// synchronous step of the cleanup) gives the final record
    /// `recordSeconds` on another thread, then ends the process with
    /// exit 0, whatever is still running. The ordinary paths have ended it
    /// before; this one does not wait for anything that may not return.
    static func armHardStop(at uptime: Double, recordSeconds: Double) {
        lock.lock()
        guard !hardStopArmed else { lock.unlock(); return }
        hardStopArmed = true
        lock.unlock()
        Thread.detachNewThread {
            while true {
                let left = uptime - ProcessInfo.processInfo.systemUptime
                if left <= 0 { break }
                usleep(useconds_t(min(left, 0.05) * 1_000_000))
            }
            finishFinalRecord(within: recordSeconds, note: "[HostQuit] the accepted quit's bound is reached: this process ends now\n")
            if let stand = hardStopForTesting { stand(); return }
            _exit(0)
        }
    }

    /// Waits at most `seconds` for the final record: the one being written,
    /// or one this call starts on a thread of its own.
    private static func finishFinalRecord(within seconds: Double, note: String) {
        recordState.lock()
        let begun = recordProgress != 0
        recordState.unlock()
        if !begun {
            Thread.detachNewThread {
                FileHandle.standardError.write(Data(note.utf8))
                writeFinalRecord()
            }
        }
        let until = Date(timeIntervalSinceNow: seconds)
        recordState.lock()
        while recordProgress != 2, recordState.wait(until: until) {}
        recordState.unlock()
    }

    /// A quit was accepted: this process is closing.
    static var closing: Bool { lock.lock(); defer { lock.unlock() }; return plan != nil }

    /// The last act of a controlled shutdown, before `exit`: the accepted
    /// quit's record, or `signal`. Never touches the intent.
    /// Once per process: a second call (the hard stop's, or another path's)
    /// returns at once.
    static func writeFinalRecord() {
        recordState.lock()
        guard recordProgress == 0 else { recordState.unlock(); return }
        recordProgress = 1
        recordState.unlock()
        defer {
            recordState.lock(); recordProgress = 2; recordState.broadcast(); recordState.unlock()
        }
        lock.lock()
        let current = plan
        lock.unlock()
        if let current {
            // A stop ends what a restart on its way had announced: the next
            // start is not that restart completing.
            if current.reason == .stop { UpgradeService.clearRestartMarker() }
            HostExitRecord.write(current.reason, requestID: current.requestID, intentCounter: current.intentCounter)
        } else {
            HostExitRecord.write(.signal)
        }
    }
}
