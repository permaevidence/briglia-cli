import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// `manager-recovery` (stage S5b, Codex round 1 finding R1): the disk-full
// recovery notice is a new notice and follows the latest channel as it is
// when the recovery is made, which may not be where the pause went. Over
// the real `ConversationManager`, a simulated phone on a loopback relay and
// a recording channel in the place of Telegram.

extension PhoneManagerLab {
    private var pauseText: String { ConversationManager.durabilityStallEntryText }
    private var backText: String { ConversationManager.durabilityStallRecoveryText }

    func routingRecovery() async {
        await recoveryMoves()
        await recoveryCoalesces()
        await recoveryPendingPause()
        await recoveryIdentity()
        await recoveryFilesNotKnown()
        await recoveryWithoutPhone()
        await recoveryNoPhoneLeft()
    }

    /// A delivered pause, the other channel used, then the recovery: both
    /// directions, then the same channel.
    private func recoveryMoves() async {
        let manager = await fresh()
        guard await pair(manager) != nil else { log.check("RV1 a phone paired", false); return }
        let telegram = addTelegram(manager)
        manager.noteDurabilityStallBegan()
        let paused = await transportEventually { self.shown == [self.pauseText] }
        manager.noteUserActivity(on: telegramAddress)
        manager.noteDurabilityStallRecovered()
        let back = await transportEventually { telegram.delivered == [self.backText] }
        await transportPause(0.5)
        log.check("RV1 the pause went to the app; Telegram is used; the recovery is made: it goes to Telegram and not to the phone",
                  paused && back && shown == [pauseText] && telegram.delivered == [backText], "\(shown) \(telegram.delivered)")

        manager.noteDurabilityStallBegan()
        let pausedOnTelegram = await transportEventually { telegram.delivered == [self.backText, self.pauseText] }
        manager.noteUserActivity(on: appChat)
        manager.noteDurabilityStallRecovered()
        let backOnPhone = await transportEventually { self.shown == [self.pauseText, self.backText] }
        await transportPause(0.5)
        log.check("RV2 the other way: the pause went to Telegram; the app is used; the recovery goes to the phone and not to Telegram",
                  pausedOnTelegram && backOnPhone && telegram.delivered == [backText, pauseText] && shown == [pauseText, backText],
                  "\(shown) \(telegram.delivered)")

        manager.noteDurabilityStallBegan()
        let again = await transportEventually { self.shown.count == 3 }
        manager.noteDurabilityStallRecovered()
        let same = await transportEventually { self.shown == [self.pauseText, self.backText, self.pauseText, self.backText] }
        await transportPause(0.5)
        log.check("RV3 control, the latest channel unchanged between the two: both go to it, and no earlier pause is sent again on either channel",
                  again && same && telegram.delivered == [backText, pauseText], "\(shown) \(telegram.delivered)")
    }

    /// An episode that is over before any send of its pause began: nothing
    /// is sent, whichever channel either half was going to.
    private func recoveryCoalesces() async {
        let manager = await fresh()
        guard await pair(manager) != nil else { log.check("RV4 a phone paired", false); return }
        let telegram = addTelegram(manager)
        manager.noteUserActivity(on: telegramAddress)
        manager.noteDurabilityStallBegan()
        manager.noteUserActivity(on: appChat)
        manager.noteDurabilityStallRecovered()
        await transportPause(0.6)
        log.check("RV4 the pause is queued for Telegram and unsent; the app is used; the recovery is made: neither notice is sent to either channel",
                  shown.isEmpty && telegram.callCount == 0 && !manager.durabilityStallPauseOwed, "\(shown) calls \(telegram.callCount)")

        manager.noteDurabilityStallBegan()
        manager.noteUserActivity(on: telegramAddress)
        manager.noteDurabilityStallRecovered()
        await transportPause(0.6)
        log.check("RV5 the other way (queued for the app, Telegram used): neither notice is sent to either channel",
                  shown.isEmpty && telegram.callCount == 0 && !manager.durabilityStallPauseOwed, "\(shown) calls \(telegram.callCount)")

        manager.noteUserActivity(on: appChat)
        manager.noteDurabilityStallBegan()
        let paused = await transportEventually { self.shown == [self.pauseText] }
        manager.noteUserActivity(on: telegramAddress)
        manager.noteDurabilityStallRecovered()
        manager.noteDurabilityStallBegan()
        let told = await transportEventually { telegram.delivered == [self.pauseText] }
        await transportPause(0.5)
        let owed = manager.durabilityStallPauseOwed
        manager.noteDurabilityStallRecovered()
        let ended = await transportEventually { telegram.delivered == [self.pauseText, self.backText] }
        log.check("RV6 a recovery moved to Telegram is still unsent when the next pause begins there: the recovery is withdrawn and Telegram, which was told no pause, is told this one (the two do not cancel out); its recovery follows it",
                  paused && told && owed && ended && shown == [pauseText], "\(shown) \(telegram.delivered)")
    }

