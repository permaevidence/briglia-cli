import BrigliaLink
import Foundation

// Stage S7, correction round 3 (Codex round 2: R3 and R4).
//
// `manager-batch` (new group): the phone messages a turn answers when it
// starts from a batch (R3: the follow-up of a finished turn, in-process
// and at startup), when it is resumed after the process was lost (R4),
// when a startup turn takes over an interrupted one, when two phone
// messages joined it, when the active-turn marker could not be written or
// read; and the controls.
//
// A "kill" here is the data root's files copied at the kill point and put
// back, after the old manager is torn down, before a new manager starts
// over them: what survives a kill is the files (the preferences and the
// phone key were written before the copy and are not touched).

/// The trigger of the turn the startup passes started (which path took
/// the interrupted work over).
@MainActor var startedAtStartup: Message?
/// (S7 correction round 4, Codex note.) Files the kill copy or its restore
/// could not copy, list or remove: a kill check with any is failed, by name.
@MainActor var killCopyFailures: [String] = []

extension PhoneManagerLab {
    func s7Batch() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer {
            ConversationManager.beforeFinalDeliveryForTesting = nil
            ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
            h.server.requestObserver = nil
        }
        await batchInProcess("RQ9", error: false)
        await batchInProcess("RQ10", error: true)
        await batchControl()
        await batchAtStartup()
        await resumeAfterKill("RQ12", path: .resume)
        await resumeAfterKill("RQ13", path: .queue)
        await resumeAfterKill("RQ21", path: .wake)
        await resumeControl()
        await twoJoined()
        await markerWriteFault()
        await markerUnreadable()
        await staleMarkerFirePath()
        await unknownAcrossKill()
    }

    // MARK: the kill

    /// Every regular file and folder of the data root, copied (sockets and
    /// other special files are left out: a new process makes its own).
    func copyTree(_ from: URL, to: URL) {
        let fm = FileManager.default
        do { try fm.createDirectory(at: to, withIntermediateDirectories: true) } catch { killCopyFailures.append("mkdir \(to.lastPathComponent): \(error)") }
        let names: [String]
        do { names = try fm.contentsOfDirectory(atPath: from.path) } catch { killCopyFailures.append("list \(from.lastPathComponent): \(error)"); return }
        for name in names {
            let source = from.appendingPathComponent(name)
            let target = to.appendingPathComponent(name)
            var info = stat()
            guard lstat(source.path, &info) == 0 else {
                // (Gone meanwhile is not part of the kill point; any other
                // error is a failure of the copy. Round 5, Codex note.)
                if errno != ENOENT { killCopyFailures.append("lstat \(name): errno \(errno)") }
                continue
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: copyTree(source, to: target)
            case S_IFREG:
                do { try fm.copyItem(at: source, to: target) } catch { killCopyFailures.append("copy \(name): \(error)") }
            default: continue
            }
        }
    }

    func killPointCopy() -> URL {
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let copy = scratch.appendingPathComponent("briglia-killpoint-\(UUID().uuidString)")
        copyTree(StoragePaths.dataRoot, to: copy)
        return copy
    }

    /// The data root as it was at the kill point: what the old manager
    /// wrote after it is gone again.
    func restoreKillPoint(_ copy: URL) {
        let fm = FileManager.default
        let root = StoragePaths.dataRoot
        let names: [String]
        do { names = try fm.contentsOfDirectory(atPath: root.path) } catch {
            killCopyFailures.append("list the data root: \(error)")
            names = []
        }
        for name in names {
            let item = root.appendingPathComponent(name)
            var info = stat()
            guard lstat(item.path, &info) == 0 else {
                if errno != ENOENT { killCopyFailures.append("lstat \(name) in the data root: errno \(errno)") }
                continue
            }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR || kind == S_IFREG || kind == S_IFLNK {
                do { try fm.removeItem(at: item) } catch { killCopyFailures.append("remove \(name): \(error)") }
            }
        }
        copyTree(copy, to: root)
        try? fm.removeItem(at: copy)
    }

    /// The old manager is torn down without letting it act again: its phone
    /// link is stopped first (nothing more reaches a phone through it), its
    /// turn is cancelled, a held model request is let go.
    func tearDown(_ old: ConversationManager, _ hold: RequestHold?) async {
        await old.stopPhoneLink()
        old.activeProcessingTask?.cancel()
        hold?.open()
        ConversationManager.beforeFinalDeliveryForTesting = nil
        _ = await old._testAwaitIdle(timeout: 20)
        h.server.requestObserver = nil
    }

    /// A new process over the files at the kill point; its startup passes
    /// (queue recovery, the wake, the resume) run as `startPolling` runs
    /// them.
    func restartAtKillPoint(_ copy: URL, script: [String], statuses: [Int] = []) async -> ConversationManager {
        restoreKillPoint(copy)
        if !killCopyFailures.isEmpty {
            log.check("the kill copy and its restore are complete", false, killCopyFailures.joined(separator: "; "))
            killCopyFailures = []
        }
        let next = await h.restart()
        manager = next
        h.server.script(script, statuses: statuses)
        next._testStartupPasses()
        startedAtStartup = next.activeTurnTriggerMessage
        return next
    }

    func reminder(_ text: String) -> Message {
        Message(role: .user, content: text, kind: .reminderFired)
    }

    // MARK: R3 in-process

    /// A turn of the terminal is generating its final text (held there).
    /// Phone A's question queues behind it; the phone link is reset, phone
    /// B paired, B's question queues too. The turn ends: the follow-up
    /// batch [A, B] starts a turn with B as its trigger.
    private func batchInProcess(_ tag: String, error: Bool) async {
        guard let (manager, first, _) = await pairedWithHistory(tag) else { return }
        manager._testSetPolling(true)
        defer { manager._testSetPolling(false) }
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        h.server.script([MidturnHarness.chatText("\(tag) the terminal's answer")])
        manager._testStartTurn(for: terminal("\(tag) typed in the terminal"))
        let held = await transportEventually(20) { gate.hasEntered }
        let askedA = "\(tag) asked on the first phone while the final text was written"
        _ = try? await first.simulator.say(askedA)
        let queuedA = await transportEventually(10) { manager.pendingMidTurnMessages.contains { $0.content == askedA } }
        _ = await transportEventually(10) { manager.phoneLink?.isQuietForReplacement ?? true }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { gate.release(); log.check("\(tag) a second phone paired", false); return }
        let askedB = "\(tag) asked on the new phone"
        _ = try? await second.simulator.say(askedB)
        let queuedB = await transportEventually(10) { manager.pendingMidTurnMessages.contains { $0.content == askedB } }
        let notSent = manager.phoneRepliesNotSent
        let shownBefore = second.reports.shown.count
        if error {
            h.server.script(["{\"error\":{\"message\":\"\(tag) refused by the model\"}}"], statuses: [400])
        } else {
            h.server.script([
                MidturnHarness.chatTools([(id: "\(tag.lowercased())m", name: "mid_turn_message_user", args: ["text": "\(tag) the answer in the middle"])]),
                MidturnHarness.chatText("\(tag) the batch's final answer"),
            ])
        }
        gate.release()
        ConversationManager.beforeFinalDeliveryForTesting = nil
        _ = await manager._testAwaitIdle(timeout: 90)
        _ = await manager._testAwaitIdle(timeout: 90)
        await transportPause(1.0)
        let bodies = h.server.completeRequests.map { String(decoding: $0.body, as: UTF8.self) }
        let batch = bodies.contains { $0.contains(askedA) && $0.contains(askedB) }
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        let expected = error ? 1 : 2
        let what = error ? "the error reply" : "the mid-turn answer and the final reply"
        log.check("\(tag) a follow-up batch [the first phone's question of before the reset, the new phone's question] starts a turn whose trigger is the new phone's question (Codex R3): \(what) of that turn stay(s) in history and are not sent to the phone paired now, because the batch's earlier phone question was released",
                  held && queuedA && queuedB && reset.ok && batch && newOnB.isEmpty && manager.phoneRepliesNotSent - notSent == expected,
                  "held \(held) queuedA \(queuedA) queuedB \(queuedB) reset \(reset.code) batch seen by the model \(batch) shown on the new phone \(newOnB) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    /// The control: a follow-up batch of messages stored after the reset
    /// only is answered to the new phone.
    private func batchControl() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ17") else { return }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { log.check("RQ17 a second phone paired", false); return }
        manager._testSetPolling(true)
        defer { manager._testSetPolling(false) }
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        h.server.script([MidturnHarness.chatText("RQ17 the terminal's answer")])
        manager._testStartTurn(for: terminal("RQ17 typed in the terminal"))
        _ = await transportEventually(20) { gate.hasEntered }
        _ = try? await second.simulator.say("RQ17 first question of the new phone")
        _ = try? await second.simulator.say("RQ17 second question of the new phone")
        let queued = await transportEventually(10) { manager.pendingMidTurnMessages.filter { $0.content.hasPrefix("RQ17 ") }.count == 2 }
        let notSent = manager.phoneRepliesNotSent
        let shownBefore = second.reports.shown.count
        h.server.script([
            MidturnHarness.chatTools([(id: "rq17m", name: "mid_turn_message_user", args: ["text": "RQ17 the answer in the middle"])]),
            MidturnHarness.chatText("RQ17 the batch's final answer"),
        ])
        gate.release()
        ConversationManager.beforeFinalDeliveryForTesting = nil
        _ = await manager._testAwaitIdle(timeout: 90)
        _ = await manager._testAwaitIdle(timeout: 90)
        let answered = await transportEventually(8) { Array(second.reports.shown.dropFirst(shownBefore).map(\.text)) == ["RQ17 the answer in the middle", "RQ17 the batch's final answer"] }
        log.check("RQ17 the control: a follow-up batch of two questions of the new phone (both stored after the reset) is answered to it, in the middle and at the end",
                  reset.ok && queued && answered && manager.phoneRepliesNotSent == notSent,
                  "reset \(reset.code) queued \(queued) shown \(second.reports.shown.dropFirst(shownBefore).map(\.text)) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    // MARK: R3 at startup

    /// The same batch, and the process is lost before the terminal's turn
    /// ends: the new process recovers the queue and starts the batch's
    /// turn at startup.
    private func batchAtStartup() async {
        guard let (old, first, _) = await pairedWithHistory("RQ11") else { return }
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        h.server.script([MidturnHarness.chatText("RQ11 the terminal's answer")])
        old._testStartTurn(for: terminal("RQ11 typed in the terminal"))
        let held = await transportEventually(20) { gate.hasEntered }
        let askedA = "RQ11 asked on the first phone before the reset"
        _ = try? await first.simulator.say(askedA)
        let queuedA = await transportEventually(10) { old.pendingMidTurnMessages.contains { $0.content == askedA } }
        _ = await transportEventually(10) { old.phoneLink?.isQuietForReplacement ?? true }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { gate.release(); log.check("RQ11 a second phone paired", false); return }
        let askedB = "RQ11 asked on the new phone"
        _ = try? await second.simulator.say(askedB)
        let queuedB = await transportEventually(10) { old.pendingMidTurnMessages.contains { $0.content == askedB } }
        await transportPause(0.3)
        let copy = killPointCopy()
        gate.release()
        await tearDown(old, nil)
        let shownBefore = second.reports.shown.count
        let next = await restartAtKillPoint(copy, script: [
            MidturnHarness.chatTools([(id: "rq11m", name: "mid_turn_message_user", args: ["text": "RQ11 the answer in the middle"])]),
            MidturnHarness.chatText("RQ11 the recovered batch's final answer"),
        ])
        let started = await transportEventually(10) { next._testMessages.contains { $0.content == askedB } }
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.5)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        let inHistory = next._testMessages.contains { $0.content == "RQ11 the recovered batch's final answer" }
        log.check("RQ11 the same batch recovered at startup (the process was lost while the terminal's turn wrote its final text): the turn the recovery starts, with the new phone's question as its trigger, sends neither its mid-turn answer nor its final reply to the phone paired now (Codex R3, the startup sibling)",
                  held && queuedA && queuedB && reset.ok && started && inHistory && newOnB.isEmpty && next.phoneRepliesNotSent == 2,
                  "held \(held) queuedA \(queuedA) queuedB \(queuedB) reset \(reset.code) started \(started) inHistory \(inHistory) shown on the new phone \(newOnB) not sent \(next.phoneRepliesNotSent)")
    }

    // MARK: R4

    enum TakeOver { case resume, queue, wake }

    /// A reminder's turn; phone A's question joins it; the link is reset
    /// and phone B paired; the process is lost while the model works. At
    /// startup the interrupted work is taken over by one path, asserted by
    /// the trigger of the turn the startup passes start:
    /// `.resume`: the reminder's own turn is resumed (no background job,
    /// nothing queued). `.queue`: B's question waits in the queue at the
    /// kill; the queue recovery's turn takes the work over (the resume then
    /// only clears the old marker). `.wake`: the turn ran a background job;
    /// its record makes the startup wake a turn that takes the work over.
    private func resumeAfterKill(_ tag: String, path: TakeOver) async {
        guard let (old, first, _) = await pairedWithHistory(tag) else { return }
        let askedA = "\(tag) asked on the first phone while the reminder ran"
        let fired = "\(tag) a reminder fired"
        let holdStart = RequestHold(fired)
        let hold = RequestHold(askedA)
        h.server.requestObserver = { holdStart.observe($0); hold.observe($0) }
        let firstTool = path == .wake
            ? MidturnHarness.chatTools([(id: "\(tag.lowercased())a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])])
            : MidturnHarness.chatTools([(id: "\(tag.lowercased())a", name: "mid_turn_message_user", args: ["text": "\(tag) working on the reminder"])])
        h.server.script([firstTool, MidturnHarness.chatText("\(tag) never served: the process is lost first")])
        old._testStartTurn(for: reminder(fired))
        let begun: Bool
        if path == .wake {
            // A's question arrives while the job runs: the turn is woken and
            // the job goes on detached, with a durable record (the record is
            // what makes the next process wake a turn).
            holdStart.open()
            begun = await h.waitForRunningJob() != nil
            _ = try? await first.simulator.say(askedA)
        } else {
            // The first model request is held while A's question arrives: it
            // joins the turn at the next boundary. No background job.
            begun = await transportEventually(30) { holdStart.hasArrived }
            _ = try? await first.simulator.say(askedA)
            _ = await transportEventually(10) { old.pendingMidTurnMessages.contains { $0.content == askedA } }
            holdStart.open()
        }
        let joined = await transportEventually(30) { hold.hasArrived }
        _ = await transportEventually(10) { old.phoneLink?.isQuietForReplacement ?? true }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { hold.open(); h.server.requestObserver = nil; log.check("\(tag) a second phone paired", false); return }
        var queuedB = true
        let askedB = "\(tag) asked on the new phone before the process was lost"
        if path == .queue {
            _ = try? await second.simulator.say(askedB)
            queuedB = await transportEventually(10) { old.pendingMidTurnMessages.contains { $0.content == askedB } }
        }
        await transportPause(0.3)
        let copy = killPointCopy()
        await tearDown(old, hold)
        let shownBefore = second.reports.shown.count
        let next = await restartAtKillPoint(copy, script: [
            MidturnHarness.chatTools([(id: "\(tag.lowercased())m", name: "mid_turn_message_user", args: ["text": "\(tag) the answer in the middle after the restart"])]),
            MidturnHarness.chatText("\(tag) the final answer after the restart"),
        ])
        let took = startedAtStartup
        let rightPath: Bool
        switch path {
        case .resume: rightPath = took?.content == fired
        case .queue: rightPath = took?.content == askedB
        case .wake: rightPath = took?.kind == .bashComplete
        }
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.5)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        let inHistory = next._testMessages.contains { $0.content == "\(tag) the final answer after the restart" }
        let how: String
        switch path {
        case .resume: how = "at startup the interrupted reminder's own turn is resumed"
        case .queue: how = "the new phone's question was waiting in the queue at the kill, so at startup the queue recovery's turn takes the interrupted work over (the resume only clears the old marker)"
        case .wake: how = "the turn had run a background job, so at startup the recovered job's wake starts a turn that takes the interrupted work over"
        }
        log.check("\(tag) a reminder's turn that the first phone's question joined; the phone link is reset and a new phone paired; the process is lost before the turn ends; \(how) (asserted by the trigger of the turn the startup starts): the mid-turn answer and the final reply of the turn after the restart stay in history and are not sent to the phone paired now (Codex R4: the phone questions of an unfinished turn survive the process)",
                  begun && joined && reset.ok && queuedB && rightPath && inHistory && newOnB.isEmpty && next.phoneRepliesNotSent == 2,
                  "begun \(begun) joined \(joined) reset \(reset.code) queuedB \(queuedB) path \(rightPath) (trigger \(took?.content.prefix(60) ?? "none")) inHistory \(inHistory) shown on the new phone \(newOnB) not sent \(next.phoneRepliesNotSent)")
    }

    /// The control: a reminder's turn that no phone question joined, lost
    /// after a reset and a new pairing, is resumed and its texts reach the
    /// new phone.
    private func resumeControl() async {
        guard let (old, first, _) = await pairedWithHistory("RQ18") else { return }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { log.check("RQ18 a second phone paired", false); return }
        let hold = RequestHold("RQ18 a reminder fired")
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([MidturnHarness.chatText("RQ18 never served: the process is lost first")])
        old._testStartTurn(for: reminder("RQ18 a reminder fired"))
        let asked = await transportEventually(30) { hold.hasArrived }
        let copy = killPointCopy()
        await tearDown(old, hold)
        let shownBefore = second.reports.shown.count
        let next = await restartAtKillPoint(copy, script: [
            MidturnHarness.chatTools([(id: "rq18m", name: "mid_turn_message_user", args: ["text": "RQ18 the reminder's progress after the restart"])]),
            MidturnHarness.chatText("RQ18 the reminder's answer after the restart"),
        ])
        let resumedRQ18 = startedAtStartup?.content == "RQ18 a reminder fired"
        _ = await next._testAwaitIdle(timeout: 90)
        let answered = await transportEventually(10) { Array(second.reports.shown.dropFirst(shownBefore).map(\.text)).suffix(2) == ["RQ18 the reminder's progress after the restart", "RQ18 the reminder's answer after the restart"] }
        log.check("RQ18 the control: a reminder's turn that no phone question joined, lost after a reset and a new pairing and resumed at startup, sends its mid-turn text and its reply to the phone paired now",
                  reset.ok && asked && resumedRQ18 && answered && next.phoneRepliesNotSent == 0,
                  "reset \(reset.code) asked \(asked) shown \(second.reports.shown.dropFirst(shownBefore).map(\.text)) not sent \(next.phoneRepliesNotSent)")
    }

    // MARK: two joined questions (Codex's coverage note)

    /// A reminder's turn: phone A's question joins it; reset; phone B paired;
    /// B's question joins it later. The trigger is not a phone's, the latest
    /// joined question is not released, the earlier one is.
    private func twoJoined() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ14") else { return }
        let askedA = "RQ14 asked on the first phone while the reminder ran"
        let askedB = "RQ14 asked on the new phone while the reminder ran"
        let holdA = RequestHold(askedA)
        let holdB = RequestHold(askedB)
        h.server.requestObserver = { holdA.observe($0); holdB.observe($0) }
        h.server.script([
            MidturnHarness.chatTools([(id: "rq14a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatTools([(id: "rq14b", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatTools([(id: "rq14m", name: "mid_turn_message_user", args: ["text": "RQ14 the answer in the middle"])]),
            MidturnHarness.chatText("RQ14 the reminder's final answer"),
        ])
        manager._testStartTurn(for: reminder("RQ14 a reminder fired"))
        guard await h.waitForRunningJob() != nil else { holdA.open(); holdB.open(); log.check("RQ14 the job started", false); return }
        _ = try? await first.simulator.say(askedA)
        let joinedA = await transportEventually(30) { holdA.hasArrived }
        _ = await transportEventually(10) { manager.phoneLink?.isQuietForReplacement ?? true }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { holdA.open(); holdB.open(); log.check("RQ14 a second phone paired", false); return }
        let shownBefore = second.reports.shown.count
        let notSent = manager.phoneRepliesNotSent
        holdA.open()
        _ = await h.waitForRunningJob()
        _ = try? await second.simulator.say(askedB)
        let joinedB = await transportEventually(30) { holdB.hasArrived }
        holdB.open()
        _ = await manager._testAwaitIdle(timeout: 90)
        h.server.requestObserver = nil
        await transportPause(1.0)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        log.check("RQ14 a reminder's turn that two phone questions joined, the first phone's (released by a reset) and then the new phone's (not released), the trigger not a phone's: the mid-turn answer and the final reply are not sent to the phone paired now. Every joined question is read, not only the trigger and the latest (Codex's coverage note on N48)",
                  joinedA && reset.ok && joinedB && newOnB.isEmpty && manager.phoneRepliesNotSent - notSent == 2,
                  "joinedA \(joinedA) reset \(reset.code) joinedB \(joinedB) shown on the new phone \(newOnB) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    // MARK: the marker cannot be written / read

    /// A phone question that joins a turn while the active-turn marker
    /// cannot be written is not delivered at that boundary (the record a
    /// resume reads would not name it); it is delivered at a later one,
    /// when the marker names it.
    private func markerWriteFault() async {
        guard let (manager, phone, _) = await pairedWithHistory("RQ15") else { return }
        let asked = "RQ15 asked on the phone while the marker could not be written"
        h.server.script([
            MidturnHarness.chatTools([(id: "rq15a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatTools([(id: "rq15b", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatText("RQ15 the reminder's final answer"),
        ])
        final class Count { var faults = 0 }
        let count = Count()
        let before = h.server.completeRequests.count
        manager._testStartTurn(for: reminder("RQ15 a reminder fired"))
        guard await h.waitForRunningJob() != nil else { log.check("RQ15 the job started", false); return }
        // From now on the marker cannot be written, once (the first write
        // that names a phone question).
        ConversationManager.activeTurnMarkerWriteFaultForTesting = {
            guard count.faults == 0 else { return false }
            count.faults += 1
            return true
        }
        // (Round 4, Codex note: at the request that first carries the
        // question, held there, the marker on disk names it.)
        let hold = RequestHold(asked)
        h.server.requestObserver = { hold.observe($0) }
        _ = try? await phone.simulator.say(asked)
        let carried = await transportEventually(60) { hold.hasArrived }
        let askedId = manager._testMessages.first { $0.content == asked }?.id.uuidString
        let named = askedId.map { markerQuestionIds(manager).contains($0) } ?? false
        hold.open()
        h.server.requestObserver = nil
        _ = await manager._testAwaitIdle(timeout: 90)
        ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
        let bodies = h.server.completeRequests.dropFirst(before).map { String(decoding: $0.body, as: UTF8.self) }
        let firstWith = bodies.firstIndex { $0.contains(asked) }
        // Request 1 starts the turn; request 2 follows the first job (the
        // boundary where the marker could not be written); request 3
        // follows the second job.
        log.check("RQ15 a phone question that joins a turn at a boundary where the active-turn marker cannot be written is not delivered there (a resume after a kill would not know it); it is delivered at the next boundary, where the marker names it (read from disk while that request is held)",
                  count.faults == 1 && bodies.count >= 3 && firstWith == 2 && carried && named,
                  "faults \(count.faults) requests \(bodies.count) first request with the question \(firstWith as Any) held \(carried) marker names it \(named)")
    }

    /// An active-turn marker that cannot be read when a turn starts: what
    /// the interrupted turn was answering is not known. After a reset its
    /// replies for the app chat are held back.
    private func markerUnreadable() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ16") else { return }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { log.check("RQ16 a second phone paired", false); return }
        try? Data("{\"not\":\"a marker".utf8).write(to: manager._testActiveTurnMarkerURL)
        let shownBefore = second.reports.shown.count
        let notSent = manager.phoneRepliesNotSent
        h.server.script([
            MidturnHarness.chatTools([(id: "rq16m", name: "mid_turn_message_user", args: ["text": "RQ16 the answer in the middle"])]),
            MidturnHarness.chatText("RQ16 the reminder's final answer"),
        ])
        manager._testStartTurn(for: reminder("RQ16 a reminder fired"))
        _ = await manager._testAwaitIdle(timeout: 90)
        await transportPause(1.0)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        log.check("RQ16 after a reset, a turn that starts while the active-turn marker on disk cannot be read (what an interrupted turn was answering is not known, and this turn's context holds it): its mid-turn answer and final reply are not sent to the phone paired now",
                  reset.ok && newOnB.isEmpty && manager.phoneRepliesNotSent - notSent == 2,
                  "reset \(reset.code) shown on the new phone \(newOnB) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    /// A marker of another turn is still on disk (one whose work was never
    /// finished) and records a phone question of before the reset. A turn
    /// starts the way a reminder's fire starts one: its marker is written
    /// first, then the turn starts. The marker write keeps what the old
    /// marker recorded, and the turn answers with it in its context.
    private func staleMarkerFirePath() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ19") else { return }
        guard let old = manager._testMessages.first(where: { $0.content == "RQ19 typed on the phone" }) else { log.check("RQ19 the carrier", false); return }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { log.check("RQ19 a second phone paired", false); return }
        let unfinished = Message(role: .user, content: "RQ19 a turn whose work was never finished")
        let marker = ConversationManager.ActiveTurnMarker(
            triggerMessageId: unfinished.id, startedAt: Date(),
            phoneQuestions: [ConversationManager.PhoneQuestionRef(id: old.id, sentAt: old.timestamp)])
        try? JSONEncoder().encode(marker).write(to: manager._testActiveTurnMarkerURL)
        let shownBefore = second.reports.shown.count
        let notSent = manager.phoneRepliesNotSent
        h.server.script([
            MidturnHarness.chatTools([(id: "rq19m", name: "mid_turn_message_user", args: ["text": "RQ19 the answer in the middle"])]),
            MidturnHarness.chatText("RQ19 the reminder's final answer"),
        ])
        let fire = reminder("RQ19 a reminder fired")
        manager._testWriteActiveTurnMarker(for: fire)
        let kept = (try? JSONDecoder().decode(ConversationManager.ActiveTurnMarker.self, from: Data(contentsOf: manager._testActiveTurnMarkerURL)))?
            .phoneQuestions?.contains { $0.id == old.id } == true
        manager._testStartTurn(for: fire)
        _ = await manager._testAwaitIdle(timeout: 90)
        await transportPause(1.0)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        log.check("RQ19 a marker of an unfinished turn on disk records a phone question of before the reset; a reminder's fire writes its own marker and then starts its turn (the fire's order): the new marker keeps the recorded question, and the turn's mid-turn answer and final reply are not sent to the phone paired now",
                  reset.ok && kept && newOnB.isEmpty && manager.phoneRepliesNotSent - notSent == 2,
                  "reset \(reset.code) kept \(kept) shown on the new phone \(newOnB) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    /// RQ16's turn (it started over a marker that could not be read) is
    /// lost before it ends; the resumed turn knows as little.
    private func unknownAcrossKill() async {
        guard let (old, first, _) = await pairedWithHistory("RQ20") else { return }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { log.check("RQ20 a second phone paired", false); return }
        try? Data("{\"not\":\"a marker".utf8).write(to: old._testActiveTurnMarkerURL)
        let hold = RequestHold("RQ20 a reminder fired")
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([MidturnHarness.chatText("RQ20 never served: the process is lost first")])
        old._testStartTurn(for: reminder("RQ20 a reminder fired"))
        let asked = await transportEventually(30) { hold.hasArrived }
        let copy = killPointCopy()
        await tearDown(old, hold)
        let shownBefore = second.reports.shown.count
        let next = await restartAtKillPoint(copy, script: [
            MidturnHarness.chatTools([(id: "rq20m", name: "mid_turn_message_user", args: ["text": "RQ20 the answer in the middle after the restart"])]),
            MidturnHarness.chatText("RQ20 the final answer after the restart"),
        ])
        let resumedRQ20 = startedAtStartup?.content == "RQ20 a reminder fired"
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.5)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        let resumed = resumedRQ20 && next._testMessages.contains { $0.content == "RQ20 the final answer after the restart" }
        log.check("RQ20 after a reset, a reminder's turn that started over an active-turn marker that could not be read is lost before it ends and resumed at startup: what it answers is still not known, and the resumed turn's mid-turn answer and final reply are not sent to the phone paired now",
                  reset.ok && asked && resumed && newOnB.isEmpty && next.phoneRepliesNotSent == 2,
                  "reset \(reset.code) asked \(asked) resumed \(resumed) shown on the new phone \(newOnB) not sent \(next.phoneRepliesNotSent)")
    }
}
