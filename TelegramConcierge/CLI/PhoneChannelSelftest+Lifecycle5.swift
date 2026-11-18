import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S7, correction round 2 (Codex round 1: R1 and R2).
//
// `manager-life`: a reply for the app chat whose turn holds a phone's
// message that a reset released, in the compositions RQ1 to RQ3 do not
// make: a turn nobody asked for that a phone's question joins (R1, with
// its final and error replies), a released question followed by a newer
// phone's question (RQ8), and the two controls (RQ6, RQ7).
// `manager-wipe`: the file-only wipe (switch off) whose generation save
// cannot be read back (R2), composed with the real `/deleteuserdata`
// (WM12). `host-filewipe`: the same on the files alone (LF5) and through
// a host with no phone key (LF6).

/// Holds the model's answer to the first request whose body carries a
/// given text, until the check opens it (the server thread waits; the
/// main actor is free to reset and pair meanwhile).
final class RequestHold: @unchecked Sendable {
    private let lock = NSLock()
    private let marker: String
    private var arrived = false
    private let gate = DispatchSemaphore(value: 0)

    init(_ marker: String) { self.marker = marker }

    var hasArrived: Bool {
        lock.lock()
        defer { lock.unlock() }
        return arrived
    }

    func observe(_ request: CapturedHTTPRequest) {
        guard String(decoding: request.body, as: UTF8.self).contains(marker) else { return }
        lock.lock()
        let first = !arrived
        arrived = true
        lock.unlock()
        if first { _ = gate.wait(timeout: .now() + 60) }
    }

    func open() { gate.signal() }
}

extension PhoneManagerLab {
    /// R1 (Codex round 1): RQ4 to RQ8.
    func releasedQuestionsJoined() async {
        await ambientTurnJoinedByReleasedQuestion("RQ4", legacy: false)
        await ambientTurnJoinedByReleasedQuestion("RQ4L", legacy: true)
        await ambientTurnJoinedErrorReply()
        await releasedQuestionControls()
    }