    /// The pause was attempted and is being retried when the recovery
    /// goes to the other channel.
    private func recoveryPendingPause() async {
        let manager = await fresh()
        guard await pair(manager) != nil else { log.check("RV7 a phone paired", false); return }
        let telegram = addTelegram(manager)
        manager.noteUserActivity(on: telegramAddress)
        telegram.failAll(true)
        manager.noteDurabilityStallBegan()
        let attempted = await transportEventually { telegram.events.contains("fail1") }
        manager.noteUserActivity(on: appChat)
        manager.noteDurabilityStallRecovered()
        let back = await transportEventually { self.shown == [self.backText] }
        telegram.failAll(false)
        let calls = telegram.callCount
        await transportPause(4.5)
        log.check("RV7 the pause for Telegram failed and waits for its retry; the app is used; the recovery goes to the phone, and the pause is not sent to Telegram afterwards (its series ended)",
                  attempted && back && telegram.delivered.isEmpty && telegram.callCount == calls,
                  "\(shown) \(telegram.delivered) calls \(calls)→\(telegram.callCount)")
    }

    /// The identity of the pause's channel changes before the recovery.
    private func recoveryIdentity() async {
        let manager = await fresh()
        guard let first = await pair(manager), let second = await pair(manager), let firstDevice = await deviceOf(first) else {
            log.check("RV8 two phones paired", false); return
        }
        let telegram = addTelegram(manager)
        manager.noteDurabilityStallBegan()
        let paused = await transportEventually { self.shownBy(first) == [self.pauseText] && self.shownBy(second) == [self.pauseText] }
        manager.noteUserActivity(on: telegramAddress)
        let drained = await transportEventually { manager._svLiveSeries.isEmpty }
        let removed = manager.phoneLink?.unpair(firstDevice) == .taken
        await transportPause(0.3)
        let reach = manager.phoneReach
        manager.noteDurabilityStallRecovered()
        await transportPause(0.6)
        log.check("RV8 the pause went to two phones; Telegram is used; one phone is removed (the other stays); the recovery is made: nothing is sent, to Telegram or to the phone that stays (the episode ended with the app chat as it was)",
                  paused && drained && removed && reach == .paired && telegram.callCount == 0 && shownBy(second) == [pauseText],
                  "reach \(reach) \(shownBy(second)) \(telegram.delivered)")

        manager.noteDurabilityStallBegan()
        let pausedOnTelegram = await transportEventually { telegram.delivered == [self.pauseText] }
        manager.noteUserActivity(on: appChat)
        let drainedAgain = await transportEventually { manager._svLiveSeries.isEmpty }
        NoticeChannelGenerations.bump(.telegram)
        manager.invalidateNoticeSeries(kind: .telegram)
        manager.noteDurabilityStallRecovered()
        await transportPause(0.6)
        log.check("RV9 the other way: the pause went to Telegram; the app is used; the bot is replaced (Telegram's generation moves); the recovery is made: nothing is sent to the phone or to Telegram",
                  pausedOnTelegram && drainedAgain && telegram.delivered == [pauseText] && shownBy(second) == [pauseText],
                  "\(shownBy(second)) \(telegram.delivered)")
        await first.simulator.stop()
        await second.simulator.stop()
    }

