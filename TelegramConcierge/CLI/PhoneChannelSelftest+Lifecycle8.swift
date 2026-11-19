import BrigliaLink
import Foundation

// Stage S7, correction round 5 (Codex round 4: R8 and R9).
//
// `manager-dispose` (new group): who may dispose of the active-turn
// marker (R8: a stale turn's late cleanup must not delete another turn's
// record it cannot decode), and an install with no phone evidence behaving
// exactly as `15a9b76c` did at a failed resume rewrite and at the stall's
// re-mark (R9), with the phone-evidence counterparts.

extension PhoneManagerLab {
    func s7Dispose() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer {
            ConversationManager.beforeFinalDeliveryForTesting = nil
            ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
            h.server.requestObserver = nil
            lifeSwitch(true)
        }
        await staleCleanup("RQ39", damaged: true)
        await staleCleanup("RQ40", damaged: false)
        await failedResumeRewrite("RQ35", phoneEvidence: false)
        await failedResumeRewrite("RQ37", phoneEvidence: true)
        await remarkStart("RQ36", phoneEvidence: false)
        await remarkStart("RQ38", phoneEvidence: true)
    }

    /// The marker's start time as stored (seconds since 2001, JSONEncoder's default).
    func markerStart(_ manager: ConversationManager) -> Double? {
        markerJSON(manager)?["startedAt"] as? Double
    }

    /// An install with no phone evidence: the switch off, no phone file, no
    /// phone key, no release mark.
    func neverPhone() async -> ConversationManager {
        let manager = await fresh()
        lifeSwitch(false)
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        return manager
    }

    // MARK: R8

    /// Turn T (the terminal's) is held after its final save and stopped by
    /// /stop: the run is cleared while T is still unwinding. Phone A's
    /// question starts turn U, whose first model request is held. The link
    /// is reset and phone B paired. `damaged`: U's marker becomes bytes that
    /// cannot be decoded. Then T's late cleanup runs. The process is lost.
    /// RQ39: the record is not deleted by T (it has no authority over U's
    /// record); after the restart nothing takes the work over, and B's next
    /// question starts a turn whose replies are not sent to B.
    /// RQ40 (control): U's marker is valid; T's cleanup leaves it, and at
    /// startup U is resumed.
    private func staleCleanup(_ tag: String, damaged: Bool) async {
        guard let (manager, first, _) = await pairedWithHistory(tag) else { return }
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        h.server.script([MidturnHarness.chatText("\(tag) the terminal's answer")])
        let typed = terminal("\(tag) typed in the terminal")
        manager._testStartTurn(for: typed)
        let held = await transportEventually(20) { gate.hasEntered }
        await manager._testStop()
        let cleared = !manager._testIsActive
        ConversationManager.beforeFinalDeliveryForTesting = nil
        let askedA = "\(tag) asked on the first phone (it starts the turn)"
        let holdU = RequestHold(askedA)
        h.server.requestObserver = { holdU.observe($0) }
        h.server.script([MidturnHarness.chatText("\(tag) never served: the process is lost first")])
        _ = try? await first.simulator.say(askedA)
        let uStarted = await transportEventually(30) { holdU.hasArrived }
        let aId = manager._testMessages.first { $0.content == askedA }?.id.uuidString
        var reset = true
        var second: TransportPhone?
        if damaged {
            _ = await transportEventually(10) { manager.phoneLink?.isQuietForReplacement ?? true }
            reset = manager.resetPhoneLink().ok
            await first.simulator.stop()
            second = await pair(manager)
            try? Data("{\"not\":\"a marker".utf8).write(to: manager._testActiveTurnMarkerURL)
        }
        // The stopped turn's late cleanup is awaited by its own signal (it
        // names T's trigger), not by a pause (Codex S7 round-5 note).
        let cleanup = RoutingTaskBox()
        ConversationManager.ownedMarkerClearObservedForTesting = { id in if id == typed.id { cleanup.flag = true } }
        gate.release()
        let cleaned = await transportEventually(20) { cleanup.flag }
        ConversationManager.ownedMarkerClearObservedForTesting = nil
        let present = FileManager.default.fileExists(atPath: manager._testActiveTurnMarkerURL.path)
        let stillU = (markerJSON(manager)?["triggerMessageId"] as? String) == aId
        let copy = killPointCopy()
        await tearDown(manager, holdU)
        if damaged {
            guard let second else { log.check("\(tag) a second phone paired", false); return }
            let next = await restartAtKillPoint(copy, script: [])
            let nothingTook = startedAtStartup == nil
            let asked = await newPhoneAsksAfterRestart(next, second, tag)
            log.check("\(tag) a turn stopped by /stop is still unwinding when phone A's question starts the next turn U; the link is reset, phone B paired, U's marker becomes bytes that cannot be decoded, then the stopped turn's late cleanup runs and the process is lost: the cleanup does not delete U's record (it has no authority over it), nothing takes the work over at startup (asserted), and B's next question starts a turn whose mid-turn answer and final reply are not sent to B (Codex R8)",
                      held && cleared && uStarted && reset && cleaned && present && nothingTook && asked.answered && asked.shown.isEmpty && asked.notSent == 2,
                      "held \(held) cleared \(cleared) U started \(uStarted) reset \(reset) record present after the late cleanup \(present) nothing took \(nothingTook) answered \(asked.answered) shown \(asked.shown) not sent \(asked.notSent)")
        } else {
            let next = await restartAtKillPoint(copy, script: [MidturnHarness.chatText("\(tag) U answered after the restart")])
            let resumed = startedAtStartup?.content == askedA
            _ = await next._testAwaitIdle(timeout: 60)
            log.check("\(tag) the control: the same with U's marker valid: the stopped turn's late cleanup leaves U's marker (it names U), and at startup U is resumed",
                      held && cleared && uStarted && cleaned && present && stillU && resumed,
                      "held \(held) cleared \(cleared) U started \(uStarted) present \(present) names U \(stillU) resumed \(resumed) (trigger \(startedAtStartup?.content.prefix(50) ?? "none"))")
        }
    }

    // MARK: R9

    /// A committed Telegram message and its marker (an interrupted turn); at
    /// startup every marker write fails. With no phone evidence (RQ35), as
    /// `15a9b76c`: the turn is resumed, its old marker is removed before it
    /// starts, so after another loss nothing is resumed again. With phone
    /// evidence (RQ37), as round 4: the old marker is kept (the record of
    /// what the resumed turn answers) and is resumable after the loss.
    private func failedResumeRewrite(_ tag: String, phoneEvidence: Bool) async {
        var manager: ConversationManager
        if phoneEvidence {
            guard let (paired, _, _) = await pairedWithHistory(tag) else { return }
            manager = paired
            Prefs.store.set(Date().addingTimeInterval(-3600).timeIntervalSince1970, forKey: ConversationManager.phoneCarriersReleasedKey)
        } else {
            manager = await neverPhone()
        }
        let typed = Message(role: .user, content: "\(tag) typed on Telegram")
        manager._testSeedHistory(manager._testMessages + [typed])
        manager._testWriteActiveTurnMarker(for: typed)
        let written = markerJSON(manager) != nil
        await tearDown(manager, nil)
        ConversationManager.activeTurnMarkerWriteFaultForTesting = { true }
        let hold = RequestHold("\(tag) typed on Telegram")
        h.server.requestObserver = { hold.observe($0) }
        let next = await restartOverCurrentFiles(script: [MidturnHarness.chatText("\(tag) never served: the process is lost first")])
        let resumed = startedAtStartup?.id == typed.id
        let asked = await transportEventually(20) { hold.hasArrived }
        let markerAfter = FileManager.default.fileExists(atPath: next._testActiveTurnMarkerURL.path)
        ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
        let copy = killPointCopy()
        await tearDown(next, hold)
        let third = await restartAtKillPoint(copy, script: [MidturnHarness.chatText("\(tag) answered after the second start")])
        let resumedAgain = startedAtStartup?.id == typed.id
        _ = await third._testAwaitIdle(timeout: 60)
        lifeSwitch(true)
        if phoneEvidence {
            log.check("\(tag) with phone evidence: an interrupted turn resumed at startup while every marker write fails keeps its old marker (the durable record of what it answers); after another loss it is resumed again (round 4's behavior, kept)",
                      written && resumed && asked && markerAfter && resumedAgain,
                      "written \(written) resumed \(resumed) asked \(asked) marker kept \(markerAfter) resumed again \(resumedAgain)")
        } else {
            log.check("\(tag) an install with no phone evidence: an interrupted turn resumed at startup while every marker write fails has its old marker removed before it starts, as 15a9b76c did; after another loss nothing is resumed again (Codex R9)",
                      written && resumed && asked && !markerAfter && !resumedAgain,
                      "written \(written) resumed \(resumed) asked \(asked) marker kept \(markerAfter) resumed again \(resumedAgain)")
        }
    }

    /// The stall's re-mark of a running Telegram turn: with no phone
    /// evidence (RQ36) the marker takes a new start time, as 15a9b76c did;
    /// with phone evidence (RQ38) it keeps the turn's start time (round 4).
    private func remarkStart(_ tag: String, phoneEvidence: Bool) async {
        var manager: ConversationManager
        if phoneEvidence {
            guard let (paired, _, _) = await pairedWithHistory(tag) else { return }
            manager = paired
        } else {
            manager = await neverPhone()
        }
        let typed = Message(role: .user, content: "\(tag) typed on Telegram")
        let hold = RequestHold(typed.content)
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([MidturnHarness.chatText("\(tag) answered")])
        manager._testStartTurn(for: typed)
        let asked = await transportEventually(20) { hold.hasArrived }
        let before = markerStart(manager)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let remarked = manager._testRemark()
        let after = markerStart(manager)
        hold.open()
        h.server.requestObserver = nil
        _ = await manager._testAwaitIdle(timeout: 60)
        lifeSwitch(true)
        let moved = before != nil && after != nil && after! > before!
        if phoneEvidence {
            log.check("\(tag) with phone evidence: the stall's re-mark of a running turn keeps the turn's start time (round 4's behavior, kept)",
                      asked && remarked && before != nil && after == before,
                      "asked \(asked) remarked \(remarked) start \(before as Any) → \(after as Any)")
        } else {
            log.check("\(tag) an install with no phone evidence: the stall's re-mark of a running turn writes a new start time, as 15a9b76c did (Codex R9)",
                      asked && remarked && moved,
                      "asked \(asked) remarked \(remarked) start \(before as Any) → \(after as Any)")
        }
    }
}
