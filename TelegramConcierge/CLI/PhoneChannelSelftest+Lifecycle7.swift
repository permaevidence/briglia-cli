import BrigliaLink
import Foundation

// Stage S7, correction round 4 (Codex round 3: R5, R6, R7).
//
// `manager-record` (new group): the durable record of the phone questions
// a turn answers, trigger included, across every way a turn starts or takes
// over interrupted work and every failure point (the enumeration in the
// write-up, §15). Each check starts from a turn a phone's message started
// or from a reminder's turn (R5 escaped because only the reminder start was
// tested). "Kill" is as in `manager-batch`: the data root's files at the
// kill point, put back under a new manager.

extension PhoneManagerLab {
    func s7Record() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer {
            ConversationManager.beforeFinalDeliveryForTesting = nil
            ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
            h.server.requestObserver = nil
            lifeSwitch(true)
        }
        await phoneTriggerTakenOver("RQ22", path: .queue)
        await phoneTriggerTakenOver("RQ32", path: .resume)
        await phoneTriggerWakeTwice()
        await oldMarkerFireTakeover()
        await followUpMarkerFault()
        await startupQueueMarkerFault()
        await completionTurnJoined()
        await takeoverWriteFails()
        await unreadableThroughStartup()
        await unreadableSwitchOff()
        await phoneIdleMarkerFault()
        await neverPhoneControl()
    }

    // MARK: helpers

    /// The active-turn marker on disk as JSON (nil: absent or not JSON).
    func markerJSON(_ manager: ConversationManager) -> [String: Any]? {
        guard let data = try? Data(contentsOf: manager._testActiveTurnMarkerURL) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The ids the marker on disk records as phone questions.
    func markerQuestionIds(_ manager: ConversationManager) -> Set<String> {
        let list = markerJSON(manager)?["phoneQuestions"] as? [[String: Any]] ?? []
        return Set(list.compactMap { $0["id"] as? String })
    }

    /// A new manager over the files as they are now (no kill copy): its
    /// startup passes run as `startPolling` runs them.
    func restartOverCurrentFiles(script: [String]) async -> ConversationManager {
        let next = await h.restart()
        manager = next
        h.server.script(script)
        next._testStartupPasses()
        startedAtStartup = next.activeTurnTriggerMessage
        return next
    }

    /// B asks after a restart, with nothing running: its turn answers in the
    /// middle and at the end. Returns what B was shown and how many replies
    /// were not sent.
    func newPhoneAsksAfterRestart(_ next: ConversationManager, _ second: TransportPhone, _ tag: String) async -> (shown: [String], notSent: Int, answered: Bool) {
        let shownBefore = second.reports.shown.count
        let notSent = next.phoneRepliesNotSent
        h.server.script([
            MidturnHarness.chatTools([(id: "\(tag.lowercased())n", name: "mid_turn_message_user", args: ["text": "\(tag) the answer in the middle to the new phone"])]),
            MidturnHarness.chatText("\(tag) the final answer to the new phone"),
        ])
        let asked = "\(tag) asked on the new phone after the restart"
        _ = try? await second.simulator.say(asked)
        _ = await transportEventually(15) { next._testMessages.contains { $0.content == "\(tag) the final answer to the new phone" } }
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.5)
        let answered = next._testMessages.contains { $0.content == "\(tag) the final answer to the new phone" }
        return (Array(second.reports.shown.dropFirst(shownBefore).map(\.text)), next.phoneRepliesNotSent - notSent, answered)
    }

    // MARK: R5: the phone question that started the interrupted turn

    /// Phone A's question starts a turn (no other phone question joins it);
    /// the link is reset and phone B paired; the process is lost while the
    /// model works. `.queue`: B's question waits in the queue at the kill,
    /// and at startup the queue recovery's turn takes the work over.
    /// `.resume`: nothing waits, and the turn A started is resumed.
    private func phoneTriggerTakenOver(_ tag: String, path: TakeOver) async {
        guard let (old, first, _) = await pairedWithHistory(tag) else { return }
        let askedA = "\(tag) asked on the first phone (it starts the turn)"
        let hold = RequestHold(askedA)
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([MidturnHarness.chatText("\(tag) never served: the process is lost first")])
        _ = try? await first.simulator.say(askedA)
        let begun = await transportEventually(30) { hold.hasArrived }
        _ = await transportEventually(10) { old.phoneLink?.isQuietForReplacement ?? true }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { hold.open(); h.server.requestObserver = nil; log.check("\(tag) a second phone paired", false); return }
        let askedB = "\(tag) asked on the new phone before the process was lost"
        var queuedB = true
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
        let rightPath = path == .queue ? took?.content == askedB : took?.content == askedA
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.5)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        let inHistory = next._testMessages.contains { $0.content == "\(tag) the final answer after the restart" }
        let how = path == .queue
            ? "the new phone's question waits in the queue at the kill, so at startup the queue recovery's turn takes the interrupted work over (Codex R5)"
            : "at startup the turn the first phone's question started is resumed"
        log.check("\(tag) a turn that the first phone's question started (no other phone question joined it); the phone link is reset and a new phone paired; the process is lost before the turn ends; \(how) (asserted by the trigger of the turn the startup starts): its mid-turn answer and final reply stay in history and are not sent to the phone paired now",
                  begun && reset.ok && queuedB && rightPath && inHistory && newOnB.isEmpty && next.phoneRepliesNotSent == 2,
                  "begun \(begun) reset \(reset.code) queuedB \(queuedB) path \(rightPath) (trigger \(took?.content.prefix(60) ?? "none")) inHistory \(inHistory) shown on the new phone \(newOnB) not sent \(next.phoneRepliesNotSent)")
    }

    /// Phone A's question starts a turn that runs a background job; the link
    /// is reset and phone B paired; B's question joins the turn while the
    /// job runs; the process is lost. RQ23: at startup the recovered job's
    /// wake takes the work over (Codex R5, the wake). RQ28: that wake turn
    /// is lost too before it ends (a second loss), nothing takes over at the
    /// next startup, and B's next question starts a turn whose replies still
    /// are not sent to B (Codex R6, the repeated takeover).
    private func phoneTriggerWakeTwice() async {
        guard let (old, first, _) = await pairedWithHistory("RQ23") else { return }
        let askedA = "RQ23 asked on the first phone (it starts the turn)"
        let askedB = "RQ23 asked on the new phone while the job ran"
        let hold = RequestHold(askedB)
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([
            MidturnHarness.chatTools([(id: "rq23a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatText("RQ23 never served: the process is lost first"),
        ])
        _ = try? await first.simulator.say(askedA)
        let begun = await h.waitForRunningJob() != nil
        _ = await transportEventually(10) { old.phoneLink?.isQuietForReplacement ?? true }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { hold.open(); h.server.requestObserver = nil; log.check("RQ23 a second phone paired", false); return }
        _ = try? await second.simulator.say(askedB)
        let joined = await transportEventually(30) { hold.hasArrived }
        await transportPause(0.3)
        let copy = killPointCopy()
        await tearDown(old, hold)
        let shownBefore = second.reports.shown.count
        let holdWake = RequestHold("RQ23")
        h.server.requestObserver = { holdWake.observe($0) }
        let next = await restartAtKillPoint(copy, script: [MidturnHarness.chatText("RQ23 never served: the wake turn is lost too")])
        let wake = startedAtStartup?.kind == .bashComplete
        let wakeAsked = await transportEventually(30) { holdWake.hasArrived }
        let recordAfterWake = markerQuestionIds(next)
        // RQ23's own claim: the wake turn's durable record names A (the
        // question that started the interrupted turn) and B.
        let ids = [askedA, askedB].compactMap { q in next._testMessages.first { $0.content == q }?.id.uuidString }
        let names = ids.count == 2 && ids.allSatisfy { recordAfterWake.contains($0) }
        let copy2 = killPointCopy()
        await tearDown(next, holdWake)
        let third = await restartAtKillPoint(copy2, script: [])
        let nothingTook = startedAtStartup == nil
        let markerKept = markerJSON(third) != nil
        let asked = await newPhoneAsksAfterRestart(third, second, "RQ28")
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text)).filter { !$0.hasPrefix("RQ28 ") }
        log.check("RQ23 a turn that the first phone's question started runs a background job; the phone link is reset, a new phone paired and its question joins the turn; the process is lost; at startup the recovered job's wake takes the work over (asserted): the wake turn's durable record names the questions it answers, the first phone's included (Codex R5, the wake)",
                  begun && reset.ok && joined && wake && wakeAsked && names,
                  "begun \(begun) reset \(reset.code) joined \(joined) wake \(wake) (trigger \(startedAtStartup?.content.prefix(40) ?? "none")) asked \(wakeAsked) record \(recordAfterWake.count)")
        log.check("RQ28 the wake turn of RQ23 is lost too before it ends (a second loss); at the next startup nothing takes the work over (asserted); the record stays on disk, and the new phone's next question starts a turn whose mid-turn answer and final reply are not sent to the new phone, because it may answer the first phone's question (Codex R6, the repeated takeover)",
                  wakeAsked && nothingTook && markerKept && asked.answered && asked.shown.isEmpty && asked.notSent == 2 && newOnB.isEmpty,
                  "nothing took \(nothingTook) marker kept \(markerKept) answered \(asked.answered) shown \(asked.shown) not sent \(asked.notSent) other \(newOnB)")
    }

    /// A marker of an unfinished turn that a phone's question started, as
    /// the builds before this round wrote it (the trigger only, no list): a
    /// reminder's fire writes its marker first and starts its turn (the
    /// fire's order). The phone question that started the old turn is in
    /// the new record, so after a reset the replies are not sent to the
    /// phone paired now (Codex R5, the fire; an existing marker).
    private func oldMarkerFireTakeover() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ24") else { return }
        guard let old = manager._testMessages.first(where: { $0.content == "RQ24 typed on the phone" }) else { log.check("RQ24 the carrier", false); return }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { log.check("RQ24 a second phone paired", false); return }
        let marker = ConversationManager.ActiveTurnMarker(triggerMessageId: old.id, startedAt: Date())
        try? JSONEncoder().encode(marker).write(to: manager._testActiveTurnMarkerURL)
        let shownBefore = second.reports.shown.count
        let notSent = manager.phoneRepliesNotSent
        h.server.script([
            MidturnHarness.chatTools([(id: "rq24m", name: "mid_turn_message_user", args: ["text": "RQ24 the answer in the middle"])]),
            MidturnHarness.chatText("RQ24 the reminder's final answer"),
        ])
        let fire = reminder("RQ24 a reminder fired")
        manager._testWriteActiveTurnMarker(for: fire)
        let kept = markerQuestionIds(manager).contains(old.id.uuidString)
        manager._testStartTurn(for: fire)
        _ = await manager._testAwaitIdle(timeout: 90)
        await transportPause(1.0)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        log.check("RQ24 a marker of an unfinished turn that a phone's question started, as earlier builds wrote it (the trigger, no list), is on disk; after a reset a reminder's fire writes its own marker and starts its turn (the fire's order): the new marker records the old trigger, and the turn's mid-turn answer and final reply are not sent to the phone paired now (Codex R5, the fire)",
                  reset.ok && kept && newOnB.isEmpty && manager.phoneRepliesNotSent - notSent == 2,
                  "reset \(reset.code) kept \(kept) shown on the new phone \(newOnB) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    // MARK: R6: nothing is taken before its record is on disk

    /// The follow-up batch [A of before the reset, B of the new phone]: the
    /// active-turn marker cannot be written when the batch would be taken.
    /// Nothing is taken: the batch stays queued (memory and file), nothing
    /// of it is in history, no turn starts. Then the process is lost; the
    /// next startup takes the batch with its record, and the replies are
    /// not sent to the new phone.
    private func followUpMarkerFault() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ25") else { return }
        manager._testSetPolling(true)
        defer { manager._testSetPolling(false) }
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        h.server.script([MidturnHarness.chatText("RQ25 the terminal's answer")])
        manager._testStartTurn(for: terminal("RQ25 typed in the terminal"))
        let held = await transportEventually(20) { gate.hasEntered }
        let askedA = "RQ25 asked on the first phone while the final text was written"
        _ = try? await first.simulator.say(askedA)
        let queuedA = await transportEventually(10) { manager.pendingMidTurnMessages.contains { $0.content == askedA } }
        _ = await transportEventually(10) { manager.phoneLink?.isQuietForReplacement ?? true }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { gate.release(); log.check("RQ25 a second phone paired", false); return }
        let askedB = "RQ25 asked on the new phone"
        _ = try? await second.simulator.say(askedB)
        let queuedB = await transportEventually(10) { manager.pendingMidTurnMessages.contains { $0.content == askedB } }
        let requestsBefore = h.server.completeRequests.count
        // From here every write of the marker fails (the terminal's turn
        // ends; the follow-up would take the batch).
        ConversationManager.activeTurnMarkerWriteFaultForTesting = { true }
        h.server.script([MidturnHarness.chatText("RQ25 never served: no turn may start")])
        gate.release()
        ConversationManager.beforeFinalDeliveryForTesting = nil
        _ = await manager._testAwaitIdle(timeout: 90)
        await transportPause(0.5)
        let stillQueued = manager.pendingMidTurnMessages.filter { $0.content == askedA || $0.content == askedB }.count == 2
        let queueFile = (try? JSONDecoder().decode([Message].self, from: Data(contentsOf: manager._testPendingMidTurnURL)))?
            .filter { $0.content == askedA || $0.content == askedB }.count == 2
        let notInHistory = !manager._testMessages.contains { $0.content == askedA || $0.content == askedB }
        let noTurn = !manager._testIsActive && h.server.completeRequests.count == requestsBefore
        ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
        let copy = killPointCopy()
        await tearDown(manager, nil)
        let shownBefore = second.reports.shown.count
        let next = await restartAtKillPoint(copy, script: [
            MidturnHarness.chatTools([(id: "rq25m", name: "mid_turn_message_user", args: ["text": "RQ25 the answer in the middle after the restart"])]),
            MidturnHarness.chatText("RQ25 the batch's final answer after the restart"),
        ])
        let took = startedAtStartup?.content == askedB
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.5)
        let bodies = h.server.completeRequests.dropFirst(requestsBefore).map { String(decoding: $0.body, as: UTF8.self) }
        let modelSaw = bodies.contains { $0.contains(askedA) && $0.contains(askedB) }
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        log.check("RQ25 the follow-up batch [the first phone's question of before the reset, the new phone's question] when the active-turn marker cannot be written: nothing of it is taken (both stay queued in memory and in the queue file, none is in history, no turn and no model request); after the process is lost the next startup takes the batch (asserted), the model sees both questions, and the turn's replies are not sent to the new phone (Codex R6, the follow-up)",
                  held && queuedA && queuedB && reset.ok && stillQueued && queueFile && notInHistory && noTurn && took && modelSaw && newOnB.isEmpty && next.phoneRepliesNotSent == 2,
                  "held \(held) queued \(queuedA)/\(queuedB) reset \(reset.code) still queued \(stillQueued) file \(queueFile) not in history \(notInHistory) no turn \(noTurn) took \(took) model saw \(modelSaw) shown \(newOnB) not sent \(next.phoneRepliesNotSent)")
    }

    /// The batch [A of before the reset, B of the new phone] waits in the
    /// queue file at startup; the marker cannot be written there. Nothing is
    /// taken (the queue file stays, history holds neither, no turn); at the
    /// next startup, with storage back, the batch's turn holds its replies.
    private func startupQueueMarkerFault() async {
        guard let (old, first, _) = await pairedWithHistory("RQ26") else { return }
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        h.server.script([MidturnHarness.chatText("RQ26 the terminal's answer")])
        old._testStartTurn(for: terminal("RQ26 typed in the terminal"))
        let held = await transportEventually(20) { gate.hasEntered }
        let askedA = "RQ26 asked on the first phone before the reset"
        _ = try? await first.simulator.say(askedA)
        let queuedA = await transportEventually(10) { old.pendingMidTurnMessages.contains { $0.content == askedA } }
        _ = await transportEventually(10) { old.phoneLink?.isQuietForReplacement ?? true }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { gate.release(); log.check("RQ26 a second phone paired", false); return }
        let askedB = "RQ26 asked on the new phone"
        _ = try? await second.simulator.say(askedB)
        let queuedB = await transportEventually(10) { old.pendingMidTurnMessages.contains { $0.content == askedB } }
        await transportPause(0.3)
        let copy = killPointCopy()
        gate.release()
        await tearDown(old, nil)
        let requestsBefore = h.server.completeRequests.count
        ConversationManager.activeTurnMarkerWriteFaultForTesting = { true }
        // (The terminal's turn was still running at the kill: its own marker
        // may resume it here. That is not the batch being taken.)
        let faulted = await restartAtKillPoint(copy, script: [MidturnHarness.chatText("RQ26 the terminal's turn resumed")])
        let noTurn = startedAtStartup?.content != askedB
        _ = await faulted._testAwaitIdle(timeout: 30)
        let notInHistory = !faulted._testMessages.contains { $0.content == askedA || $0.content == askedB }
        let fileKept = (try? JSONDecoder().decode([Message].self, from: Data(contentsOf: faulted._testPendingMidTurnURL)))?
            .filter { $0.content == askedA || $0.content == askedB }.count == 2
        let noRequest = !h.server.completeRequests.dropFirst(requestsBefore)
            .contains { let body = String(decoding: $0.body, as: UTF8.self); return body.contains(askedA) || body.contains(askedB) }
        ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
        await tearDown(faulted, nil)
        let shownBefore = second.reports.shown.count
        let next = await restartOverCurrentFiles(script: [
            MidturnHarness.chatTools([(id: "rq26m", name: "mid_turn_message_user", args: ["text": "RQ26 the answer in the middle after the restart"])]),
            MidturnHarness.chatText("RQ26 the batch's final answer after the restart"),
        ])
        let took = startedAtStartup?.content == askedB
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.5)
        let newOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        log.check("RQ26 the batch [the first phone's question of before the reset, the new phone's question] waits in the queue file at startup and the active-turn marker cannot be written: nothing is taken (the queue file stays, neither question is in history, no turn starts on the batch and no model request carries it); at the next startup the batch's turn (asserted) sends neither its mid-turn answer nor its final reply to the new phone (Codex R6, the startup batch)",
                  held && queuedA && queuedB && reset.ok && noTurn && notInHistory && fileKept && noRequest && took && newOnB.isEmpty && next.phoneRepliesNotSent == 2,
                  "held \(held) queued \(queuedA)/\(queuedB) reset \(reset.code) no turn \(noTurn) not in history \(notInHistory) file kept \(fileKept) no request \(noRequest) took \(took) shown \(newOnB) not sent \(next.phoneRepliesNotSent)")
    }

    /// A turn a finished background job started (its kind writes no marker
    /// as shipped); phone A's question joins it; the link is reset and phone
    /// B paired; the process is lost. Nothing takes the work over at
    /// startup (a completion turn is not resumed), and the record of A stays
    /// on disk: B's next question starts a turn whose replies are not sent
    /// to B (Codex R6, a phone question joining an unmarked turn).
    private func completionTurnJoined() async {
        guard let (old, first, _) = await pairedWithHistory("RQ27") else { return }
        let askedA = "RQ27 asked on the first phone while the completion turn ran"
        let completion = Message(role: .user, content: "RQ27 a background job finished", kind: .bashComplete)
        let holdStart = RequestHold("RQ27 a background job finished")
        let hold = RequestHold(askedA)
        h.server.requestObserver = { holdStart.observe($0); hold.observe($0) }
        h.server.script([
            MidturnHarness.chatTools([(id: "rq27a", name: "mid_turn_message_user", args: ["text": "RQ27 looking at the job"])]),
            MidturnHarness.chatText("RQ27 never served: the process is lost first"),
        ])
        old._testStartTurn(for: completion)
        let begun = await transportEventually(30) { holdStart.hasArrived }
        _ = try? await first.simulator.say(askedA)
        _ = await transportEventually(10) { old.pendingMidTurnMessages.contains { $0.content == askedA } }
        holdStart.open()
        let joined = await transportEventually(30) { hold.hasArrived }
        let recorded = old._testMessages.first { $0.content == askedA }.map { markerQuestionIds(old).contains($0.id.uuidString) } ?? false
        _ = await transportEventually(10) { old.phoneLink?.isQuietForReplacement ?? true }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { hold.open(); h.server.requestObserver = nil; log.check("RQ27 a second phone paired", false); return }
        await transportPause(0.3)
        let copy = killPointCopy()
        await tearDown(old, hold)
        let next = await restartAtKillPoint(copy, script: [])
        let nothingTook = startedAtStartup == nil
        let asked = await newPhoneAsksAfterRestart(next, second, "RQ27")
        log.check("RQ27 a turn a finished background job started; the first phone's question joins it (the record on disk names it, asserted); the phone link is reset, a new phone paired, the process lost; nothing takes the work over at startup (asserted); the new phone's next question starts a turn whose mid-turn answer and final reply are not sent to the new phone (Codex R6, a phone question joining a turn whose kind had no marker)",
                  begun && joined && recorded && reset.ok && nothingTook && asked.answered && asked.shown.isEmpty && asked.notSent == 2,
                  "begun \(begun) joined \(joined) recorded \(recorded) reset \(reset.code) nothing took \(nothingTook) answered \(asked.answered) shown \(asked.shown) not sent \(asked.notSent)")
    }

    /// RQ21's setting (a reminder's turn that phone A's question joined
    /// while a background job ran; reset; phone B paired; the process lost),
    /// and at the next startup every marker write fails: the recovered job's
    /// wake still takes the work over (its work holds no phone message, and
    /// everything it would record is on disk already), and the marker it
    /// could not replace is not removed by the resume pass: it is the
    /// durable record of what the wake turn took over. The wake turn's
    /// replies and those of B's next turn are not sent to B.
    private func takeoverWriteFails() async {
        guard let (old, first, _) = await pairedWithHistory("RQ34") else { return }
        let askedA = "RQ34 asked on the first phone while the reminder ran"
        let hold = RequestHold(askedA)
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([
            MidturnHarness.chatTools([(id: "rq34a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatText("RQ34 never served: the process is lost first"),
        ])
        old._testStartTurn(for: reminder("RQ34 a reminder fired"))
        let begun = await h.waitForRunningJob() != nil
        _ = try? await first.simulator.say(askedA)
        let joined = await transportEventually(30) { hold.hasArrived }
        _ = await transportEventually(10) { old.phoneLink?.isQuietForReplacement ?? true }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { hold.open(); h.server.requestObserver = nil; log.check("RQ34 a second phone paired", false); return }
        await transportPause(0.3)
        let copy = killPointCopy()
        await tearDown(old, hold)
        let shownBefore = second.reports.shown.count
        ConversationManager.activeTurnMarkerWriteFaultForTesting = { true }
        let next = await restartAtKillPoint(copy, script: [
            MidturnHarness.chatTools([(id: "rq34m", name: "mid_turn_message_user", args: ["text": "RQ34 the wake turn's answer in the middle"])]),
            MidturnHarness.chatText("RQ34 the wake turn's final answer"),
        ])
        let wake = startedAtStartup?.kind == .bashComplete
        let askedAId = next._testMessages.first { $0.content == askedA }?.id.uuidString
        let kept = askedAId.map { markerQuestionIds(next).contains($0) } ?? false
        ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
        _ = await next._testAwaitIdle(timeout: 90)
        await transportPause(1.0)
        let wakeOnB = Array(second.reports.shown.dropFirst(shownBefore).map(\.text))
        let wakeHeld = next.phoneRepliesNotSent == 2
        let asked = await newPhoneAsksAfterRestart(next, second, "RQ34")
        log.check("RQ34 a takeover whose own marker write fails at startup (RQ21's setting, every write failing there): the recovered job's wake still takes the work over (asserted), the old marker naming the first phone's question is kept by the resume pass (not removed), the wake turn's replies are not sent to the new phone, and neither are those of the new phone's next turn, which carries the kept record",
                  begun && joined && reset.ok && wake && kept && wakeOnB.isEmpty && wakeHeld && asked.answered && asked.shown.isEmpty && asked.notSent == 2,
                  "begun \(begun) joined \(joined) reset \(reset.code) wake \(wake) kept \(kept) wake shown \(wakeOnB) wake held \(wakeHeld) answered \(asked.answered) shown \(asked.shown) not sent \(asked.notSent)")
    }

    // MARK: R7: an unreadable marker through ordinary startup

    /// After a reset and a new pairing, the marker on disk cannot be decoded;
    /// the process restarts, the ordinary startup passes run with nothing to
    /// take over (asserted). The marker is not deleted before it is a durable
    /// "not known" record; the new phone's next question starts a turn whose
    /// replies are not sent to it (Codex R7).
    private func unreadableThroughStartup() async {
        guard let (old, first, _) = await pairedWithHistory("RQ29") else { return }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { log.check("RQ29 a second phone paired", false); return }
        try? Data("{\"not\":\"a marker".utf8).write(to: old._testActiveTurnMarkerURL)
        let copy = killPointCopy()
        await tearDown(old, nil)
        let next = await restartAtKillPoint(copy, script: [])
        let nothingTook = startedAtStartup == nil
        let kept = FileManager.default.fileExists(atPath: next._testActiveTurnMarkerURL.path)
        let asked = await newPhoneAsksAfterRestart(next, second, "RQ29")
        log.check("RQ29 after a reset and a new pairing the active-turn marker cannot be decoded; ordinary startup runs with nothing to take over (asserted): the marker is not deleted (it is kept as a \"not known\" record), and the new phone's next question starts a turn whose mid-turn answer and final reply are not sent to it (Codex R7)",
                  reset.ok && nothingTook && kept && asked.answered && asked.shown.isEmpty && asked.notSent == 2,
                  "reset \(reset.code) nothing took \(nothingTook) kept \(kept) answered \(asked.answered) shown \(asked.shown) not sent \(asked.notSent)")
    }

    /// The same with the switch off for the first startup (a phone install
    /// started once without the phone app): the "not known" record survives
    /// that startup, and a later process with the switch on still holds the
    /// replies back (the switch-off gap of round 3, 14.5).
    private func unreadableSwitchOff() async {
        guard let (old, first, _) = await pairedWithHistory("RQ30") else { return }
        let reset = old.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(old) else { log.check("RQ30 a second phone paired", false); return }
        try? Data("{\"not\":\"a marker".utf8).write(to: old._testActiveTurnMarkerURL)
        let copy = killPointCopy()
        await tearDown(old, nil)
        lifeSwitch(false)
        let off = await restartAtKillPoint(copy, script: [])
        let nothingTook = startedAtStartup == nil
        let keptOff = FileManager.default.fileExists(atPath: off._testActiveTurnMarkerURL.path)
        await tearDown(off, nil)
        lifeSwitch(true)
        let next = await restartOverCurrentFiles(script: [])
        let asked = await newPhoneAsksAfterRestart(next, second, "RQ30")
        log.check("RQ30 the marker cannot be decoded and the first startup runs with the switch off (nothing takes over, asserted): the marker is kept; a later process with the switch on starts the new phone's turn, whose mid-turn answer and final reply are not sent to it (the switch-off gap)",
                  reset.ok && nothingTook && keptOff && asked.answered && asked.shown.isEmpty && asked.notSent == 2,
                  "reset \(reset.code) nothing took \(nothingTook) kept with the switch off \(keptOff) answered \(asked.answered) shown \(asked.shown) not sent \(asked.notSent)")
    }

    // MARK: a phone's question while idle, the marker cannot be written

    private func phoneIdleMarkerFault() async {
        guard let (manager, phone, _) = await pairedWithHistory("RQ33") else { return }
        let asked = "RQ33 asked while the marker cannot be written"
        let requestsBefore = h.server.completeRequests.count
        let outcomesBefore = phone.reports.outcomes.count
        ConversationManager.activeTurnMarkerWriteFaultForTesting = { true }
        h.server.script([MidturnHarness.chatText("RQ33 answered once")])
        _ = try? await phone.simulator.say(asked)
        let refused = await transportEventually(10) { phone.reports.outcomes.dropFirst(outcomesBefore).first == "not_saved" }
        await transportPause(0.3)
        let nothing = !manager._testIsActive && h.server.completeRequests.count == requestsBefore
            && !manager._testMessages.contains { $0.content == asked }
        ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
        clock.advance(seconds: 6)
        let later = await transportEventually(15) { phone.reports.shown.map(\.text).contains("RQ33 answered once") }
        _ = await manager._testAwaitIdle()
        let once = manager._testMessages.filter { $0.content == asked }.count == 1
        log.check("RQ33 a phone's question while nothing runs, and the active-turn marker cannot be written: nothing is taken (`not_saved`, not in history, no turn, no model request); with storage back the phone's resend is answered, once (the invariant at the phone's own start)",
                  refused && nothing && later && once,
                  "refused \(refused) nothing \(nothing) later \(later) once \(once) outcomes \(phone.reports.outcomes.dropFirst(outcomesBefore))")
    }

    // MARK: a Mind import replaces the conversation a record refers to

    /// MI4 (in `manager-mind`): a record of phone questions on disk refers
    /// to the conversation an import replaces, and is discarded by the
    /// import; a marker with no phone field is left as shipped.
    func mindDiscardsRecord() async {
        let manager = await fresh()
        manager._testSeedHistory([h.user("MI4 typed in the terminal")])
        let archive = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let file = archive.appendingPathComponent("s7-record-\(UUID().uuidString).mind")
        defer { try? FileManager.default.removeItem(at: file) }
        var exported = true
        do { try await MindExportService.shared.exportMind(to: file) } catch { exported = false }
        var record = ConversationManager.ActiveTurnMarker(
            triggerMessageId: UUID(), startedAt: Date(),
            phoneQuestions: [ConversationManager.PhoneQuestionRef(id: UUID(), sentAt: Date())])
        record.carryOnly = true
        try? JSONEncoder().encode(record).write(to: manager._testActiveTurnMarkerURL)
        let first = await manager.performMindImport(from: file)
        var imported = false
        if case .success = first { imported = true }
        let discarded = !FileManager.default.fileExists(atPath: manager._testActiveTurnMarkerURL.path)
        let plain = ConversationManager.ActiveTurnMarker(triggerMessageId: UUID(), startedAt: Date())
        try? JSONEncoder().encode(plain).write(to: manager._testActiveTurnMarkerURL)
        let secondOutcome = await manager.performMindImport(from: file)
        var secondImported = false
        if case .success = secondOutcome { secondImported = true }
        let left = FileManager.default.fileExists(atPath: manager._testActiveTurnMarkerURL.path)
        try? FileManager.default.removeItem(at: manager._testActiveTurnMarkerURL)
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        log.check("MI4 a Mind import discards a record of phone questions on disk (it refers to the conversation the import replaced); a marker with no phone field is left as shipped (S7 correction round 4, the import's disposal rule)",
                  exported && imported && discarded && secondImported && left,
                  "exported \(exported) imported \(first) discarded \(discarded) second import \(secondOutcome) plain left \(left)")
    }

    // MARK: control: an install that never had a phone

    /// With the switch off, no phone file, no phone key and no release
    /// mark: a marker that cannot be decoded is removed at startup, as
    /// shipped, and a marker of a turn with no phone message has exactly the
    /// shipped keys.
    private func neverPhoneControl() async {
        let manager = await fresh()
        lifeSwitch(false)
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        let quiet = Message(role: .user, content: "RQ31 typed on Telegram")
        manager._testWriteActiveTurnMarker(for: quiet)
        let keys = Set(markerJSON(manager)?.keys.map { $0 } ?? [])
        try? Data("{\"not\":\"a marker".utf8).write(to: manager._testActiveTurnMarkerURL)
        await tearDown(manager, nil)
        let next = await restartOverCurrentFiles(script: [])
        let removed = !FileManager.default.fileExists(atPath: next._testActiveTurnMarkerURL.path)
        let noPhoneFiles = phoneFilesPresent().isEmpty
        lifeSwitch(true)
        log.check("RQ31 the control (an install that never had a phone: switch off, no phone file, no release mark): a marker of a turn with no phone message has exactly the shipped keys, and a marker that cannot be decoded is removed at startup as shipped",
                  keys == ["triggerMessageId", "startedAt"] && removed && noPhoneFiles,
                  "keys \(keys.sorted()) removed \(removed) no phone files \(noPhoneFiles) \(phoneFilesPresent())")
    }
}
