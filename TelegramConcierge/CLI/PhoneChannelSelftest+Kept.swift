import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Host group `host-kept` of `__phone-channel-selftest` (S5a round 2): what
// the host keeps to send later (a send whose save failed), composed with
// another failed send, a wipe, and a pairing. Each world has a long tick of
// its own: nothing happens between two lines of a check but what the check
// asks for.

extension PhoneChannelSelftest {
    private static let outbox = LinkFile.outbox.rawValue
    private static let pairings = LinkFile.pairings.rawValue
    private static let hour: Int64 = 3_600_000

    /// A world whose host ticks only when asked, one phone paired.
    @MainActor
    private static func keptWorld(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ code: String) async -> ChannelWorld? {
        let world = ChannelWorld(log, group, tick: hour)
        guard await world.startPaired() else {
            log.check("\(code) the world started", false)
            await world.stop()
            return nil
        }
        return world
    }

    /// A text through the channel whose save fails before the file
    /// changes: the host keeps it.
    @MainActor
    private static func keep(_ world: ChannelWorld, _ text: String) async -> Bool {
        world.disk.failNextSaveForTesting(of: outbox, .before)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: text)
        let state = world.service.snapshot()
        return state.heldSends == 1 && state.pause == nil && !world.outboxHolds(text)
    }

    /// Ticks until the phone shows what is expected (or the time is up).
    @MainActor
    private static func ticksUntil(_ world: ChannelWorld, _ done: @escaping @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            world.service.tickForTesting()
            await transportPause(0.05)
            if done() { return true }
        }
        return done()
    }

    @MainActor
    static func hostKept(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await keptSecondFailure(log, group)
        await keptOrder(log, group)
        await keptWipeTaken(log, group)
        await keptWipeRefused(log, group)
        await keptWipeUnknown(log, group, committed: true)
        await keptWipeUnknown(log, group, committed: false)
        await keptPairing(log, group)
        await keptWhileNotKnown(log, group)
    }

    /// A text handed over while the files are not known and nothing else
    /// is kept.
    @MainActor
    private static func keptWhileNotKnown(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await keptWorld(log, group, "CB10") else { return }
        world.disk.setUnreadableForTesting(outbox, true)
        world.disk.failNextSaveForTesting(of: pairings, .before)
        _ = world.service.wipe()
        let dark = world.service.snapshot()
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "CB10 handed over while the files are not known")
        let kept = world.service.snapshot()
        world.disk.setUnreadableForTesting(outbox, false)
        let written = await ticksUntil(world) { world.shown() == ["CB10 handed over while the files are not known"] }
        log.check("CB10 a text handed over while the files are not known, with nothing else kept, is kept; the recovery that ends usable says what it is for, and it is written once",
                  dark.pause != nil && dark.heldSends == 0 && !dark.undetermined && kept.heldSends == 1 && written
                    && world.service.snapshot().heldSends == 0,
                  "pause \(dark.pause as Any) held \(kept.heldSends) \(world.shown())")
        await world.stop()
    }

    /// R3: a failed send while another text is kept.
    @MainActor
    private static func keptSecondFailure(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await keptWorld(log, group, "CB1") else { return }
        let kept = await keep(world, "CB1 kept: the older text")
        world.disk.failNextSaveForTesting(of: outbox, .before)
        let second = world.service.post("CB1 never written: the newer text")
        let after = world.service.snapshot()
        let nothingYet = !world.outboxHolds("CB1 kept: the older text") && !world.outboxHolds("CB1 never written: the newer text")
        log.check("CB1 a send fails before the file changes while another text is kept: it is refused (`storage`), not taken; the recovery that read the files back wrote none of the kept texts",
                  kept && second == .refused(.storage) && after.heldSends == 1 && after.pause == nil && nothingYet,
                  "kept \(kept) second \(second) held \(after.heldSends) nothingYet \(nothingYet)")
        let flushed = await ticksUntil(world) { world.shown() == ["CB1 kept: the older text"] }
        await transportPause(0.3)
        log.check("CB2 the next tick writes the kept text (the host is usable: no recovery is due), once; the refused text is in no file and on no phone",
                  flushed && world.shown() == ["CB1 kept: the older text"] && !world.outboxHolds("CB1 never written: the newer text")
                    && world.service.snapshot().heldSends == 0, "\(world.shown())")
        await world.stop()
    }

    /// A text never overtakes one that is kept.
    @MainActor
    private static func keptOrder(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await keptWorld(log, group, "CB3") else { return }
        let kept = await keep(world, "CB3 first")
        // No tick in between: the next text finds the first one kept.
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "CB3 second")
        let atOnce = world.outboxHolds("CB3 first") && world.outboxHolds("CB3 second") && world.service.snapshot().heldSends == 0
        let inOrder = await ticksUntil(world) { world.shown().count == 2 }
        log.check("CB3 a text handed over while an older one is kept does not overtake it: the kept one is tried first, at once, and both are written in that order",
                  kept && atOnce && inOrder && world.shown() == ["CB3 first", "CB3 second"], "atOnce \(atOnce) \(world.shown())")
        // Both fail: the second joins the first.
        world.disk.failNextSaveForTesting(of: outbox, .before)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "CB4 third")
        world.disk.failNextSaveForTesting(of: outbox, .before)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "CB4 fourth")
        let both = world.service.snapshot().heldSends == 2
        let later = await ticksUntil(world) { world.shown().count == 4 }
        log.check("CB4 two sends that fail one after the other are both kept, and written in the order they were handed over",
                  both && later && world.shown() == ["CB3 first", "CB3 second", "CB4 third", "CB4 fourth"], "held \(both) \(world.shown())")
        await world.stop()
    }

    /// R4: a kept text and a wipe that is taken.
    @MainActor
    private static func keptWipeTaken(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await keptWorld(log, group, "CB5") else { return }
        let kept = await keep(world, "CB5 kept before the wipe")
        let generation = world.service.snapshot().wipeGeneration
        let wipe = world.service.wipe()
        let raised = world.service.snapshot().wipeGeneration
        _ = await ticksUntil(world) { world.service.snapshot().heldSends == 0 }
        await transportPause(0.4)
        let state = world.service.snapshot()
        log.check("CB5 a text kept before a wipe that was taken is not written into the new generation: dropped and counted, in no file, on no phone",
                  kept && wipe == .taken && raised == generation + 1 && state.heldSends == 0 && state.outdatedSends == 1
                    && !world.outboxHolds("CB5 kept before the wipe") && !world.shown().contains("CB5 kept before the wipe"),
                  "kept \(kept) wipe \(wipe) \(generation)→\(raised) held \(state.heldSends) outdated \(state.outdatedSends) \(world.shown())")
        await world.stop()
    }

    /// A wipe that failed before its write drops nothing.
    @MainActor
    private static func keptWipeRefused(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await keptWorld(log, group, "CB6") else { return }
        let kept = await keep(world, "CB6 kept; the wipe fails")
        let generation = world.service.snapshot().wipeGeneration
        world.disk.failNextSaveForTesting(of: pairings, .before)
        let wipe = world.service.wipe()
        let still = world.service.snapshot()
        let written = await ticksUntil(world) { world.shown() == ["CB6 kept; the wipe fails"] }
        log.check("CB6 a wipe that failed before its write discards nothing: the kept text is still kept, and the next tick writes it",
                  kept && wipe == .refused(.storage) && still.wipeGeneration == generation && still.heldSends == 1 && written
                    && world.service.snapshot().outdatedSends == 0,
                  "kept \(kept) wipe \(wipe) held \(still.heldSends) \(world.shown())")
        await world.stop()
    }

    /// A wipe whose outcome is not known: the file decides at the recovery.
    @MainActor
    private static func keptWipeUnknown(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, committed: Bool) async {
        let code = committed ? "CB7" : "CB8"
        guard let world = await keptWorld(log, group, code) else { return }
        let text = "\(code) kept; the wipe is not known"
        let kept = await keep(world, text)
        let generation = world.service.snapshot().wipeGeneration
        world.disk.failNextSaveForTesting(of: pairings, committed ? .after : .before, thenUnreadable: true)
        let wipe = world.service.wipe()
        let dark = world.service.snapshot()
        world.disk.setUnreadableForTesting(pairings, false)
        let settled = await ticksUntil(world) { world.service.snapshot().pause == nil && world.service.snapshot().heldSends == 0 }
        await transportPause(0.4)
        let state = world.service.snapshot()
        let shown = world.shown().contains(text)
        if committed {
            log.check("CB7 a wipe that is not known and that the file shows as taken: the text kept before it is not written after it",
                      kept && wipe == .unknown && dark.heldSends == 1 && settled && state.wipeGeneration == generation + 1
                        && state.outdatedSends == 1 && !shown && !world.outboxHolds(text),
                      "wipe \(wipe) generation \(state.wipeGeneration) outdated \(state.outdatedSends) shown \(shown)")
        } else {
            log.check("CB8 a wipe that is not known and that the file shows as not taken: the kept text is written, once",
                      kept && wipe == .unknown && dark.heldSends == 1 && settled && state.wipeGeneration == generation
                        && state.outdatedSends == 0 && world.shown() == [text],
                      "wipe \(wipe) generation \(state.wipeGeneration) outdated \(state.outdatedSends) \(world.shown())")
        }
        await world.stop()
    }

    /// A phone paired while a text is kept gets nothing from before its
    /// pairing.
    @MainActor
    private static func keptPairing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await keptWorld(log, group, "CB9") else { return }
        let kept = await keep(world, "CB9 kept before the second phone")
        let second = await world.pairPhone()
        let stillKept = world.service.snapshot().heldSends == 1 && world.service.snapshot().devices.count == 2
        let first = await ticksUntil(world) { world.shown(0) == ["CB9 kept before the second phone"] }
        await transportPause(0.4)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "CB9 after the pairing")
        let both = await ticksUntil(world) { world.shown(1) == ["CB9 after the pairing"] }
        log.check("CB9 a phone paired while a text is kept gets nothing from before its pairing: the text is written for the phone that was paired when it was kept, and a later text goes to both",
                  kept && second && stillKept && first && both && world.shown(0) == ["CB9 kept before the second phone", "CB9 after the pairing"]
                    && world.shown(1) == ["CB9 after the pairing"],
                  "kept \(kept) paired \(second) stillKept \(stillKept) first \(world.shown(0)) second \(world.shown(1))")
        await world.stop()
    }
}
