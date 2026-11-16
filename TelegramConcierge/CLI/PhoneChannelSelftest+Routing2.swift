import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// More routing groups of `__phone-channel-selftest` (stage S5b, the second
// session's review), over the real `ConversationManager`, a simulated phone
// on a loopback relay and a recording channel in the place of Telegram.
//
// `manager-command`: the answers to something that came from Telegram go to
//   Telegram for as long as it is handled, whatever became the latest
//   channel meanwhile.
// `manager-triggers`: the real triggers of unasked turns (a reminder, a
//   watcher fire, a finished background job, a new email).
// `manager-twophones`: the rule with two phones, one removed mid-way.

/// A task made inside a closure, read outside it.
@MainActor
final class RoutingTaskBox {
    var task: Task<Void, Never>?
    var flag = false
}

extension PhoneManagerLab {
    func shownBy(_ phone: TransportPhone) -> [String] { phone.reports.shown.map(\.text) }

    func deviceOf(_ phone: TransportPhone) async -> LinkPublicKey? {
        guard let hex = await phone.simulator.snapshot().device else { return nil }
        return try? LinkPublicKey(hex: hex)
    }

    static let cacheStatsFallback = "Cache statistics unavailable"

    // MARK: manager-command

    func routingCommand() async {
        let manager = await fresh()
        guard await pair(manager) != nil else { log.check("RC1 a phone paired", false); return }
        let telegram = addTelegram(manager)
        await commandInline(manager, telegram)
        await commandSettings(manager, telegram)
        await commandScopeEnds(manager, telegram)
        await commandWithoutPhone()
    }

    /// A command handled inside `processUpdate`: its first answer is in
    /// flight to Telegram (held there; that text then fails at every
    /// attempt and is parked) when the app is used; its second answer is
    /// chosen after that. (`/cachestats` answers a second time when its
    /// first answer could not be sent.)
    private func commandInline(_ manager: ConversationManager, _ telegram: SVRecordingChannel) async {
        let phoneBefore = shown.count
        let call = telegram.callCount + 1
        telegram.hold(call: call)
        telegram.failTexts(withPrefix: "No Responses cache statistics")
        let handling = Task { @MainActor in
            await manager._testProcessPolledUpdate(MidturnHarness.tgUpdate(9101, ["text": "/cachestats"]))
        }
        let began = await transportEventually { telegram.hasStarted(call: call) }
        manager.noteUserActivity(on: appChat)
        telegram.release(call: call)
        await handling.value
        await transportPause(0.4)
        let second = telegram.delivered.contains { $0.hasPrefix(Self.cacheStatsFallback) }
        log.check("RC1 the app is used while a Telegram command is answering (its first answer in flight): the rest of the command's answers go to Telegram, none to the phone; afterwards the app is the latest channel",
                  began && second && shown.count == phoneBefore && manager.ambientAddress == appChat && ConversationManager.telegramReplyScope == nil
                    && manager.parkedOutbound.count == 1,
                  "began \(began) telegram \(telegram.delivered.suffix(2)) phone \(shown.dropFirst(phoneBefore))")
    }

    /// A settings command: its body runs in the settings writer's task,
    /// after the handler returned, when the commit token is free.
    private func commandSettings(_ manager: ConversationManager, _ telegram: SVRecordingChannel) async {
        let gate = manager.settingsWriter.gate
        guard let token = await gate.acquire() else { log.check("RC2 the settings token", false); return }
        let before = (shown.count, telegram.delivered.count)
        await manager._testProcessPolledUpdate(MidturnHarness.tgUpdate(9102, ["text": "/freesearch off"]))
        let waiting = telegram.delivered.count == before.1
        manager.noteUserActivity(on: appChat)
        gate.release(token)
        let answered = await transportEventually { telegram.delivered.count > before.1 }
        await transportPause(0.4)
        log.check("RC2 a Telegram settings command waits for the settings token after its handler returned; the app is used meanwhile: its answer goes to Telegram and not to the phone",
                  waiting && answered && shown.count == before.0, "waiting \(waiting) telegram \(telegram.delivered.dropFirst(before.1)) phone \(shown.dropFirst(before.0))")
    }