    /// The app is the latest channel, but the phone link's files are not
    /// known when the recovery is made.
    private func recoveryFilesNotKnown() async {
        let manager = await fresh()
        guard await pair(manager) != nil, let disk = manager.phoneLink?.diskForTesting else { log.check("RV10 a phone paired", false); return }
        let telegram = addTelegram(manager)
        manager.noteDurabilityStallBegan()
        let paused = await transportEventually { self.shown == [self.pauseText] }
        disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .before, thenUnreadable: true)
        try? await manager.sendText("RV10 kept while the files are not known", to: appChat)
        let unknown = manager.phoneReach == .notKnown
        manager.noteDurabilityStallRecovered()
        let back = await transportEventually { telegram.delivered == [self.backText] }
        disk.setUnreadableForTesting(LinkFile.outbox.rawValue, false)
        let known = await transportEventually { manager.phoneReach == .paired && self.shown.count == 2 }
        await transportPause(0.4)
        log.check("RV10 the pause went to the app; the phone link's files are not known when the recovery is made: it goes to Telegram (the rule's answer then), and the phone gets no recovery when the files are known again",
                  paused && unknown && back && known && shown == [pauseText, "RV10 kept while the files are not known"]
                    && telegram.delivered == [backText], "unknown \(unknown) \(shown) \(telegram.delivered)")
    }

    /// Control: no phone link. The recovery uses the pause's series, as it
    /// always did, also when the paired chat changed in between.
    private func recoveryWithoutPhone() async {
        let manager = await fresh()
        let telegram = addTelegram(manager)
        manager._svSetLastUserAddress(ChannelAddress(kind: .telegram, chatId: "515151"))
        manager.noteDurabilityStallBegan()
        let paused = await transportEventually { telegram.delivered == [self.pauseText] }
        await transportPause(0.3)
        manager.pairedChatId = 616161
        manager.noteDurabilityStallRecovered()
        let back = await transportEventually { telegram.delivered == [self.pauseText, self.backText] }
        log.check("RV11 control, no phone link: the pause goes to the paired Telegram chat whatever the latest channel names, and the recovery to the chat of the pause's series, as it always did (also after the paired chat changed)",
                  manager.phoneLink == nil && paused && back && manager.durabilityStallSeries?.target == .wire(telegramAddress)
                    && !manager.durabilityStallRecoveryMoved, "\(telegram.delivered) \(manager.durabilityStallSeries?.target as Any)")
    }

    /// Control: a phone link whose last phone was removed.
    private func recoveryNoPhoneLeft() async {
        let manager = await fresh()
        guard await pair(manager) != nil, let device = firstDevice(manager) else { log.check("RV12 a phone paired", false); return }
        let telegram = addTelegram(manager)
        let removed = manager.phoneLink?.unpair(device) == .taken
        await transportPause(0.3)
        manager.noteDurabilityStallBegan()
        let paused = await transportEventually { telegram.delivered == [self.pauseText] }
        await transportPause(0.3)
        manager.pairedChatId = 616161
        manager.noteDurabilityStallRecovered()
        let back = await transportEventually { telegram.delivered == [self.pauseText, self.backText] }
        log.check("RV12 control, a phone link with no phone left (the latest channel still names the app chat): pause and recovery go to Telegram on the path as it always was",
                  removed && manager.phoneLink != nil && manager.phoneReach == .none && manager.lastUserChannelAddress == appChat
                    && paused && back && manager.durabilityStallSeries?.target == .wire(telegramAddress)
                    && !manager.durabilityStallRecoveryMoved && shown.isEmpty,
                  "\(telegram.delivered) \(manager.durabilityStallSeries?.target as Any)")
    }
}
