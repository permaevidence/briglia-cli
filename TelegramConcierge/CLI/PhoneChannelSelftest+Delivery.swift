import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11 host groups of `__phone-channel-selftest` (plan §3.4, §7.1,
// §14.1 row S11): delivery supervision. The production host over real files
// and loopback relays, the simulated phone, and the store in the place of
// the assistant (which records what was handed to "Telegram": no real
// Telegram exists here). Pings go to the fake push endpoint on loopback.
//
// `host-delivery`: the 10-minute fallback: once, only Briglia-initiated, not
//   for a reply, not when picked up, only with Telegram, switchable off;
//   the record's durable state; restart before and after the deadline; the
//   crash boundary (at most once); a wipe; the 2-minute rule.
// `host-push`: `push_register`, presence, the decision to ping (absent, not
//   acknowledged in 5 s, one ping per burst), no token, no endpoint, after a
//   restart, the guard.
// `host-relays`: `relays add|remove|reset`, the announcement on the old set,
//   the old addresses kept until each phone acknowledged it, the addresses
//   a removed phone is owed, refusals.

extension PhoneChannelSelftest {
    static let deliveryRecordFile = PhoneSideFiles.deliveryFileName

    /// A Briglia-initiated text, as the channel is handed one. The clock
    /// of these checks jumps: before it does, a relay is given the time to
    /// accept the publish (up to 5 s), so the 2-minute rule is not met by
    /// the jump itself. `waitForRelay` false: the text is only handed over.
    @MainActor static func sendInitiated(_ world: ChannelWorld, _ text: String, waitForRelay: Bool = true) async {
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: text)
        guard waitForRelay else { return }
        _ = await relayAccepted(world)
    }

    /// Every rumor the 2-minute rule looks for was accepted by a relay of
    /// the host's set (up to 10 s).
    @MainActor static func relayAccepted(_ world: ChannelWorld) async -> Bool {
        await transportEventually(10) {
            let wanted = Set(world.service.delivery.freshRumorsForTesting.flatMap { $0 })
            let have = Set(await world.service.currentSetForTesting()?.acceptedRumorsForTesting() ?? [])
            return wanted.isSubset(of: have)
        }
    }

    /// A reply to a phone's message, as the assistant hands one.
    @MainActor static func sendReply(_ world: ChannelWorld, _ text: String) async {
        await PhoneDelivery.$answeringPhone.withValue(true) {
            try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: text)
        }
    }

    @MainActor static func records(_ world: ChannelWorld) -> [PhoneDeliveryRecord]? {
        guard let data = world.fileBytes(deliveryRecordFile) else { return [] }
        return (try? JSONDecoder().decode(PhoneDeliveryDocument.self, from: data))?.records
    }

    @MainActor static func noRecords(_ world: ChannelWorld) -> Bool { records(world)?.isEmpty == true }

    /// The clock moves on and the host looks (twice: a hand-over is
    /// decided by one look; the second shows nothing more happens).
    @MainActor static func lookAfter(_ world: ChannelWorld, _ seconds: Int64) async {
        world.clock.advance(seconds: seconds)
        world.service.tickForTesting()
        await transportPause(0.1)
        world.service.tickForTesting()
    }

    // MARK: host-delivery

    static func hostDelivery(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await deliveryFallback(log, group)
        await deliveryNotForReplies(log, group)
        await deliveryRestart(log, group)
        await deliveryCrash(log, group)
        await deliveryWipe(log, group)
        await deliveryWipeReload(log, group)
        await deliveryEarly(log, group)
        // (Codex S11 round 1, R3)
        await deliveryKeptSplit(log, group, .nobody)
        await deliveryKeptSplit(log, group, .oneAcknowledges)
        await deliveryKeptSplit(log, group, .restart)
        // (Codex S11 round 2, R2-3)
        await deliveryReadBackSupervised(log, group, .direct)
        await deliveryReadBackSupervised(log, group, .narrowed)
        await deliveryReadBackSupervised(log, group, .unreadable)
        await deliveryReadBackSupervised(log, group, .restart)
    }

    /// `/deleteuserdata` whose removal of the record file fails: the
    /// records are not known in memory. The supervisor reads its file
    /// again at its next look: the pre-wipe record is dropped by its
    /// generation, and a text written after the wipe is supervised again
    /// (without waiting for a restart).
    @MainActor static func deliveryWipeReload(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedThenOff(log, group, "DW4") else { return }
        await sendInitiated(world, "DW4 written before the wipe")
        world.service.delivery.files.failSavesForTesting(of: deliveryRecordFile)
        let wiped = world.service.wipe() == .taken
        let unknown = world.service.delivery.records == nil
        let stayed = records(world)?.contains { $0.text.hasPrefix("DW4 written before") } == true
        await lookAfter(world, 1)
        await sendInitiated(world, "DW4 written after the wipe")
        let known = world.service.delivery.records
        let supervised = known?.contains { $0.text.hasPrefix("DW4 written after") } == true
        let oldGone = known != nil && known?.contains { $0.text.hasPrefix("DW4 written before") } == false
        log.check("DW4 a `/deleteuserdata` whose removal of the record file failed: at the next look the supervisor reads its file again; the record of before the wipe is dropped by its generation, and a text written after the wipe is supervised again (no restart needed)",
                  wiped && unknown && stayed && supervised && oldGone,
                  "wiped \(wiped) unknown \(unknown) stayed \(stayed) supervised \(supervised) oldGone \(oldGone) \(world.service.delivery.counts)")
        await lookAfter(world, 601)
        let handed = world.store.fallbacks
        log.check("DW5 at its deadline only the text written after the wipe falls back; the one of before never",
                  handed.count == 1 && handed.first?.hasPrefix("DW4 written after") == true, "\(handed)")
        await world.stop()
    }

    /// A phone that is off: nothing it is sent is acknowledged.
    @MainActor static func pairedThenOff(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ label: String,
                                         adjust: @escaping (inout PhoneLinkService.Configuration) -> Void = { _ in }) async -> ChannelWorld? {
        let world = ChannelWorld(log, group, tick: 1_000, adjust: adjust)
        guard await world.startPaired() else {
            log.check("\(label) a phone paired", false)
            await world.stop()
            return nil
        }
        await world.phones[0].simulator.stop()
        return world
    }

    @MainActor static func deliveryFallback(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedThenOff(log, group, "DH1") else { return }
        await sendInitiated(world, "DH1 your reminder")
        let saved = records(world) ?? []
        log.check("DH1 a Briglia-initiated text for the app chat is supervised: one durable record, class `initiated`, deadline 10 minutes after it was written, the phone and its number, not handed",
                  saved.count == 1 && saved.first?.kind == "initiated" && saved.first.map { $0.deadline == $0.at / 1000 + 600 } == true
                      && saved.first?.phones.count == 1 && saved.first?.handed == false && saved.first?.text == "DH1 your reminder",
                  "\(saved)")
        let published = await world.service.relayStatus()?.counters.published ?? -1
        await lookAfter(world, 590)
        log.check("DH2 before the deadline nothing is handed to Telegram", world.store.fallbacks.isEmpty,
                  "\(world.store.fallbacks) published \(published) \(world.service.delivery.counts)")
        await lookAfter(world, 11)
        let mark = PhoneDelivery.fallbackMark
        log.check("DH3 at the deadline, no phone having acknowledged it, it is handed to Telegram once, marked “\(mark)”, and its record is gone",
                  world.store.fallbacks == ["DH1 your reminder\n\n" + mark] && noRecords(world),
                  "\(world.store.fallbacks) \(records(world) as Any)")
        await lookAfter(world, 900)
        log.check("DH4 never again: later looks hand nothing more", world.store.fallbacks.count == 1, "\(world.store.fallbacks)")

        // Telegram not paired at the deadline: kept, handed once it is.
        world.store.telegramPaired = false
        await sendInitiated(world, "DH5 while Telegram is away")
        await lookAfter(world, 601)
        let waited = world.store.fallbacks.count == 1 && (records(world) ?? []).count == 1
        world.store.telegramPaired = true
        await lookAfter(world, 1)
        log.check("DH5 only with Telegram paired: past the deadline with no Telegram nothing is handed and the record stays; once Telegram is there it is handed once",
                  waited && world.store.fallbacks.last == "DH5 while Telegram is away\n\n" + mark && world.store.fallbacks.count == 2,
                  "\(world.store.fallbacks)")
        await world.stop()

        // Switched off.
        guard let off = await pairedThenOff(log, group, "DH6", adjust: { $0.delivery.fallback = false }) else { return }
        await sendInitiated(off, "DH6 the switch is off")
        await lookAfter(off, 601)
        log.check("DH6 the switch off: nothing is ever handed, and the record is dropped at its deadline",
                  off.store.fallbacks.isEmpty && noRecords(off), "\(off.store.fallbacks)")
        await off.stop()
    }

    @MainActor static func deliveryNotForReplies(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedThenOff(log, group, "DR1") else { return }
        await sendReply(world, "DR1 the answer to your question")
        await lookAfter(world, 601)
        log.check("DR1 a reply to a phone's message is not supervised and never falls back (it waits in the app chat)",
                  noRecords(world) && world.store.fallbacks.isEmpty, "\(world.store.fallbacks)")
        // Notices the host writes itself (a pairing notice, a file it
        // could not send) are not handed to the channel's send: not
        // supervised either.
        world.service.notifyPhones("DR2 a phone was paired", except: nil)
        world.service.tickForTesting()
        await lookAfter(world, 601)
        log.check("DR2 a security notice the host writes for the phones is not supervised (Telegram gets its own copy)",
                  world.store.fallbacks.isEmpty, "\(world.store.fallbacks)")
        await world.stop()

        // Picked up: the phone is on and acknowledges.
        let on = ChannelWorld(log, group, tick: 1_000, adjust: { _ in })
        guard await on.startPaired() else { log.check("DR3 a phone paired", false); await on.stop(); return }
        await sendInitiated(on, "DR3 seen in time")
        let shown = await transportEventually(10) { on.shown().contains("DR3 seen in time") }
        _ = await transportEventually(10) { on.service.snapshot().devices.first.map { $0.acknowledged >= $0.counter } == true }
        await lookAfter(on, 601)
        log.check("DR3 a text a phone acknowledged before the deadline is not handed; its record is dropped as picked up",
                  shown && on.store.fallbacks.isEmpty && on.service.delivery.counts.pickedUp == 1 && noRecords(on),
                  "\(on.store.fallbacks) \(on.service.delivery.counts)")
        await on.stop()
    }

    @MainActor static func deliveryRestart(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedThenOff(log, group, "DS1") else { return }
        await sendInitiated(world, "DS1 written before a restart")
        world.clock.advance(seconds: 300)
        await world.restart()
        await lookAfter(world, 1)
        let before = world.store.fallbacks.isEmpty && (records(world) ?? []).count == 1
        await lookAfter(world, 300)
        log.check("DS1 a restart before the deadline: the record is read back, nothing is handed early, and it is handed once at the deadline",
                  before && world.store.fallbacks == ["DS1 written before a restart\n\n" + PhoneDelivery.fallbackMark], "\(world.store.fallbacks)")

        await sendInitiated(world, "DS2 the process was down past the deadline")
        await world.service.stop()
        world.clock.advance(seconds: 700)
        await world.restart()
        await lookAfter(world, 1)
        log.check("DS2 a restart after the deadline: handed once at the first look of the new process",
                  world.store.fallbacks.filter { $0.hasPrefix("DS2 ") }.count == 1, "\(world.store.fallbacks)")
        await lookAfter(world, 700)
        log.check("DS3 and not again after another restart", world.store.fallbacks.filter { $0.hasPrefix("DS2 ") }.count == 1)
        await world.restart()
        await lookAfter(world, 1)
        log.check("DS3b (the second restart hands nothing)", world.store.fallbacks.filter { $0.hasPrefix("DS2 ") }.count == 1, "\(world.store.fallbacks)")
        await world.stop()
    }

    @MainActor static func deliveryCrash(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedThenOff(log, group, "DC1") else { return }
        await sendInitiated(world, "DC1 the attempt cannot be saved")
        world.service.delivery.files.failSavesForTesting(of: deliveryRecordFile)
        // One look (no suspension between it and the reading).
        world.clock.advance(seconds: 601)
        world.service.tickForTesting()
        let notYet = world.store.fallbacks.isEmpty && world.service.delivery.counts.notHanded >= 1
        world.service.tickForTesting()
        log.check("DC1 the attempt is recorded before the hand-over: a save that fails hands nothing; the next look records it and hands it once",
                  notYet && world.store.fallbacks.count == 1, "\(world.store.fallbacks) \(world.service.delivery.counts)")

        // A crash between the record and the hand-over: the file says
        // "handed" and nothing was handed. Never handed after the start.
        await sendInitiated(world, "DC2 crash after the record")
        await world.service.stop()
        if var document = try? JSONDecoder().decode(PhoneDeliveryDocument.self, from: world.fileBytes(deliveryRecordFile) ?? Data()) {
            for index in document.records.indices { document.records[index].handed = true }
            _ = PhoneSideFiles(directory: world.directory).save(document, deliveryRecordFile)
        }
        world.clock.advance(seconds: 700)
        await world.restart()
        await lookAfter(world, 1)
        log.check("DC2 at most once: a record that says “handed” (a crash after the attempt was saved) is dropped at the start and never handed",
                  world.store.fallbacks.count == 1 && world.service.delivery.counts.droppedHanded == 1 && noRecords(world),
                  "\(world.store.fallbacks) \(world.service.delivery.counts)")

        // The record cannot be saved: the text is not supervised (counted);
        // the phone's copy is still written.
        world.service.delivery.files.failSavesForTesting(of: deliveryRecordFile)
        let counter = world.service.snapshot().devices.first?.counter ?? -1
        await sendInitiated(world, "DC3 no record")
        log.check("DC3 a record that cannot be saved leaves the text unsupervised (counted) and still written for the phone",
                  world.service.delivery.counts.unsupervised == 1 && (world.service.snapshot().devices.first?.counter ?? -1) == counter + 1,
                  "\(world.service.delivery.counts)")
        // The file cannot be read (not what this build wrote): nothing is
        // supervised, nothing handed, nothing dropped; doctor says so.
        await world.service.stop()
        try? Data("not a record file".utf8).write(to: world.directory.appendingPathComponent(deliveryRecordFile))
        await world.restart()
        await sendInitiated(world, "DC4 unreadable")
        await lookAfter(world, 601)
        log.check("DC4 a record file that cannot be read is never taken for empty: nothing is supervised or handed while it is so, and it is not overwritten",
                  world.service.delivery.records == nil && world.store.fallbacks.count == 1 && world.service.delivery.counts.unsupervised >= 1
                      && world.fileBytes(deliveryRecordFile) == Data("not a record file".utf8),
                  "\(world.service.delivery.counts)")
        await world.stop()
    }

    @MainActor static func deliveryWipe(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedThenOff(log, group, "DW1") else { return }
        await sendInitiated(world, "DW1 deleted user data")
        let wiped = world.service.wipe() == .taken
        // (Read in the same step as the wipe: no look came between.)
        let removedWithIt = noRecords(world)
        await lookAfter(world, 601)
        log.check("DW1 `/deleteuserdata`: a text written before the wipe never falls back after it (its record is removed in the wipe itself)",
                  wiped && removedWithIt && world.store.fallbacks.isEmpty && noRecords(world), "\(world.store.fallbacks)")
        // A record of an older generation that stayed (its removal failed).
        await sendInitiated(world, "DW2 stays in the file")
        world.service.delivery.files.failSavesForTesting(of: deliveryRecordFile)
        let again = world.service.wipe() == .taken
        // (Read back: the next process loads the record file the failed
        // removal left, so the generation is what keeps it from falling back.)
        let stayed = records(world)?.contains { $0.text.hasPrefix("DW2 ") } == true
        await world.restart()
        let loaded = world.service.delivery.records?.contains { $0.text.hasPrefix("DW2 ") } == true
        await lookAfter(world, 601)
        log.check("DW2 a record of before a wipe that stayed in the file (its removal failed) is read back by the next process and dropped by its generation, never handed",
                  again && stayed && loaded && world.store.fallbacks.isEmpty && world.service.delivery.records?.contains { $0.text.hasPrefix("DW2 ") } == false,
                  "stayed \(stayed) loaded \(loaded) \(world.store.fallbacks)")
        let reset = world.service.reset() == .taken
        log.check("DW3 a reset of the phone link removes the supervisor's files (records, push registrations, relay state)",
                  reset && PhoneSideFiles.all.allSatisfy { world.fileBytes($0) == nil }, "\(world.filesInDirectory())")
        await world.stop()
    }

    /// The 2-minute rule: no relay accepted it.
    @MainActor static func deliveryEarly(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedThenOff(log, group, "DE1") else { return }
        await world.relaysDown()
        await transportPause(0.3)
        await sendInitiated(world, "DE1 no relay takes it", waitForRelay: false)
        await lookAfter(world, 121)
        _ = await transportEventually(5) {
            world.service.tickForTesting()
            return !world.store.fallbacks.isEmpty
        }
        log.check("DE1 a Briglia-initiated text that no relay accepted within 2 minutes falls back then, once, without waiting 10 minutes",
                  world.store.fallbacks == ["DE1 no relay takes it\n\n" + PhoneDelivery.fallbackMark] && world.service.delivery.counts.early == 1,
                  "\(world.store.fallbacks) \(world.service.delivery.counts)")
        await world.stop()

        // A relay takes it: no early fallback (a world whose relay never
        // went down).
        guard let taking = await pairedThenOff(log, group, "DE2") else { return }
        await sendInitiated(taking, "DE2 a relay takes it", waitForRelay: false)
        let taken = await relayAccepted(taking)
        await lookAfter(taking, 121)
        await transportPause(0.5)
        taking.service.tickForTesting()
        let notEarly = taking.store.fallbacks.isEmpty
        await lookAfter(taking, 480)
        log.check("DE2 a text a relay accepted does not fall back early; with no phone acknowledging it, it falls back at 10 minutes",
                  taken && notEarly && taking.store.fallbacks.filter { $0.hasPrefix("DE2 ") }.count == 1 && taking.service.delivery.counts.early == 0,
                  "\(taking.store.fallbacks) taken \(taken) \(taking.service.delivery.counts)")
        await taking.stop()
    }
}