    /// The scope ends with the handler: a task that outlives it follows
    /// the rule again.
    private func commandScopeEnds(_ manager: ConversationManager, _ telegram: SVRecordingChannel) async {
        let gate = RoutingGate()
        let box = RoutingTaskBox()
        let telegramBefore = telegram.delivered.count
        manager.noteUserActivity(on: telegramAddress)
        await manager.inTelegramReplyScope {
            box.task = Task { @MainActor in
                await gate.wait()
                try? await manager.sendText("RC3 sent by a task that outlived its handler")
            }
            manager.noteUserActivity(on: self.appChat)
            try? await manager.sendText("RC3 an answer inside the handler")
        }
        let inside = telegram.delivered.last == "RC3 an answer inside the handler"
        gate.release()
        await box.task?.value
        let outside = await transportEventually { self.shown.last == "RC3 sent by a task that outlived its handler" }
        log.check("RC3 inside the handler an answer goes to Telegram though the app became the latest channel; a task that outlives the handler follows the rule again (the app), as a task that outlives the terminal's capture does",
                  inside && outside && telegram.delivered.count == telegramBefore + 1, "inside \(inside) outside \(outside)")

        // Telegram is removed while a handler runs: the scope names no
        // saved address, so the answer follows the rule.
        let phoneBefore = shown.count
        await manager.inTelegramReplyScope {
            manager._svUnregisterChannel(.telegram)
            manager.pairedChatId = nil
            try? await manager.sendText("RC5 an answer after Telegram was removed")
        }
        let followed = await transportEventually { self.shown.count == phoneBefore + 1 && self.shown.last == "RC5 an answer after Telegram was removed" }
        manager.pairedChatId = Int(telegramAddress.chatId)
        manager._svRegisterChannel(telegram)
        log.check("RC5 (control) Telegram is removed while its update is handled: the scope holds no saved address, and the answer follows the rule (the app) instead of going to a chat that is gone",
                  followed && telegram.delivered.count == telegramBefore + 1, "\(shown.dropFirst(phoneBefore))")
    }

    /// Control: with no phone link nothing is set.
    private func commandWithoutPhone() async {
        let manager = await fresh()
        let telegram = addTelegram(manager)
        let box = RoutingTaskBox()
        await manager.inTelegramReplyScope { box.flag = ConversationManager.telegramReplyScope != nil }
        await manager._testProcessPolledUpdate(MidturnHarness.tgUpdate(9104, ["text": "/cachestats"]))
        log.check("RC4 control, no phone link: handling a Telegram update sets no reply scope, and the command's answer goes to Telegram as it always did",
                  manager.phoneLink == nil && !box.flag && telegram.delivered.count == 1 && manager.replyAddress == telegramAddress,
                  "set \(box.flag) delivered \(telegram.delivered.count)")
    }

    // MARK: manager-triggers

    func routingTriggers() async {
        let manager = await fresh()
        guard await pair(manager) != nil else { log.check("RT1 a phone paired", false); return }
        let telegram = addTelegram(manager)
        let toPhone = await realTriggers(manager, "RT1", telegram)
        log.check("RT1 both paired, the app used last: a real reminder (its announcement and its reply), a watcher fire, a finished background job and a new email each start their turn, and each reply goes to the phone and not to Telegram",
                  toPhone.telegram.isEmpty && Self.fourAnswers(toPhone.phone, "RT1"), "\(toPhone)")
        manager.noteUserActivity(on: telegramAddress)
        let counter = self.counter(manager)
        let toTelegram = await realTriggers(manager, "RT2", telegram)
        log.check("RT2 Telegram used last: the same four go to Telegram, and nothing is written for the phone (the outgoing log's counter stands)",
                  toTelegram.phone.isEmpty && Self.fourAnswers(toTelegram.telegram, "RT2") && self.counter(manager) == counter, "\(toTelegram)")
    }

    static func fourAnswers(_ texts: [String], _ tag: String) -> Bool {
        texts == ["⏰ Reminder triggered!"] + ["reminder", "watcher", "job", "email"].map { "\(tag) \($0) answer" }
    }

    /// The four triggers the plan row names, each through the function the
    /// product calls for it. Returns what reached Telegram and the phone.
    private func realTriggers(_ manager: ConversationManager, _ tag: String, _ telegram: SVRecordingChannel) async -> RoutingLanded {
        let before = (shown.count, telegram.delivered.count)
        h.server.script([MidturnHarness.chatText("\(tag) reminder answer")])
        let reminder = await ReminderService.shared.addReminder(triggerDate: Date().addingTimeInterval(-60), prompt: "\(tag) a real reminder")
        await manager._testCheckDueReminders()
        _ = await manager._testAwaitIdle()
        _ = await ReminderService.shared.deleteReminder(id: reminder.id)

        h.server.script([MidturnHarness.chatText("\(tag) watcher answer")])
        _ = FireOutbox.persist(FireRecord(watcherId: nil, source: .harness, content: "[\(tag) a watcher fired]"))
        await manager._testCheckDueReminders()
        _ = await manager._testAwaitIdle()

        h.server.script([MidturnHarness.chatText("\(tag) job answer")])
        await SubagentBackgroundRegistry.shared._testEnqueueCompletion(MidturnHarness.subagentCompletion("\(tag)_job"))
        await manager._testSubagentDrainOnly()
        _ = await manager._testAwaitIdle()

        h.server.script([MidturnHarness.chatText("\(tag) email answer")])
        // (An email turn starts only with a mail provider selected.)
        EmailCalendarProvider.storedOverrideForTesting = { EmailCalendarProvider.agentmail.rawValue }
        let email = UnreadEmail(id: "\(tag)-m1", threadId: nil, from: "a@example.com", subject: "s", date: "d", snippet: "")
        _ = await manager._testProcessEmails([email])
        EmailCalendarProvider.storedOverrideForTesting = nil
        _ = await manager._testAwaitIdle()
        await transportPause(0.6)
        return RoutingLanded(telegram: Array(telegram.delivered.dropFirst(before.1)), phone: Array(shown.dropFirst(before.0)))
    }

