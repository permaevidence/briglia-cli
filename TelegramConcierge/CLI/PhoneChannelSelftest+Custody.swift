import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Manager group `manager-custody` of `__phone-channel-selftest` (S5a round
// 2): the queue file of an earlier process before this one took it, and
// every transfer of the queue into history, each composed with a failed
// history save and a restart. A message of a phone and a Telegram message
// side by side; the Telegram-only cases are the controls (as shipped).

extension PhoneManagerLab {
    private func phoneCarrier(_ text: String) -> Message {
        Message(role: .user, content: text, originChannel: PhoneLinkService.address)
    }

    private func telegramMessage(_ text: String) -> Message {
        Message(role: .user, content: text, originChannel: MidturnHarness.inboundTelegramOrigin)
    }

    private var queueURL: URL { StoragePaths.dataRoot.appendingPathComponent("pending_midturn.json") }

    private func writeQueueFile(_ list: [Message]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: queueURL)
    }

    /// The ids in the queue file, in order; nil when there is no file.
    private func queueFileIds() -> [UUID]? {
        guard let data = try? Data(contentsOf: queueURL) else { return nil }
        return (try? JSONDecoder().decode([Message].self, from: data))?.map(\.id)
    }

    private func failHistorySaves(_ on: Bool) {
        ConversationManager.historyWriteFaultForTesting = on ? { throw CocoaError(.fileWriteUnknown) } : nil
    }

    /// A new process over the queue file an earlier one left.
    private func restartOver(_ queue: [Message]) async -> ConversationManager {
        let first = await fresh()
        first._testPersistQueue([])
        writeQueueFile(queue)
        let next = await h.restart()
        manager = next
        return next
    }

    func custody() async {
        await custodyBeforeStartup()
        await custodyComposer()
        await custodyAfterFailedStartup()
        await custodyUnreadable()
        await followUpDrain()
        await legacyDrain()
        await startupRecovery()
    }

    // MARK: R1: the queue an earlier process left

    private func custodyBeforeStartup() async {
        let oldTelegram = telegramMessage("CQ1 queued on Telegram by the earlier process")
        let oldPhone = phoneCarrier("CQ1 queued from the phone by the earlier process")
        let next = await restartOver([oldTelegram, oldPhone])
        let new = UUID()
        let atStart = next.midTurnQueueFileLeadsMemory && next._testQueue.isEmpty
            && next.lookupPhoneCarrier(id: oldPhone.id.uuidString) == .found(.queued)
        // A turn is running; a new text from the phone arrives before the
        // startup pass took the queue file.
        next._testSetActiveRunPlaceholder(true)
        let first = await next.savePhoneCarrier(id: new.uuidString, text: "CQ1 arrives before the startup pass")
        let kept = queueFileIds() == [oldTelegram.id, oldPhone.id] && next._testQueue.isEmpty
            && next.lookupPhoneCarrier(id: oldPhone.id.uuidString) == .found(.queued)
            && next.lookupPhoneCarrier(id: new.uuidString) == .absent
        log.check("CQ1 a phone's text that would write the queue before the startup pass took what an earlier process queued is not stored (`uncertain`): the file still holds the earlier Telegram message and the earlier phone message, and the lookups say what they said",
                  atStart && first == .uncertain && kept, "atStart \(atStart) first \(first) file \(queueFileIds()?.count ?? -1) memory \(next._testQueue.count)")
        // The startup pass takes them; then the same text is accepted.
        next._testSetActiveRunPlaceholder(false)
        h.server.script([MidturnHarness.chatText("CQ2 the recovered turn")])
        next._testStartupPasses()
        _ = await next._testAwaitIdle(timeout: 10)
        let recovered = savedHistory().filter { $0.id == oldTelegram.id || $0.id == oldPhone.id }.count == 2 && queueFileIds() == nil
        next._testSetActiveRunPlaceholder(true)
        let second = await next.savePhoneCarrier(id: new.uuidString, text: "CQ1 arrives before the startup pass")
        let written = queueFileIds() == [new]
        next._testSetActiveRunPlaceholder(false)
        next._testPersistQueue([])
        log.check("CQ2 after the startup pass both earlier messages are in saved history, and the phone's resend is queued",
                  recovered && second == .saved(.queued) && written, "recovered \(recovered) second \(second) written \(written)")
    }

    private func custodyComposer() async {
        // Another writer of the queue: the app's composer.
        let oldPhone = phoneCarrier("CQ3 queued from the phone by the earlier process")
        let next = await restartOver([oldPhone])
        // (No phone link here: no key. A replacement of the stores counts
        // the phone's message that only the queue file holds so far.)
        log.check("CQ14 with no phone link to ask, a replacement of the stores also counts a phone's message in a queue file this process has not taken yet",
                  next.phoneLink == nil && next.midTurnQueueFileLeadsMemory
                    && next.phoneReplacementRefusal() == ConversationManager.phoneNoAuthorityRefusal)
        next._testSetPolling(true)
        next._testSetActiveRunPlaceholder(true)
        let outcome = await next.sendFromApp(text: "CQ3 typed in the terminal before the startup pass", attachments: [])
        var refused = false
        if case .refused = outcome { refused = true }
        let kept = queueFileIds() == [oldPhone.id] && next._testQueue.isEmpty && next.midTurnQueueFileLeadsMemory
        next._testSetActiveRunPlaceholder(false)
        next._testSetPolling(false)
        log.check("CQ3 any write of the queue from memory, here the terminal's, is refused while the file holds a phone's message that memory does not: the file is as it was",
                  refused && kept, "refused \(refused) kept \(kept) file \(queueFileIds()?.count ?? -1)")

        // Control: a queue with Telegram messages only is written as before.
        let oldTelegram = telegramMessage("CQ4 queued on Telegram by the earlier process")
        let control = await restartOver([oldTelegram])
        control._testSetPolling(true)
        control._testSetActiveRunPlaceholder(true)
        let accepted = await control.sendFromApp(text: "CQ4 typed in the terminal before the startup pass", attachments: [])
        var queued = false
        if case .queuedMidTurn = accepted { queued = true }
        let replaced = queueFileIds().map { $0.count == 1 && $0 != [oldTelegram.id] } ?? false
        control._testSetActiveRunPlaceholder(false)
        control._testSetPolling(false)
        control._testPersistQueue([])
        log.check("CQ4 control: with no phone's message in the file the same write goes through exactly as it does in the shipped assistant (accepted, the file written from memory)",
                  queued && replaced, "queued \(queued) replaced \(replaced)")
    }

    private func custodyAfterFailedStartup() async {
        // A startup pass whose history save failed keeps the file; memory
        // has the message in history only, not yet committed.
        let oldTelegram = telegramMessage("CQ5 queued on Telegram by the earlier process")
        let next = await restartOver([oldTelegram])
        failHistorySaves(true)
        next._testSetActiveRunPlaceholder(true)
        next._testStartupPasses()
        let state = !next.midTurnQueueFileLeadsMemory && queueFileIds() == [oldTelegram.id] && next._testQueue.isEmpty
        let new = UUID()
        let first = await next.savePhoneCarrier(id: new.uuidString, text: "CQ5 arrives after the failed startup save")
        let kept = queueFileIds() == [oldTelegram.id]
        failHistorySaves(false)
        _ = next._testSave()
        let second = await next.savePhoneCarrier(id: new.uuidString, text: "CQ5 arrives after the failed startup save")
        let written = queueFileIds() == [new] && savedHistory().contains { $0.id == oldTelegram.id }
        next._testSetActiveRunPlaceholder(false)
        next._testPersistQueue([])
        log.check("CQ5 a queue file that a failed startup save kept is not replaced by a phone's text while its message is not committed in history (`uncertain`); once history is saved the text is queued",
                  state && first == .uncertain && kept && second == .saved(.queued) && written,
                  "state \(state) first \(first) kept \(kept) second \(second) written \(written)")
    }

    private func custodyUnreadable() async {
        // A queue file that cannot be read any more, before this process
        // wrote or recovered it (it could be read at launch).
        let next = await restartOver([])
        let garbage = Data("not a queue".utf8)
        try? garbage.write(to: queueURL)
        next._testSetActiveRunPlaceholder(true)
        let outcome = await next.savePhoneCarrier(id: UUID().uuidString, text: "CQ15 arrives while the queue file cannot be read")
        let kept = (try? Data(contentsOf: queueURL)) == garbage && next._testQueue.isEmpty
        next._testSetActiveRunPlaceholder(false)
        try? FileManager.default.removeItem(at: queueURL)
        log.check("CQ15 a queue file that cannot be read is not written over by a phone's text (`uncertain`); its bytes are as they were",
                  outcome == .uncertain && kept, "\(outcome) kept \(kept)")
    }

    // MARK: R2: the follow-up drain

    private func followUpDrain() async {
        let manager = await fresh()
        let carrier = phoneCarrier("CQ6 queued from the phone")
        manager._testPersistQueue([carrier])
        manager._testSetPolling(true)
        let before = requests
        h.server.script([MidturnHarness.chatText("CQ7 answered")])
        failHistorySaves(true)
        manager.drainQueuedFollowUp()
        let kept = queueFileIds() == [carrier.id] && manager._testQueue.map(\.id) == [carrier.id] && !manager._testIsActive
            && !savedHistory().contains { $0.id == carrier.id }
        // The process ends here: the next one finds the carrier.
        let found = (await h.restart()).lookupPhoneCarrier(id: carrier.id.uuidString)
        await transportPause(0.3)
        log.check("CQ6 the follow-up drain with a phone's message and a history save that fails: the queue file is left as it is, the message is back in the queue in memory, no turn starts; a process that starts then finds the carrier",
                  kept && found == .found(.queued) && requests == before, "kept \(kept) found \(found) requests \(requests - before)")
        failHistorySaves(false)
        manager.drainQueuedFollowUp()
        _ = await h.waitUntil(timeout: 15) { self.requests > before }
        _ = await manager._testAwaitIdle()
        log.check("CQ7 history can be saved again: the next drain puts the message into saved history once, removes the queue file and starts its turn",
                  savedHistory().filter { $0.id == carrier.id }.count == 1 && queueFileIds() == nil && requests == before + 1,
                  "copies \(savedHistory().filter { $0.id == carrier.id }.count) requests \(requests - before)")

        // Control: a Telegram-only batch, as shipped.
        let telegram = telegramMessage("CQ8 queued on Telegram")
        manager._testPersistQueue([telegram])
        let earlier = requests
        h.server.script([MidturnHarness.chatText("CQ8 answered")])
        failHistorySaves(true)
        manager.drainQueuedFollowUp()
        let asShipped = queueFileIds() == nil && manager._testQueue.isEmpty && manager._testIsActive
        failHistorySaves(false)
        _ = await h.waitUntil(timeout: 15) { self.requests > earlier }
        _ = await manager._testAwaitIdle()
        manager._testSetPolling(false)
        log.check("CQ8 control: a batch with Telegram messages only behaves exactly as in the shipped assistant on the same failure (the queue file is removed and the turn starts)",
                  asShipped, "asShipped \(asShipped)")
    }

    // MARK: R2: the legacy mid-turn drain

    private func legacyDrain() async {
        MidTurnDelivery.overrideForTesting = false
        defer { MidTurnDelivery.overrideForTesting = nil }
        let manager = await fresh()
        let carrier = phoneCarrier("CQ9 queued from the phone")
        manager._testPersistQueue([carrier])
        var results = [ToolResultMessage(toolCallId: "cq9", content: "tool output")]
        failHistorySaves(true)
        manager.deliverMidTurnMessages(into: &results)
        let kept = queueFileIds() == [carrier.id] && manager._testQueue.map(\.id) == [carrier.id] && results[0].content == "tool output"
        failHistorySaves(false)
        manager.deliverMidTurnMessages(into: &results)
        let delivered = queueFileIds() == nil && results[0].content.contains("CQ9 queued from the phone")
            && savedHistory().filter { $0.id == carrier.id }.count == 1
        log.check("CQ9 the legacy mid-turn drain (the rollback flag) with a phone's message and a history save that fails: nothing is delivered and the message stays queued, in memory and in the file; when history can be saved it is delivered once",
                  kept && delivered, "kept \(kept) delivered \(delivered)")

        let telegram = telegramMessage("CQ10 queued on Telegram")
        manager._testPersistQueue([telegram])
        var control = [ToolResultMessage(toolCallId: "cq10", content: "tool output")]
        failHistorySaves(true)
        manager.deliverMidTurnMessages(into: &control)
        let asShipped = queueFileIds() == nil && manager._testQueue.isEmpty && control[0].content.contains("CQ10 queued on Telegram")
        failHistorySaves(false)
        _ = manager._testSave()
        log.check("CQ10 control: a batch with Telegram messages only is delivered on the same failure exactly as in the shipped assistant",
                  asShipped, "asShipped \(asShipped)")
    }

    // MARK: R2's sibling: the startup pass

    private func startupRecovery() async {
        let carrier = phoneCarrier("CQ11 queued from the phone by the earlier process")
        let next = await restartOver([carrier])
        let before = requests
        h.server.script([MidturnHarness.chatText("CQ12 answered")])
        failHistorySaves(true)
        next._testStartupPasses()
        let kept = queueFileIds() == [carrier.id] && next._testQueue.map(\.id) == [carrier.id] && !next._testIsActive
        // A later write of the queue from memory keeps it.
        next._testSetActiveRunPlaceholder(true)
        _ = await next.acceptInbound(
            InboundItem(content: "CQ11 a Telegram message during a turn", origin: MidturnHarness.inboundTelegramOrigin),
            via: InboundTransportLog().transport())
        next._testSetActiveRunPlaceholder(false)
        let stillThere = queueFileIds()?.first == carrier.id && queueFileIds()?.count == 2
        await transportPause(0.3)
        log.check("CQ11 the startup pass with a phone's message and a history save that fails: no turn starts on it, the file is kept and the message is in the queue in memory, so a later write of the queue keeps it",
                  kept && stillThere && requests == before, "kept \(kept) stillThere \(stillThere) requests \(requests - before)")
        failHistorySaves(false)
        next._testSetPolling(true)
        next.drainQueuedFollowUp()
        _ = await h.waitUntil(timeout: 15) { self.requests > before }
        _ = await next._testAwaitIdle()
        next._testSetPolling(false)
        log.check("CQ12 history can be saved again: the next drain delivers it, once",
                  savedHistory().filter { $0.id == carrier.id }.count == 1 && queueFileIds() == nil,
                  "copies \(savedHistory().filter { $0.id == carrier.id }.count)")

        let telegram = telegramMessage("CQ13 queued on Telegram by the earlier process")
        let control = await restartOver([telegram])
        let earlier = requests
        h.server.script([MidturnHarness.chatText("CQ13 answered")])
        failHistorySaves(true)
        control._testStartupPasses()
        let asShipped = control._testIsActive && queueFileIds() == [telegram.id] && control._testQueue.isEmpty
        failHistorySaves(false)
        _ = await h.waitUntil(timeout: 15) { self.requests > earlier }
        _ = await control._testAwaitIdle()
        _ = control._testSave()
        control._testPersistQueue([])
        log.check("CQ13 control: a queue with Telegram messages only is recovered on the same failure exactly as in the shipped assistant (the file is kept and the turn starts)",
                  asShipped, "asShipped \(asShipped)")
    }
}