    /// A turn nobody asked for, with phone A's question joining it. The
    /// model's next answer is held until the phone link was reset and
    /// phone B paired; then it answers in the middle and at the end.
    private func ambientTurnJoinedByReleasedQuestion(_ tag: String, legacy: Bool) async {
        guard let (manager, first, _) = await pairedWithHistory(tag) else { return }
        if legacy { setenv("BRIGLIA_MIDTURN_TYPED_ANNOTATIONS", "0", 1) }
        defer { unsetenv("BRIGLIA_MIDTURN_TYPED_ANNOTATIONS") }
        let asked = "\(tag) asked on the first phone while the reminder ran"
        let notSent = manager.phoneRepliesNotSent
        let hold = RequestHold(asked)
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([
            MidturnHarness.chatTools([(id: "\(tag.lowercased())a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatTools([(id: "\(tag.lowercased())b", name: "mid_turn_message_user", args: ["text": "\(tag) the answer in the middle"])]),
            MidturnHarness.chatText("\(tag) the reminder's final answer"),
        ])
        manager._testStartTurn(for: h.user("\(tag) a reminder fired"))
        guard await h.waitForRunningJob() != nil else {
            hold.open()
            h.server.requestObserver = nil
            log.check("\(tag) the job started", false)
            return
        }
        _ = try? await first.simulator.say(asked)
        let joined = await transportEventually(30) { hold.hasArrived }
        let quiet = await transportEventually(10) { manager.phoneLink?.isQuietForReplacement ?? true }
        let joinedAsPhone = manager.lastMidTurnUserAddress?.kind == .phone
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        let second = await pair(manager)
        hold.open()
        _ = await manager._testAwaitIdle()
        h.server.requestObserver = nil
        await transportPause(0.5)
        let onSecond = second?.reports.shown.map(\.text) ?? ["(no second phone)"]
        let history = savedHistory()
        let inHistory = history.contains { $0.content == "\(tag) the answer in the middle" }
            && history.contains { $0.content == "\(tag) the reminder's final answer" } && history.contains { $0.content == asked }
        let how = legacy ? " (the legacy mid-turn delivery, BRIGLIA_MIDTURN_TYPED_ANNOTATIONS=0)" : ""
        log.check("\(tag) a turn nobody asked for (a reminder) that a phone's question joins while it runs; the phone link is reset and another phone paired before the model answers: the mid-turn answer and the final reply are in history and are not sent to the phone paired now (Codex R1, and the final reply, which looked only at the reminder)\(how)",
                  joined && quiet && joinedAsPhone && reset.ok && second != nil && onSecond.isEmpty && manager.phoneRepliesNotSent - notSent == 2 && inHistory,
                  "joined \(joined) quiet \(quiet) as phone \(joinedAsPhone) reset \(reset.code) second \(second != nil) shown on it \(onSecond) not sent \(manager.phoneRepliesNotSent - notSent) inHistory \(inHistory)")
    }

    /// The same composition, and the model refuses: the error reply.
    private func ambientTurnJoinedErrorReply() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ5") else { return }
        let asked = "RQ5 asked on the first phone while the reminder ran"
        let notSent = manager.phoneRepliesNotSent
        let hold = RequestHold(asked)
        h.server.requestObserver = { hold.observe($0) }
        h.server.script([
            MidturnHarness.chatTools([(id: "rq5a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            "{\"error\":{\"message\":\"RQ5 refused by the model\"}}",
        ], statuses: [200, 400])
        manager._testStartTurn(for: h.user("RQ5 a reminder fired"))
        guard await h.waitForRunningJob() != nil else {
            hold.open()
            h.server.requestObserver = nil
            log.check("RQ5 the job started", false)
            return
        }
        _ = try? await first.simulator.say(asked)
        let joined = await transportEventually(30) { hold.hasArrived }
        _ = await transportEventually(10) { manager.phoneLink?.isQuietForReplacement ?? true }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        let second = await pair(manager)
        hold.open()
        _ = await manager._testAwaitIdle(timeout: 90)
        h.server.requestObserver = nil
        await transportPause(0.5)
        let onSecond = second?.reports.shown.map(\.text) ?? ["(no second phone)"]
        log.check("RQ5 the same, and the model refuses: the error reply is not sent to the phone paired now (it looked only at the reminder)",
                  joined && reset.ok && second != nil && onSecond.isEmpty && manager.phoneRepliesNotSent - notSent == 1,
                  "joined \(joined) reset \(reset.code) shown on it \(onSecond) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    /// The controls, after a reset with a new phone paired: a turn nobody
    /// asked for with no phone's question (RQ6), the new phone's question
    /// joining a turn nobody asked for (RQ7); and a released question
    /// followed by the new phone's question (RQ8: held back).
    private func releasedQuestionControls() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ6") else { return }
        guard let old = manager._testMessages.first(where: { $0.content == "RQ6 typed on the phone" }) else { log.check("RQ6 the carrier", false); return }
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { log.check("RQ6 a second phone paired", false); return }
        var notSent = manager.phoneRepliesNotSent

        // RQ6: a reminder's turn, no phone's question: both texts arrive.
        h.server.script([
            MidturnHarness.chatTools([(id: "rq6", name: "mid_turn_message_user", args: ["text": "RQ6 the reminder's progress"])]),
            MidturnHarness.chatText("RQ6 the reminder's answer"),
        ])
        manager._testStartTurn(for: h.user("RQ6 a reminder fired"))
        _ = await manager._testAwaitIdle()
        let ambient = await transportEventually(8) { second.reports.shown.map(\.text).suffix(2) == ["RQ6 the reminder's progress", "RQ6 the reminder's answer"] }
        log.check("RQ6 the control: after the reset, a turn nobody asked for and that no phone's question joined still sends its mid-turn text and its reply to the phone paired now",
                  reset.ok && ambient && manager.phoneRepliesNotSent == notSent, "reset \(reset.code) shown \(second.reports.shown.map(\.text)) not sent \(manager.phoneRepliesNotSent - notSent)")

        // RQ7: the new phone's question joins a reminder's turn.
        let asked = "RQ7 asked on the new phone while the reminder ran"
        h.server.script([
            MidturnHarness.chatTools([(id: "rq7a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatTools([(id: "rq7b", name: "mid_turn_message_user", args: ["text": "RQ7 the answer in the middle"])]),
            MidturnHarness.chatText("RQ7 the final answer"),
        ])
        manager._testStartTurn(for: h.user("RQ7 a reminder fired"))
        let started = await h.waitForRunningJob() != nil
        _ = try? await second.simulator.say(asked)
        _ = await manager._testAwaitIdle()
        let answered = await transportEventually(8) { second.reports.shown.map(\.text).suffix(2) == ["RQ7 the answer in the middle", "RQ7 the final answer"] }
        let joined = manager._testMessages.contains { $0.content == asked && $0.originChannel == appChat }
        log.check("RQ7 the control: the newly paired phone's own question joins a turn nobody asked for: the mid-turn answer and the final reply reach it (a message stored after the reset is never released)",
                  started && joined && answered && manager.phoneRepliesNotSent == notSent,
                  "started \(started) joined \(joined) shown \(second.reports.shown.map(\.text).suffix(2)) not sent \(manager.phoneRepliesNotSent - notSent)")

        // RQ8: a question of before the reset starts the turn (it waited
        // in the queue), the new phone's question joins it.
        notSent = manager.phoneRepliesNotSent
        let before = second.reports.shown.count
        h.server.script([
            MidturnHarness.chatTools([(id: "rq8a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatTools([(id: "rq8b", name: "mid_turn_message_user", args: ["text": "RQ8 the answer in the middle"])]),
            MidturnHarness.chatText("RQ8 the final answer"),
        ])
        // (Codex round 2: the new phone's question must be seen in a model
        // request before the answers are served, or the check would pass
        // on the released trigger alone.)
        let askedB = "RQ8 asked on the new phone while that turn ran"
        let holdB = RequestHold(askedB)
        h.server.requestObserver = { holdB.observe($0) }
        manager._testStartTurn(for: Message(role: .user, content: "RQ8 queued before the reset", timestamp: old.timestamp, originChannel: PhoneLinkService.address))
        let running = await h.waitForRunningJob() != nil
        _ = try? await second.simulator.say(askedB)
        let joinedB = await transportEventually(30) { holdB.hasArrived }
        holdB.open()
        _ = await manager._testAwaitIdle()
        h.server.requestObserver = nil
        await transportPause(0.8)
        let newer = Array(second.reports.shown.dropFirst(before).map(\.text))
        let leaked = newer.contains("RQ8 the answer in the middle") || newer.contains("RQ8 the final answer")
        log.check("RQ8 a turn that a question of before the reset started (it waited in the queue across the reset) and that the new phone's question joins: neither the mid-turn answer nor the final reply goes to the phone paired now; it may be the old question they answer (S7 correction round 2: the mid-turn rule looked only at the latest phone's question). The new phone's question is seen in a model request before the answers are served (round 3)",
                  running && joinedB && !leaked && manager.phoneRepliesNotSent - notSent == 2,
                  "running \(running) joinedB \(joinedB) shown since \(newer) not sent \(manager.phoneRepliesNotSent - notSent)")
    }

    // MARK: manager-wipe

    /// R2 (Codex round 1), composed: the switch off, a phone paired
    /// earlier, and the file-only wipe's generation save takes effect,
    /// reports a failure and cannot be read back.
    func wipeSwitchOffNotKnown() async {
        guard let (_, phone, _) = await pairedWithHistory("WM12") else { return }
        await phone.simulator.stop()
        lifeSwitch(false)
        defer { lifeSwitch(true) }
        let off = await restartManager()
        let kept = savedHistory().count
        final class Faulted { var done = false }
        let faulted = Faulted()
        ConversationManager.phoneFileWipeDiskForTesting = { folder in
            let disk = PhoneLinkDisk(directory: folder)
            if !faulted.done {
                faulted.done = true
                disk.failNextSaveForTesting(of: LinkFile.pairings.rawValue, .after, thenUnreadable: true)
            }
            return disk
        }
        defer { ConversationManager.phoneFileWipeDiskForTesting = nil }
        let first = await off.deleteAllMemory()
        let said = first.count == 1 && aborted(first) && (first.first ?? "").contains("could not confirm")
            && (first.first ?? "").contains("run /deleteuserdata again")
        let whole = kept >= 2 && savedHistory().count == kept && off._testMessages.count == kept && !off.isRestoringMind
        let raised = generationOnDisk() == 1
        let second = await off.deleteAllMemory()
        let finished = !aborted(second) && savedHistory().isEmpty && off._testMessages.isEmpty && generationOnDisk() == 2 && off.phoneLink == nil
        lifeSwitch(true)
        let on = await restartManager()
        let back = on.phoneLink?.snapshot()
        await phone.simulator.start()
        let erased = await transportEventually(10) { self.erasures(phone) >= 1 }
        let acknowledged = await transportEventually(10) { on.phoneLink?.snapshot().devices.first?.wipeAcknowledged == 2 }
        log.check("WM12 with the switch off and a phone paired earlier, the file-only wipe's save of the generation takes effect, reports a failure and cannot be read back: /deleteuserdata aborts with the conversation whole and says that it could not confirm and must be run again (not \"nothing was deleted\"); the generation is raised on disk. Asked again it finishes; with the switch on again the link recovers at the raised generation and the phone erases its chat and confirms (Codex R2, the switch-off caller)",
                  faulted.done && said && whole && raised && finished && back?.wipeGeneration == 2 && back?.devices.count == 1 && erased && acknowledged,
                  "first \(first) whole \(whole) raised \(raised) second \(second) finished \(finished) back \(String(describing: back?.wipeGeneration)) erased \(erased) acked \(acknowledged)")
    }
}

extension PhoneChannelSelftest {
    private static let r2PairingsFile = LinkFile.pairings.rawValue

    @MainActor
    private static func r2GenerationOnDisk(_ world: ChannelWorld) -> Int? {
        guard let data = world.fileBytes(r2PairingsFile), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["wipe"] as? NSNumber)?.intValue
    }

    /// R2 (Codex round 1) on the files: LF5 (the file-only wipe) and LF6
    /// (a host with no phone key, whose wipe is the file-only one).
    @MainActor
    static func hostFileWipeNotKnown(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        func stoppedWorld(_ text: String) async -> ChannelWorld? {
            let world = ChannelWorld(log, group)
            guard await world.startPaired() else { await world.stop(); return nil }
            await world.phones[0].simulator.stop()
            _ = world.service.post(text)
            await world.service.stop()
            return world
        }
        guard let after = await stoppedWorld("LF5 in the log"), let before = await stoppedWorld("LF5 in the log") else {
            log.check("LF5 the worlds started", false)
            return
        }
        after.disk.failNextSaveForTesting(of: r2PairingsFile, .after, thenUnreadable: true)
        let unknown = PhoneLinkService.wipeFiles(disk: after.disk, now: after.clock.now())
        after.disk.setUnreadableForTesting(r2PairingsFile, false)
        let raised = r2GenerationOnDisk(after) == 1
        let again = PhoneLinkService.wipeFiles(disk: after.disk, now: after.clock.now())
        before.disk.failNextSaveForTesting(of: r2PairingsFile, .before, thenUnreadable: true)
        let unknownBefore = PhoneLinkService.wipeFiles(disk: before.disk, now: before.clock.now())
        before.disk.setUnreadableForTesting(r2PairingsFile, false)
        let unchanged = r2GenerationOnDisk(before) == 0
        log.check("LF5 the file-only wipe: when its save of the generation reports a failure and the pairings file cannot be read back, the outcome is not known (not \"failed, nothing changed\"): after it replaced the file the generation is raised on disk; before it, it is not, and the read-back cannot tell the two apart. Read again, a repeat is taken and raises the generation once more (Codex R2)",
                  "\(unknown)" == "notKnown" && raised && "\(again)".hasPrefix("taken") && r2GenerationOnDisk(after) == 2 && "\(unknownBefore)" == "notKnown" && unchanged,
                  "unknown \(unknown) raised \(raised) again \(again) generation \(r2GenerationOnDisk(after) as Any) unknownBefore \(unknownBefore) unchanged \(unchanged)")
        await after.stop()
        await before.stop()

        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("LF6 the world started", false); await world.stop(); return }
        await world.phones[0].simulator.stop()
        await world.service.stop()
        try? world.keys.store.remove()
        await world.restart()
        let noKey = await transportEventually(5) { world.service.snapshot().pause == .noKey }
        world.disk.failNextSaveForTesting(of: r2PairingsFile, .after, thenUnreadable: true)
        let outcome = world.service.wipeForUserData()
        world.disk.setUnreadableForTesting(r2PairingsFile, false)
        log.check("LF6 a host with no phone key and files of a phone link on disk: its wipe is the file-only one, and an outcome that is not known is said as not known (unknown), not as refused with nothing written (Codex R2, the no-key caller)",
                  noKey && outcome == .unknown && r2GenerationOnDisk(world) == 1,
                  "noKey \(noKey) outcome \(outcome) generation \(r2GenerationOnDisk(world) as Any)")
        await world.stop()
    }
}