    // MARK: manager-twophones

    func routingTwoPhones() async {
        let manager = await fresh()
        guard let first = await pair(manager), let second = await pair(manager) else { log.check("RP1 two phones paired", false); return }
        await twoPhones(manager, first: first, second: second)
        await first.simulator.stop()
        await second.simulator.stop()
    }

    private func twoPhones(_ manager: ConversationManager, first: TransportPhone, second: TransportPhone) async {
        guard let firstDevice = await deviceOf(first), let secondDevice = await deviceOf(second) else {
            log.check("RP1 the two phones' keys", false); return
        }
        let telegram = addTelegram(manager)
        try? await manager.sendText("RP1 unasked, for the app chat")
        let both = await transportEventually { self.shownBy(first) == ["RP1 unasked, for the app chat"] && self.shownBy(second) == ["RP1 unasked, for the app chat"] }
        log.check("RP1 two phones paired and the app the latest channel: an unasked text goes to both phones, once each, and not to Telegram",
                  both && telegram.delivered.isEmpty, "\(shownBy(first)) \(shownBy(second)) \(telegram.delivered)")

        let chosen = manager.updateNoticeDestination()
        let removed = manager.phoneLink?.unpair(firstDevice) == .taken
        let outcome = await manager.sendNoticeOnce(
            channelKind: chosen.channelKind, chatId: chosen.chatId, channelGeneration: chosen.channelGeneration, text: "RP2 chosen for two phones")
        try? await manager.sendText("RP2 unasked, after one phone left")
        let one = await transportEventually { self.shownBy(second).last == "RP2 unasked, after one phone left" }
        await transportPause(0.4)
        var dropped = false
        if case .dropped = outcome { dropped = true }
        log.check("RP2 one of the two is removed: a notice chosen for both is dropped (not handed to the one that stays, nor to Telegram); the app chat still stands, and the next unasked text goes to the phone that stays only",
                  removed && dropped && one && manager.ambientAddress == appChat && shownBy(second).count == 2 && shownBy(first).count == 1
                    && telegram.delivered.isEmpty, "dropped \(dropped) \(shownBy(first)) \(shownBy(second)) \(telegram.delivered)")
        await twoPhonesReply(manager, first: first, second: second, secondDevice: secondDevice, telegram)
    }

    /// A question from a phone that is removed while its turn runs, with
    /// another phone still paired; then the last phone goes.
    private func twoPhonesReply(_ manager: ConversationManager, first: TransportPhone, second: TransportPhone,
                                secondDevice: LinkPublicKey, _ telegram: SVRecordingChannel) async {
        guard let third = await pair(manager) else { log.check("RP3 another phone paired", false); return }
        h.server.script([
            MidturnHarness.chatTools([(id: "rp3", name: "bash", args: ["command": "sleep 2", "wait_seconds": 60])]),
            MidturnHarness.chatText("RP3 the answer"),
        ])
        _ = try? await second.simulator.say("RP3 asked by a phone that is then removed")
        guard await h.waitForRunningJob() != nil else { log.check("RP3 the job started", false); return }
        let removed = manager.phoneLink?.unpair(secondDevice) == .taken
        _ = await manager._testAwaitIdle()
        let reached = await transportEventually { self.shownBy(third).last == "RP3 the answer" }
        await transportPause(0.3)
        log.check("RP3 the phone that asked is removed while its turn runs and another phone is paired: the reply goes to the app chat as it is (the phone that stays), not to Telegram, and nothing is refused",
                  removed && reached && !shownBy(second).contains("RP3 the answer") && telegram.delivered.isEmpty
                    && (manager.phoneLink?.snapshot().refusedSends ?? -1) == 0, "\(shownBy(third)) \(telegram.delivered)")

        guard let last = await deviceOf(third), manager.phoneLink?.unpair(last) == .taken else { log.check("RP4 the last phone removed", false); return }
        let before = shownBy(third).count
        try? await manager.sendText("RP4 unasked, no phone left")
        await transportPause(0.4)
        log.check("RP4 the last phone is removed: the next unasked text goes to Telegram and to no phone",
                  telegram.delivered == ["RP4 unasked, no phone left"] && shownBy(third).count == before, "\(telegram.delivered)")
    }

