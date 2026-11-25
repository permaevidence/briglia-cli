import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Routing groups of `__phone-channel-selftest` (stage S5b, plan §3.4 and
// §15.1): the latest-channel rule over the real `ConversationManager`, a
// simulated phone over a loopback relay, and a recording channel in the
// place of Telegram (nothing is sent to Telegram).
//
// `manager-rule`: the rule itself, read where a destination is chosen.
// `manager-matrix`: every kind of message Briglia sends unasked, per install.
// `manager-replies`: a reply goes where its question came from.
// `manager-latest`: what moves the latest channel, and what does not.
// `manager-startup`: a phone's text and this process's startup.

/// Holds a startup at the selftest hook after `configure()`.
final class RoutingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false

    var hasEntered: Bool { lock.lock(); defer { lock.unlock() }; return entered }
    func release() { lock.lock(); released = true; lock.unlock() }
    func wait() async {
        lock.lock(); entered = true; lock.unlock()
        while true {
            lock.lock(); let done = released; lock.unlock()
            if done { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// What a round of unasked messages put where.
struct RoutingLanded {
    var telegram: [String]
    var phone: [String]

    static let restarted = "✅ Briglia restarted and is back online."

    /// The seven texts of a round, one of each kind and no other.
    static func expected(_ tag: String) -> [String] {
        ["\(tag) notice", "\(tag) alert", "\(tag) update", restarted,
         "✅ Update \(tag) installed — Briglia restarted and is back online.", "\(tag) did not restart",
         "\(tag) reminder answer"].sorted()
    }

    private func all(_ texts: [String], _ tag: String, _ count: Int) -> Bool {
        texts.count == count && texts.sorted() == Self.expected(tag)
    }

    func only(onTelegram tag: String, _ count: Int) -> Bool { phone.isEmpty && all(telegram, tag, count) }
    func only(onPhone tag: String, _ count: Int) -> Bool { telegram.isEmpty && all(phone, tag, count) }
}

extension PhoneManagerLab {
    var telegramAddress: ChannelAddress { MidturnHarness.inboundTelegramOrigin }
    var appChat: ChannelAddress { PhoneLinkService.address }

    /// A recording channel in the place of Telegram, with its paired chat.
    func addTelegram(_ manager: ConversationManager) -> SVRecordingChannel {
        let channel = SVRecordingChannel(kind: .telegram)
        manager.pairedChatId = Int(telegramAddress.chatId)
        manager._svRegisterChannel(channel)
        return channel
    }

    func firstDevice(_ manager: ConversationManager) -> LinkPublicKey? {
        manager.phoneLink?.snapshot().devices.first?.key
    }

    func savedLatest() -> ChannelAddress? {
        Prefs.store.data(forKey: "last_user_channel_address").flatMap { try? JSONDecoder().decode(ChannelAddress.self, from: $0) }
    }

    /// The assistant process ends and a new one starts over the same
    /// files and preferences. The phone stays as it is.
    func restartManager() async -> ConversationManager {
        if let manager {
            _ = await manager._testAwaitIdle(timeout: 10)
            await manager.stopPhoneLink()
        }
        let next = await h.restart()
        manager = next
        return next
    }

    static let unaskedKinds = 7

    /// One of every kind of message Briglia sends unasked that this lab
    /// can make: a notice with no address, an alert of the stores that
    /// retry their own, an update notice, "restarted and back online",
    /// "update installed", "an assistant did not restart", and the reply of a turn nobody asked
    /// for (a reminder). Returns what reached Telegram and the phone.
    func fire(_ manager: ConversationManager, _ tag: String, _ telegram: SVRecordingChannel?) async -> RoutingLanded {
        let phoneBefore = shown.count
        let telegramBefore = telegram?.delivered.count ?? 0
        try? await manager.sendText("\(tag) notice")
        _ = await manager.sendAmbientOnce("\(tag) alert")
        let chosen = manager.updateNoticeDestination()
        _ = await manager.sendNoticeOnce(
            channelKind: chosen.channelKind, chatId: chosen.chatId, channelGeneration: chosen.channelGeneration, text: "\(tag) update")
        await manager.announceRestartCompletion()
        await manager.announceUpgradeCompletion(version: tag)
        await manager.announceMissedRestart("\(tag) did not restart")
        h.server.script([MidturnHarness.chatText("\(tag) reminder answer")])
        manager._testStartTurn(for: h.user("\(tag) a reminder fired"))
        _ = await manager._testAwaitIdle()
        await transportPause(0.6)
        return RoutingLanded(
            telegram: Array((telegram?.delivered ?? []).dropFirst(telegramBefore)), phone: Array(shown.dropFirst(phoneBefore)))
    }

    // MARK: manager-rule

    func routingRule() async {
        await ruleWithoutPhone()
        await ruleWithPhone()
        await ruleFilesNotKnown()
        await ruleSavedValue()
    }

    private func ruleWithoutPhone() async {
        let manager = await fresh()
        func asBefore() -> Bool {
            manager.ambientAddress == (manager.lastUserChannelAddress ?? manager.telegramAddress)
                && manager.replyAddress == manager.ambientAddress
                && manager.formerlyTelegramNoticeAddress == manager.telegramAddress
        }
        let none = asBefore() && manager.ambientAddress == nil
        _ = addTelegram(manager)
        let fallback = asBefore() && manager.ambientAddress == telegramAddress
        manager.noteUserActivity(on: telegramAddress)
        let latest = asBefore() && manager.ambientAddress == telegramAddress
        log.check("RA1 control, no phone link: the destination is the latest channel or else Telegram, exactly the expression it always was, and the notices that were Telegram's go to Telegram",
                  manager.phoneLink == nil && none && fallback && latest, "none \(none) fallback \(fallback) latest \(latest)")
        log.check("RA2 with no Telegram and no phone, `init` does not start polling by itself (the precondition it reads is Telegram's, as before)",
                  { manager.pairedChatId = nil; return !manager.hasRequiredPollingConfiguration() }())
    }

    private func ruleWithPhone() async {
        let manager = await fresh()
        guard await pair(manager) != nil, let device = firstDevice(manager) else { log.check("RA3 a phone paired", false); return }
        manager._svSetLastUserAddress(nil)
        log.check("RA3 only the app paired and nothing used yet: the app chat is the destination; `init`'s own polling precondition is still Telegram's (the terminal session and the daemon start polling in any case: RS2)",
                  manager.ambientAddress == appChat && manager.phoneReach == .paired && !manager.hasRequiredPollingConfiguration(),
                  "\(manager.ambientAddress as Any) \(manager.phoneReach)")
        _ = addTelegram(manager)
        let other = manager.ambientAddress == telegramAddress
        manager.noteUserActivity(on: appChat)
        let app = manager.ambientAddress == appChat && manager.formerlyTelegramNoticeAddress == appChat
        manager.noteUserActivity(on: telegramAddress)
        let telegram = manager.ambientAddress == telegramAddress && manager.formerlyTelegramNoticeAddress == telegramAddress
        log.check("RA4 both paired: nothing used yet is Telegram, the app after a use of the app, Telegram after a use of Telegram; one destination each time",
                  other && app && telegram, "other \(other) app \(app) telegram \(telegram)")
        manager.noteUserActivity(on: appChat)
        let removed = manager.phoneLink?.unpair(device) == .taken
        log.check("RA5 the latest channel is the app and its last phone is removed: the destination is Telegram at the next read, though the saved value still names the app",
                  removed && manager.phoneReach == PhoneLinkService.Reach.none && manager.ambientAddress == telegramAddress
                    && manager.lastUserChannelAddress == appChat, "\(manager.ambientAddress as Any) reach \(manager.phoneReach)")
        await manager.updateTelegramChannelRegistration()
        log.check("RA6 then Telegram is removed as well: no destination, and no email turn would start (no messaging channel)",
                  manager.ambientAddress == nil && manager.replyAddress == nil
                    && ConversationManager.emailDeliveryRoute(
                        isRestoringMind: false, providerActive: true, hasReplyChannel: manager.replyAddress != nil, emailCount: 1,
                        turnActive: false) == .nothingToDeliver)
    }

    private func ruleFilesNotKnown() async {
        let manager = await fresh()
        guard await pair(manager) != nil, let disk = manager.phoneLink?.diskForTesting else { log.check("RA7 a phone paired", false); return }
        let before = shown.count
        disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .before, thenUnreadable: true)
        try? await manager.sendText("RA7 kept while the files are not known")
        let unknown = manager.phoneReach == .notKnown
        let alone = manager.ambientAddress == appChat
        let telegram = addTelegram(manager)
        let both = manager.ambientAddress == telegramAddress
        try? await manager.sendText("RA8 while the phone link's files are not known")
        log.check("RA7 the phone link's files are not known and the app is the only channel: the app chat stays the destination (the text is kept for it)",
                  unknown && alone && (manager.phoneLink?.snapshot().heldSends ?? 0) + (manager.phoneLink?.snapshot().undetermined == true ? 1 : 0) == 1,
                  "reach \(manager.phoneReach) held \(manager.phoneLink?.snapshot().heldSends ?? -1)")
        log.check("RA8 the same with Telegram paired: Telegram is the destination while the files are not known, and nothing more is kept for the app",
                  both && telegram.delivered == ["RA8 while the phone link's files are not known"]
                    && (manager.phoneLink?.snapshot().heldSends ?? 0) + (manager.phoneLink?.snapshot().undetermined == true ? 1 : 0) == 1,
                  "\(telegram.delivered)")
        disk.setUnreadableForTesting(LinkFile.outbox.rawValue, false)
        let back = await transportEventually { manager.phoneReach == .paired && self.shown.count == before + 1 }
        log.check("RA9 the files are known again: the app chat is the destination again, and the kept text reached the phone once",
                  back && manager.ambientAddress == appChat && shown.last == "RA7 kept while the files are not known", "\(shown.suffix(2))")
    }

    private func ruleSavedValue() async {
        let manager = await fresh()
        manager.noteUserActivity(on: appChat)
        let saved = savedLatest() == appChat
        let next = await restartManager()
        let telegram = addTelegram(next)
        try? await next.sendText("RA10 a notice after the restart")
        let chosen = next.updateNoticeDestination()
        log.check("RA10 a saved latest channel that names the app chat, read by a process with no phone link: adopted as saved and never used; the notice and the update notice go to Telegram",
                  saved && next.phoneLink == nil && next.lastUserChannelAddress == appChat && next.ambientAddress == telegramAddress
                    && telegram.delivered == ["RA10 a notice after the restart"] && chosen.channelKind == ChannelKind.telegram.rawValue,
                  "saved \(saved) \(telegram.delivered) \(chosen.channelKind as Any)")
        next._svSetLastUserAddress(nil)
        Prefs.store.removeObject(forKey: "last_user_channel_address")
    }

    // MARK: manager-matrix

    func routingMatrix() async {
        let manager = await fresh()
        guard await pair(manager) != nil else { log.check("RM1 a phone paired", false); return }
        let all = Self.unaskedKinds
        let alone = await fire(manager, "RM1", nil)
        log.check("RM1 only the app paired: every kind of unasked message goes to the phone", alone.only(onPhone: "RM1", all), "\(alone)")

        let telegram = addTelegram(manager)
        let appLatest = await fire(manager, "RM2", telegram)
        log.check("RM2 both paired, the app used last: every kind goes to the phone and none to Telegram", appLatest.only(onPhone: "RM2", all), "\(appLatest)")

        manager.noteUserActivity(on: telegramAddress)
        let counter = self.counter(manager)
        let telegramLatest = await fire(manager, "RM3", telegram)
        log.check("RM3 both paired, Telegram used last: every kind goes to Telegram, and nothing is written for the phone (the outgoing log's counter stands)",
                  telegramLatest.only(onTelegram: "RM3", all) && self.counter(manager) == counter, "\(telegramLatest) counter \(counter)→\(self.counter(manager))")

        manager.noteUserActivity(on: appChat)
        h.server.script([MidturnHarness.chatText("RM4 the terminal's answer")])
        manager._testStartTurn(for: terminal("RM4 typed in the terminal"))
        _ = await manager._testAwaitIdle()
        let afterTerminal = await fire(manager, "RM4", telegram)
        log.check("RM4 typing in the terminal in between moves nothing: the app is still the destination, and the terminal's own reply went to neither",
                  afterTerminal.only(onPhone: "RM4", all) && !shown.contains("RM4 the terminal's answer")
                    && !telegram.delivered.contains("RM4 the terminal's answer"), "\(afterTerminal)")
        await matrixRestartAndRemoval()
    }

    private func matrixRestartAndRemoval() async {
        let all = Self.unaskedKinds
        let next = await restartManager()
        let telegram = addTelegram(next)
        let reached = await transportEventually { next.phoneReach == .paired }
        let afterRestart = await fire(next, "RM5", telegram)
        log.check("RM5 a restart in between: the saved latest channel is the app, the phone link was recovered before it was read, and every kind goes to the phone",
                  reached && afterRestart.only(onPhone: "RM5", all), "\(afterRestart)")

        guard let device = firstDevice(next), next.phoneLink?.unpair(device) == .taken else { log.check("RM6 the phone removed", false); return }
        await transportPause(0.3)
        let afterRemoval = await fire(next, "RM6", telegram)
        log.check("RM6 the latest channel just lost its last phone: every kind goes to Telegram, none is swallowed by the app chat",
                  afterRemoval.only(onTelegram: "RM6", all) && (next.phoneLink?.snapshot().refusedSends ?? -1) == 0, "\(afterRemoval)")
    }

    func routingNotices() async {
        let manager = await fresh()
        guard await pair(manager) != nil, let device = firstDevice(manager) else { log.check("RN1 a phone paired", false); return }
        let telegram = addTelegram(manager)
        manager.noteDurabilityStallBegan()
        let onPhone = await transportEventually { self.shown.contains(ConversationManager.durabilityStallEntryText) }
        manager.noteUserActivity(on: telegramAddress)
        manager.noteDurabilityStallBegan()
        let onTelegram = await transportEventually { telegram.delivered.contains(ConversationManager.durabilityStallEntryText) }
        log.check("RN1 the disk-full pause notice follows the latest channel when a phone link exists: the app, then Telegram after a use of Telegram",
                  onPhone && onTelegram && shown.filter { $0 == ConversationManager.durabilityStallEntryText }.count == 1, "\(shown) \(telegram.delivered)")

        manager.noteUserActivity(on: appChat)
        let chosen = manager.updateNoticeDestination()
        let series = manager.makeNoticeSeries(target: .wire(appChat), awaitingCapture: false)
        let generation = NoticeChannelGenerations.current(.phone)
        let before = (shown.count, telegram.delivered.count)
        let removed = manager.phoneLink?.unpair(device) == .taken
        let outcome = await manager.sendNoticeOnce(
            channelKind: chosen.channelKind, chatId: chosen.chatId, channelGeneration: chosen.channelGeneration, text: "RN2 chosen before the removal")
        await transportPause(0.4)
        var dropped = false
        if case .dropped = outcome { dropped = true }
        log.check("RN2 a notice whose destination was chosen as the app chat before its phone was removed is dropped, not handed to the app chat as it is now nor to Telegram; the channel generation moved and an open series for the app chat is closed",
                  removed && chosen.channelKind == ChannelKind.phone.rawValue && dropped && NoticeChannelGenerations.current(.phone) != generation
                    && series?.isClosed == true && (shown.count, telegram.delivered.count) == before
                    && (manager.phoneLink?.snapshot().refusedSends ?? -1) == 0, "dropped \(dropped) closed \(series?.isClosed as Any)")
        log.check("RN3 the next choice is Telegram", manager.updateNoticeDestination().channelKind == ChannelKind.telegram.rawValue)
    }

    // MARK: manager-replies

    func routingReplies() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RR1 a phone paired", false); return }
        let telegram = addTelegram(manager)
        h.server.script([MidturnHarness.chatText("RR1 the answer to Telegram")])
        _ = await manager.acceptInbound(InboundItem(content: "RR1 asked on Telegram", origin: telegramAddress), via: InboundTransportLog().transport())
        _ = await manager._testAwaitIdle()
        await transportPause(0.4)
        log.check("RR1 the app is the latest channel and a question comes from Telegram: its reply goes to Telegram and not to the phone",
                  manager.ambientAddress == appChat && telegram.delivered == ["RR1 the answer to Telegram"] && shown.isEmpty, "\(telegram.delivered) \(shown)")

        manager.noteUserActivity(on: telegramAddress)
        h.server.script([MidturnHarness.chatText("RR2 the answer to the phone")])
        _ = try? await phone.simulator.say("RR2 asked in the app")
        let answered = await transportEventually { self.shown == ["RR2 the answer to the phone"] }
        _ = await manager._testAwaitIdle()
        log.check("RR2 Telegram is the latest channel and a question comes from the phone: its reply goes to the phone and not to Telegram, and the app is the latest channel from then on",
                  answered && telegram.delivered.count == 1 && manager.lastUserChannelAddress == appChat && savedLatest() == appChat,
                  "\(shown) \(telegram.delivered)")
        await repliesAmbientMidTurn(manager, telegram)
        await repliesPhoneRemovedMidTurn(manager, phone, telegram)
    }

    /// A turn nobody asked for sends a mid-turn text after the latest
    /// channel changed while it ran.
    private func repliesAmbientMidTurn(_ manager: ConversationManager, _ telegram: SVRecordingChannel) async {
        manager.noteUserActivity(on: telegramAddress)
        let before = telegram.delivered.count
        h.server.script([
            MidturnHarness.chatTools([(id: "rr3a", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatTools([(id: "rr3b", name: "mid_turn_message_user", args: ["text": "RR3 progress of the reminder"])]),
            MidturnHarness.chatText("RR3 the reminder's answer"),
        ])
        manager._testStartTurn(for: h.user("RR3 a reminder fired"))
        guard await h.waitForRunningJob() != nil else { log.check("RR3 the job started", false); return }
        manager.noteUserActivity(on: appChat)
        _ = await manager._testAwaitIdle()
        let landed = await transportEventually { self.shown.suffix(2) == ["RR3 progress of the reminder", "RR3 the reminder's answer"] }
        log.check("RR3 a turn nobody asked for began while Telegram was the latest channel; the app was used while it ran: its mid-turn text and its reply go to the app, read when each is sent",
                  landed && telegram.delivered.count == before, "\(shown.suffix(2)) \(telegram.delivered.dropFirst(before))")
    }

    /// The phone that asked is removed while its turn runs.
    private func repliesPhoneRemovedMidTurn(_ manager: ConversationManager, _ phone: TransportPhone, _ telegram: SVRecordingChannel) async {
        let before = (shown.count, telegram.delivered.count)
        let refusedBefore = manager.phoneLink?.snapshot().refusedSends ?? 0
        h.server.script([
            MidturnHarness.chatTools([(id: "rr4", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatText("RR4 the answer for a phone that left"),
        ])
        _ = try? await phone.simulator.say("RR4 asked in the app, then the phone is removed")
        guard await h.waitForRunningJob() != nil, let device = firstDevice(manager) else { log.check("RR4 the job started", false); return }
        let removed = manager.phoneLink?.unpair(device) == .taken
        _ = await manager._testAwaitIdle()
        await transportPause(0.5)
        log.check("RR4 the phone that asked is removed while its turn runs: the reply is in history, is sent to no other channel, reaches no phone, is parked nowhere and kept nowhere; the phone link refuses it and says so (no phone), it does not take it",
                  removed && (shown.count, telegram.delivered.count) == before
                    && manager._testMessages.contains { $0.content == "RR4 the answer for a phone that left" }
                    && manager.parkedOutbound.isEmpty && (manager.phoneLink?.snapshot().heldSends ?? -1) == 0
                    && (manager.phoneLink?.snapshot().refusedSends ?? -1) == refusedBefore + 1,
                  "\(shown.count) \(telegram.delivered.count) held \(manager.phoneLink?.snapshot().heldSends ?? -1) refused \(manager.phoneLink?.snapshot().refusedSends ?? -1)")
    }

    // MARK: manager-latest

    func routingLatest() async {
        let manager = await fresh()
        let none = manager.lastUserChannelAddress == nil && savedLatest() == nil
        guard await pair(manager) != nil else { log.check("RL1 a phone paired", false); return }
        log.check("RL1 pairing counts as use: the app chat is the latest channel, in memory and saved, from the pairing on",
                  none && manager.lastUserChannelAddress == appChat && savedLatest() == appChat, "\(manager.lastUserChannelAddress as Any)")

        manager.noteUserActivity(on: telegramAddress)
        let id = UUID().uuidString
        h.server.script([MidturnHarness.chatText("RL2 answer")])
        let first = await manager.savePhoneCarrier(id: id, text: "RL2 taken once")
        let moved = manager.lastUserChannelAddress == appChat && savedLatest() == appChat
        _ = await manager._testAwaitIdle()
        manager.noteUserActivity(on: telegramAddress)
        let again = await manager.savePhoneCarrier(id: id, text: "RL2 taken once")
        log.check("RL2 a text the assistant took moves the latest channel to the app; the same text sent again (already stored) moves nothing",
                  first == .saved(.message) && moved && again == .saved(.message) && manager.lastUserChannelAddress == telegramAddress
                    && savedLatest() == telegramAddress, "first \(first) again \(again)")

        ConversationManager.historyWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) }
        let refused = await manager.savePhoneCarrier(id: UUID().uuidString, text: "RL3 not saved")
        ConversationManager.historyWriteFaultForTesting = nil
        manager.admissionPaused = true
        let paused = await manager.savePhoneCarrier(id: UUID().uuidString, text: "RL3 not taken")
        manager.admissionPaused = false
        log.check("RL3 a text that was not taken (its save failed; admission paused) moves nothing",
                  refused == .notSaved && paused == .uncertain && manager.lastUserChannelAddress == telegramAddress, "\(refused) \(paused)")

        // (S10) The plain carrier path keeps its own guard for a memory
        // replacement: the phone's text normally reaches it after the same
        // guard in the file-aware path, so only a direct call shows it.
        let restoringText = "RL7 not taken during a replacement"
        manager.isRestoringMind = true
        let restoring = await manager.savePhoneCarrier(id: UUID().uuidString, text: restoringText)
        manager.isRestoringMind = false
        log.check("RL7 a text handed to the plain carrier path during a memory replacement is not taken (`uncertain`): nothing stored, the latest channel unchanged",
                  restoring == .uncertain && manager.lastUserChannelAddress == telegramAddress
                    && !manager._testMessages.contains { $0.content == restoringText }, "\(restoring)")

        manager._testSetActiveRunPlaceholder(true)
        let queued = await manager.savePhoneCarrier(id: UUID().uuidString, text: "RL4 joins a running turn")
        let counted = manager.lastUserChannelAddress == appChat
        manager._testSetActiveRunPlaceholder(false)
        manager._testPersistQueue([])
        log.check("RL4 a text that joins a running turn counts as use", queued == .saved(.queued) && counted, "\(queued)")
        await latestTerminal(manager)
    }

    private func latestTerminal(_ manager: ConversationManager) async {
        manager.noteUserActivity(on: telegramAddress)
        manager._testSetPolling(true)
        h.server.script([MidturnHarness.chatText("RL5 the terminal's answer")])
        let outcome = await manager.sendFromApp(text: "RL5 typed in the terminal", attachments: [])
        _ = await manager._testAwaitIdle()
        manager._testSetPolling(false)
        var accepted = false
        if case .accepted = outcome { accepted = true }
        log.check("RL5 the terminal never counts: after a message typed there the latest channel is what it was",
                  accepted && manager.lastUserChannelAddress == telegramAddress && savedLatest() == telegramAddress, "\(outcome)")
    }

    // MARK: manager-startup

    func routingStartup() async {
        let first = await fresh()
        guard let phone = await pair(first) else { log.check("RS1 a phone paired", false); return }
        ConversationManager.phoneIntakeIgnoresStartupForTesting = false
        let gate = RoutingGate()
        ConversationManager.startupAfterConfigureForTesting = { await gate.wait() }
        defer {
            ConversationManager.startupAfterConfigureForTesting = nil
            ConversationManager.phoneIntakeIgnoresStartupForTesting = true
        }
        let next = await restartManager()
        let start = Task { @MainActor in await next.startPolling() }
        let held = await transportEventually { gate.hasEntered }
        let requestsBefore = requests
        _ = try? await phone.simulator.say("RS1 sent while the assistant starts")
        let waits = await transportEventually { (next.phoneLink?.snapshot().waiting ?? 0) == 1 }
        await transportPause(0.5)
        log.check("RS1 a phone's text that arrives while the startup has not finished its passes waits in the phone link: no turn, no model request, nothing in history or the queue, and the phone is told at most `in_progress`",
                  held && waits && !next.startupRecoveryDone && !next._testIsActive && requests == requestsBefore && outcomes.allSatisfy { $0 == "in_progress" }
                    && !next._testMessages.contains { $0.content == "RS1 sent while the assistant starts" } && next._testQueue.isEmpty,
                  "held \(held) waits \(waits) outcomes \(outcomes)")
        h.server.script([MidturnHarness.chatText("RS2 answered after the startup")])
        gate.release()
        await start.value
        let answered = await transportEventually { self.shown.last == "RS2 answered after the startup" }
        _ = await next._testAwaitIdle()
        log.check("RS2 the startup ends (the real `startPolling`, with no Telegram): the text is taken then, once, and answered on the phone",
                  answered && next.startupRecoveryDone && next.isPolling && next.error == nil && requests == requestsBefore + 1 && outcomes.last == "message"
                    && outcomes.filter { $0 != "in_progress" } == ["message"]
                    && savedHistory().filter { $0.content == "RS1 sent while the assistant starts" }.count == 1,
                  "answered \(answered) polling \(next.isPolling) error \(next.error ?? "nil") outcomes \(outcomes)")
        next.stopPolling()
    }
}
