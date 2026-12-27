import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Host group `host-reach` of `__phone-channel-selftest` (stage S5b): what
// the phone link's host tells routing, over real files and a loopback
// relay, with a small store in the place of the assistant.

extension PhoneChannelSelftest {
    private static let outboxFile = LinkFile.outbox.rawValue
    private static let pairingsFile = LinkFile.pairings.rawValue

    @MainActor
    static func hostReach(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await reachStates(log, group)
        await reachIntake(log, group)
        await reachCapacity(log, group)
        await reachNoPhone(log, group)
    }

    /// A text for every phone when no phone is paired.
    @MainActor
    private static func reachNoPhone(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let device = await world.device() else { log.check("RH12 a phone paired", false); await world.stop(); return }
        let removed = world.service.unpair(device) == .taken
        let saves = world.disk.activity.saves
        let refusedBefore = world.service.snapshot().refusedSends
        let outcome = world.service.post("RH12 for nobody")
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "RH12 for nobody, through the channel")
        let after = world.service.snapshot()
        log.check("RH12 a text for every phone with no phone paired is refused and said (`noPhone`), not taken: nothing is saved, the outgoing log gets no entry, nothing is kept, and the channel counts the refusal without throwing",
                  removed && outcome == .refused(.noPhone) && after.refusedSends == refusedBefore + 1 && after.heldSends == 0 && !after.undetermined
                    && world.disk.activity.saves == saves && !world.outboxHolds("RH12 for nobody"),
                  "\(outcome) refused \(after.refusedSends) held \(after.heldSends) saves \(saves)→\(world.disk.activity.saves)")
        let paired = await world.pairPhone()
        await transportPause(0.4)
        log.check("RH13 a phone paired afterwards gets nothing of it", paired && world.shown(1).isEmpty, "\(paired ? world.shown(1) : [])")
        await world.stop()
    }

    /// `reach` in each state of the host, and what the host tells the
    /// assistant about its phones.
    @MainActor
    private static func reachStates(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        let unstarted = world.service.reach == .none
        await world.startRelays()
        world.service.start()
        let noKey = world.service.reach == .none
        guard await world.pairPhone(), let device = await world.device() else { log.check("RH1 a phone paired", false); await world.stop(); return }
        log.check("RH1 a host that was not started, and one with no key, reach no phone; with a phone paired and the files known it reaches one",
                  unstarted && noKey && world.service.reach == .paired, "\(world.service.reach)")
        log.check("RH2 the pairing itself is told to the assistant once (pairing counts as use), and the change of the phones is told",
                  world.store.pairedNotes == 1 && world.store.audienceChanges >= 1, "paired \(world.store.pairedNotes) audience \(world.store.audienceChanges)")
        let changes = world.store.audienceChanges
        await world.restart()
        log.check("RH3 a recovery that finds the phone paired is not a pairing: nothing is told as use; the first look after a start is told as a change of the phones",
                  world.service.reach == .paired && world.store.pairedNotes == 1 && world.store.audienceChanges == changes + 1,
                  "paired \(world.store.pairedNotes) audience \(world.store.audienceChanges)")
        world.disk.setUnreadableForTesting(pairingsFile, true)
        await world.restart()
        let unknown = world.service.reach == .notKnown
        world.disk.setUnreadableForTesting(pairingsFile, false)
        world.service.tickForTesting()
        log.check("RH4 files that cannot be read: who is paired is not known (neither `paired` nor `none`); readable again, the phone is reached again",
                  unknown && world.service.reach == .paired, "unknown \(unknown) then \(world.service.reach)")
        let before = world.store.audienceChanges
        let removed = world.service.unpair(device) == .taken
        log.check("RH5 the last phone is removed: no phone is reached, and the change of the phones is told",
                  removed && world.service.reach == .none && world.store.audienceChanges == before + 1, "\(world.service.reach)")
        await world.service.stop()
        log.check("RH6 a stopped host reaches no phone", world.service.reach == .none)
        await world.stop()
    }

    /// The assistant does not take texts yet: they wait in the host.
    @MainActor
    private static func reachIntake(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("RH7 the world started", false); await world.stop(); return }
        world.store.phoneIntakeIsOpen = false
        _ = try? await world.phones[0].simulator.say("RH7 sent before the assistant takes texts")
        let waits = await transportEventually { world.service.snapshot().waiting == 1 }
        await transportPause(0.4)
        let untouched = world.store.saveCalls.isEmpty && world.phones[0].reports.outcomes.allSatisfy { $0 == "in_progress" }
        log.check("RH7 while the assistant does not take texts, a phone's text waits in the host: the inbound core is not called and the phone is told at most `in_progress`",
                  waits && untouched && world.service.snapshot().waiting == 1, "waits \(waits) calls \(world.store.saveCalls)")
        world.store.phoneIntakeIsOpen = true
        let taken = await transportEventually { world.phones[0].reports.outcomes.filter { $0 != "in_progress" } == ["message"] }
        log.check("RH8 once it does, the text is handed to the inbound core at the next tick, once",
                  taken && world.store.saveCalls["RH7 sent before the assistant takes texts"] == 1 && world.service.snapshot().waiting == 0,
                  "\(world.phones[0].reports.outcomes) \(world.store.saveCalls)")
        await world.stop()
    }

    /// What the host keeps to send, at its limit (Codex S5a round 2, note
    /// 1): 64 texts through `keep`, plus the one send whose outcome was
    /// not known, which joins in front without displacing any.
    @MainActor
    private static func reachCapacity(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: 3_600_000)
        guard await world.startPaired() else { log.check("RH9 the world started", false); await world.stop(); return }
        let app = PhoneLinkService.chatId
        let limit = PhoneLinkService.maximumHeldSends
        world.disk.failNextSaveForTesting(of: outboxFile, .before, thenUnreadable: true)
        try? await world.service.sendText(chatId: app, text: "RH9 not known")
        for index in 0..<(limit + 2) { try? await world.service.sendText(chatId: app, text: "RH9 kept \(index)") }
        let full = world.service.snapshot()
        log.check("RH9 while the files are not known, 66 more texts are handed over: 64 are kept, the two oldest gave way and are counted, and the send whose outcome is not known is held apart",
                  full.heldSends == limit && full.lostSends == 2 && full.undetermined, "held \(full.heldSends) lost \(full.lostSends) undetermined \(full.undetermined)")
        world.disk.setUnreadableForTesting(outboxFile, false)
        world.disk.failNextSaveForTesting(of: outboxFile, .before)
        world.service.tickForTesting()
        let joined = world.service.snapshot()
        log.check("RH10 the files are known again and the first write fails: the undetermined send joined in front of the 64 without displacing any (65 kept, none lost since)",
                  joined.heldSends == limit + 1 && joined.lostSends == 2 && !joined.undetermined, "held \(joined.heldSends) lost \(joined.lostSends)")
        var done = false
        let end = Date().addingTimeInterval(30)
        while !done, Date() < end {
            world.service.tickForTesting()
            await transportPause(0.05)
            done = world.shown().count == limit + 1
        }
        let shown = world.shown()
        log.check("RH11 the next tick writes all 65, in order: the undetermined one first, then the 64 that were kept",
                  done && shown.first == "RH9 not known" && shown.dropFirst().first == "RH9 kept 2" && shown.last == "RH9 kept \(limit + 1)"
                    && world.service.snapshot().heldSends == 0, "\(shown.count) first \(shown.first ?? "")")
        await world.stop()
    }
}