    // MARK: additions to manager-rule, manager-latest, manager-startup

    /// O3: the notices that were always Telegram's, with a phone link and
    /// no phone.
    func ruleNoticeWithoutPhone() async {
        let manager = await fresh()
        guard await pair(manager) != nil, let device = firstDevice(manager) else { log.check("RA11 a phone paired", false); return }
        _ = addTelegram(manager)
        let withPhone = manager.formerlyTelegramNoticeAddress == appChat
        let removed = manager.phoneLink?.unpair(device) == .taken
        let other = ChannelAddress(kind: .telegram, chatId: "424242")
        manager._svSetLastUserAddress(other)
        log.check("RA11 a phone link with no phone left: the notices that were always Telegram's go to the paired Telegram chat, the expression they always had, though the latest channel names another chat; with a phone and the app latest they went to the app",
                  withPhone && removed && manager.phoneLink != nil && manager.ambientAddress == other
                    && manager.formerlyTelegramNoticeAddress == telegramAddress, "\(manager.formerlyTelegramNoticeAddress as Any)")
    }

    /// A sign-in address typed in the app is use of the app.
    func latestSignIn() async {
        let manager = await fresh()
        guard await pair(manager) != nil else { log.check("RL6 a phone paired", false); return }
        _ = addTelegram(manager)
        manager.noteUserActivity(on: telegramAddress)
        let text = "http://localhost:1455/auth/callback?code=rl6&state=rl6"
        let looks = manager.isPhoneSignInAddress(text)
        _ = await manager.takePhoneSignIn(text)
        log.check("RL6 a sign-in address typed in the app counts as use: the app chat is the latest channel, in memory and saved",
                  looks && manager.lastUserChannelAddress == appChat && savedLatest() == appChat, "looks \(looks) \(manager.lastUserChannelAddress as Any)")
    }

    /// The startup held after `configure()` and the restore gate, before
    /// the first of its recovery passes (polling is already marked on).
    func routingStartupPasses() async {
        let first = await fresh()
        guard let phone = await pair(first) else { log.check("RS3 a phone paired", false); return }
        ConversationManager.phoneIntakeIgnoresStartupForTesting = false
        let gate = RoutingGate()
        ConversationManager.startupBeforeRecoveryForTesting = { await gate.wait() }
        defer {
            ConversationManager.startupBeforeRecoveryForTesting = nil
            ConversationManager.phoneIntakeIgnoresStartupForTesting = true
        }
        let next = await restartManager()
        let start = Task { @MainActor in await next.startPolling() }
        let held = await transportEventually { gate.hasEntered }
        let requestsBefore = requests
        _ = try? await phone.simulator.say("RS3 sent between configure() and the passes")
        let waits = await transportEventually { (next.phoneLink?.snapshot().waiting ?? 0) == 1 }
        await transportPause(0.5)
        log.check("RS3 the startup is past `configure()` and marked polling, and its recovery passes have not run: a phone's text still waits in the phone link (no turn, no model request, nothing in history or the queue, the phone told at most `in_progress`)",
                  held && waits && next.isPolling && !next.startupRecoveryDone && (next.phoneLink?.snapshot().waiting ?? 0) == 1 && !next._testIsActive
                    && requests == requestsBefore && outcomes.allSatisfy { $0 == "in_progress" }
                    && !next._testMessages.contains { $0.content == "RS3 sent between configure() and the passes" } && next._testQueue.isEmpty,
                  "held \(held) waits \(waits) polling \(next.isPolling) outcomes \(outcomes)")
        h.server.script([MidturnHarness.chatText("RS4 answered after the passes")])
        gate.release()
        await start.value
        let answered = await transportEventually { self.shown.last == "RS4 answered after the passes" }
        _ = await next._testAwaitIdle()
        log.check("RS4 the passes run: the text is taken then, once",
                  answered && next.startupRecoveryDone && requests == requestsBefore + 1 && outcomes.filter { $0 != "in_progress" } == ["message"],
                  "answered \(answered) outcomes \(outcomes)")
        next.stopPolling()
    }
}
