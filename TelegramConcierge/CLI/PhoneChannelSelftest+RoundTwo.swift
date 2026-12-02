import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11, Codex round 2 (review at b352df64, private-docs 5f3ff05d):
// R2-1 an uncertain later relay change keeps an earlier unfinished migration
// (RU6, RU6b, RU7, RU8); R2-2 the farewell retention from the link's removal
// records, at every pass (RK8–RK11b); R2-3 a committed text read back after an
// outbox-save error gets its one supervision record (SF6–SF9). Each check
// states the required behaviour.

extension PhoneChannelSelftest {
    // MARK: R2-1, host-relays

    enum SecondChange { case unreadable, unreadableRestart, failedRollback }

    /// P on A alone, off; A down during every publish. A → B succeeds (B
    /// accepts the announcement; P still knows only A). Then B → C fails:
    /// - RU6: its list save fails before the file changed and the file is
    ///   then unreadable (not known);
    /// - RU6b: the same with a restart while unreadable;
    /// - RU7: its list save fails before the file changed, the file reads B
    ///   back, and the rollback of the relay state fails too.
    /// Once the list reads B: A is still kept, the waiting announcement
    /// names exactly the saved list (B) with a version higher than any
    /// before (also on disk). Then A comes back: P adopts B while A is still
    /// kept, and only after that does A leave the kept addresses.
    @MainActor static func relaysSecondUncertainChange(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ mode: SecondChange,
                                                       forcedOrder: Bool = false) async {
        var id: String
        switch mode {
        case .unreadable: id = "RU6"
        case .unreadableRestart: id = "RU6b"
        case .failedRollback: id = "RU7"
        }
        if forcedOrder { id += "f" }
        guard let world = await pairedOnFirst(log, group, id, manualTicks: true) else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        let phone = world.phones[0]
        await phone.simulator.stop()
        await world.servers[0].pauseListening()
        await world.servers[0].dropConnections()
        let first = world.service.changeRelays(.reset, defaults: [b])
        for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.1) }
        await world.startRelays(1)
        let c = world.addresses[2]
        switch mode {
        case .unreadable, .unreadableRestart:
            world.disk.failNextSaveForTesting(of: PhoneLinkDisk.relaysFileName, .before, thenUnreadable: true)
        case .failedRollback:
            world.disk.failNextSaveForTesting(of: PhoneLinkDisk.relaysFileName, .before)
            world.service.delivery.files.failSavesForTesting(of: PhoneSideFiles.relayStateFileName, skip: 1)
        }
        let second = world.service.changeRelays(.reset, defaults: [c])
        let attempted = relayState(world)?.version ?? 0
        await transportPause(0.3)
        if mode == .unreadableRestart { await world.restart() }
        if mode != .failedRollback { world.disk.setUnreadableForTesting(PhoneLinkDisk.relaysFileName, false) }
        let recovered = await roundOneRecover(world)
        for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.1) }
        let settled = relayState(world)
        let keptA = roundOneHas(settled?.kept.map(\.address), a)
        let names = settled?.announcement.map { $0.set.map(roundOneCanonical) } == world.service.relayList?.map(roundOneCanonical)
            && settled?.announcement.map { $0.set.map(roundOneCanonical) } == [roundOneCanonical(b)]
        let higher = (settled?.announcement?.version ?? 0) > attempted && (settled?.version ?? 0) > attempted
        let expected: Bool
        switch mode {
        case .unreadable, .unreadableRestart: expected = second == .failure(.notKnown)
        case .failedRollback: expected = second == .failure(.storage)
        }
        try? await world.servers[0].resumeListening()
        await phone.simulator.start()
        let (told, keptWhenAdopted, dropped) = await adoptedThenDropped(world, phone, a: a, b: b, forcedOrder: forcedOrder)
        let never = !adopted(phone).contains { $0.map(roundOneCanonical) == [roundOneCanonical(c)] }
        var what: String
        switch mode {
        case .unreadable: what = "its list save failed before the file changed, the file unreadable (not known)"
        case .unreadableRestart: what = "as RU6 with a restart while unreadable"
        case .failedRollback: what = "its list save failed before the file changed, the file read B back, and the rollback of the relay state failed too"
        }
        if forcedOrder { what += "; forced order: no tick from P's adoption of B until the host has taken P's acknowledgement" }
        log.check("\(id) A → B done (P, off, knows only A; A down during the publishes), then B → C: \(what). Once the list reads B: A still kept, the announcement names exactly the saved list with a higher version (on disk); A back: P adopts B while A is kept, never C, and only then A leaves the kept addresses",
                  first == .success([b]) && expected && recovered && keptA && names && higher && told && keptWhenAdopted && dropped && never,
                  "first \(first) second \(second) recovered \(recovered) keptA \(keptA) names \(names) higher \(higher) (\(attempted)→\(settled?.version ?? -1)) told \(told) keptWhenAdopted \(keptWhenAdopted) dropped \(dropped) never \(never) adopted \(adopted(phone)) state \(String(describing: settled))")
        await world.stop()
    }

    /// RU8: as RU6 with a second phone Q on A, online for A → B (A up then)
    /// and acknowledging it; P, off, did not. A then goes down. A stays kept
    /// until P adopted B; Q only ever adopts B (the announcement made again
    /// names B, never C).
    @MainActor static func relaysSecondUncertainChangeTwoPhones(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedOnFirst(log, group, "RU8", manualTicks: true) else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        let phone = world.phones[0]
        let q = world.makePhone()
        world.phones.append(q)
        await q.simulator.start()
        guard case .success(let code) = world.service.pairingOffer(relays: [a], name: "Bree"),
              (try? await q.simulator.pair(payload: code)) != nil,
              await transportEventually(10, {
                  world.service.tickForTesting()
                  return await q.simulator.snapshot().reconciled
              }) else {
            log.check("RU8p a second phone paired on the first relay", false)
            await world.stop()
            return
        }
        await phone.simulator.stop()
        let first = world.service.changeRelays(.reset, defaults: [b])
        let qAdopted = await transportEventually(Double(AssistantLink.resendSeconds) + 15) {
            world.service.tickForTesting()
            return adopted(q).last.map { $0.map(roundOneCanonical) } == [roundOneCanonical(b)]
        }
        await world.servers[0].pauseListening()
        await world.servers[0].dropConnections()
        let pending = await transportEventually(10) {
            world.service.tickForTesting()
            return relayState(world)?.announcement != nil && roundOneHas(relayState(world)?.kept.map(\.address), a)
        }
        await world.startRelays(1)
        let c = world.addresses[2]
        world.disk.failNextSaveForTesting(of: PhoneLinkDisk.relaysFileName, .before, thenUnreadable: true)
        let second = world.service.changeRelays(.reset, defaults: [c])
        await transportPause(0.3)
        world.disk.setUnreadableForTesting(PhoneLinkDisk.relaysFileName, false)
        let recovered = await roundOneRecover(world)
        for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.1) }
        let keptA = roundOneHas(relayState(world)?.kept.map(\.address), a)
        try? await world.servers[0].resumeListening()
        await phone.simulator.start()
        let (told, keptWhenAdopted, dropped) = await adoptedThenDropped(world, phone, a: a, b: b)
        let qOnlyB = adopted(q).allSatisfy { $0.map(roundOneCanonical) == [roundOneCanonical(b)] }
        log.check("RU8 as RU6 with Q (on A, online for A → B) having acknowledged it and P not, A down afterwards: A stays kept until P adopted B, then leaves; Q only ever adopts B",
                  first == .success([b]) && qAdopted && pending && second == .failure(.notKnown) && recovered && keptA && told && keptWhenAdopted && dropped && qOnlyB,
                  "first \(first) qAdopted \(qAdopted) pending \(pending) second \(second) recovered \(recovered) keptA \(keptA) told \(told) keptWhenAdopted \(keptWhenAdopted) dropped \(dropped) q \(adopted(q)) state \(String(describing: relayState(world)))")
        await world.stop()
    }

    /// RU6–RU8, "P adopts B while A is kept, and only then A leaves" (Codex
    /// RU review, 2026-12-01). These worlds are made with `manualTicks`: the
    /// host's ticker is set to an hour, so its relay upkeep (the only place
    /// an announced address is dropped besides `changeRelays`) runs only in
    /// the test's `tickForTesting()`, on the main actor, where the host also
    /// takes the phones' acknowledgements. Each pass reads A's state just
    /// before and just after the tick; at the tick where A leaves, it notes
    /// whether A was kept just before and whether P's saved link (its
    /// `app-link.json`) already names B. P saves B before it queues the
    /// acknowledgement that lets A go (`PhoneLink.swift` ~778), so a correct
    /// host passes whatever the timing; a host that drops A before P has B
    /// is seen at that very tick. Ends when P reported adopting B and A is
    /// gone.
    ///
    /// `forcedOrder` (RU6f): the interleaving that made the earlier checks
    /// fail falsely, forced: ticks only until P's saved link names B (read
    /// before each tick), then no tick until the host has taken P's
    /// acknowledgement of the announcement, so the next pass is the first
    /// one after it.
    @MainActor static func adoptedThenDropped(_ world: ChannelWorld, _ phone: TransportPhone, a: String, b: String,
                                              forcedOrder: Bool = false) async -> (told: Bool, droppedAfterAdoption: Bool, dropped: Bool) {
        let wait = 2 * (Double(AssistantLink.resendSeconds) + 15)
        func keptA() -> Bool { roundOneHas(relayState(world)?.kept.map(\.address), a) }
        if forcedOrder {
            guard await transportEventually(wait, {
                if phoneHas(phone, b) { return true }
                world.service.tickForTesting()
                return false
            }) else { return (false, false, false) }
            // No tick until the host has taken the acknowledgement of every
            // phone the announcement went to (its counter for that phone at
            // or past the announcement's number): the next pass is then the
            // first one after the acknowledgement.
            guard await transportEventually(10, { acknowledgedByAll(world) }) else { return (false, false, false) }
        }
        var atDrop: Bool?
        let done = await transportEventually(wait) {
            // Both read before the tick, in this one synchronous main-actor
            // section (Codex RU round 2): a phone save after the tick cannot
            // make an early drop look like a drop after adoption.
            let before = keptA()
            let hadB = phoneHas(phone, b)
            world.service.tickForTesting()
            let after = keptA()
            if atDrop == nil, !after { atDrop = before && hadB }
            return !after && adopted(phone).last.map({ $0.map(roundOneCanonical) }) == [roundOneCanonical(b)]
        }
        let told = adopted(phone).contains { $0.map(roundOneCanonical) == [roundOneCanonical(b)] }
        return (told, atDrop == true, done)
    }

    /// Every phone the waiting announcement went to has acknowledged it at
    /// the host (the host's own rule: `PhoneLinkService.settled`).
    @MainActor static func acknowledgedByAll(_ world: ChannelWorld) -> Bool {
        guard let phones = relayState(world)?.announcement?.phones, !phones.isEmpty else { return false }
        let devices = world.service.snapshot().devices
        return phones.allSatisfy { recipient in
            guard let device = devices.first(where: { LinkText.same($0.key.hex, recipient.key) && $0.pairingGeneration == recipient.pairing })
            else { return false }
            return PhoneLinkService.settled(device) >= recipient.number
        }
    }

    /// The relay set P's saved link names now (`app-link.json`), read from
    /// its store as written.
    static func phoneHas(_ phone: TransportPhone, _ address: String) -> Bool {
        guard case .bytes(let bytes) = phone.store.disk.load(.app),
              let object = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
              let relays = object["relays"] as? [String] else { return false }
        return relays.map(roundOneCanonical) == [roundOneCanonical(address)]
    }

    // MARK: R2-2, host-relays

    /// Two phones on A; X removed, then A → B (A a farewell address for X,
    /// announced to P); returns the world with both phones off, P paired.
    @MainActor static func relaysRemovedThenChanged(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ id: String, removeFirst: Bool = true)
        async -> (world: ChannelWorld, p: TransportPhone, changed: Result<[String], PhoneLinkService.RelayRefusal>)? {
        guard let world = await pairedOnFirst(log, group, id) else { return nil }
        let a = world.addresses[0], b = world.addresses[1]
        let first = world.phones[0]
        let firstKey = world.service.snapshot().devices.first?.key
        let second = world.makePhone()
        world.phones.append(second)
        await second.simulator.start()
        guard case .success(let code) = world.service.pairingOffer(relays: [a], name: "Bree"),
              (try? await second.simulator.pair(payload: code)) != nil,
              await transportEventually(10, { await second.simulator.snapshot().reconciled }) else {
            log.check("\(id)p a second phone paired on the first relay", false)
            await world.stop()
            return nil
        }
        await first.simulator.stop()
        await second.simulator.stop()
        if removeFirst {
            guard let firstKey, world.service.unpair(firstKey, erase: false) == .taken else {
                log.check("\(id)p the first phone removed", false)
                await world.stop()
                return nil
            }
        }
        let changed = world.service.changeRelays(.reset, defaults: [b])
        return (world, removeFirst ? second : first, changed)
    }

    /// RK8: the RK6 setup; the relay-state save of P's removal (29 days
    /// after the change, remove and erase) fails and A is down. Two days
    /// later A is still kept, and P back on A is told it was removed.
    @MainActor static func relaysFailedExtension(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let (world, p, changed) = await relaysRemovedThenChanged(log, group, "RK8") else { return }
        let a = world.addresses[0]
        world.clock.advance(seconds: 29 * 86_400)
        world.service.tickForTesting()
        await world.servers[0].pauseListening()
        await world.servers[0].dropConnections()
        guard let key = world.service.snapshot().devices.first?.key else {
            log.check("RK8p the second phone still paired", false)
            await world.stop()
            return
        }
        world.service.delivery.files.failSavesForTesting(of: PhoneSideFiles.relayStateFileName)
        let removed = world.service.unpair(key, erase: true)
        for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.1) }
        world.clock.advance(seconds: 2 * 86_400)
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        let state = relayState(world)
        let kept = roundOneHas(state?.kept.map(\.address), a)
        try? await world.servers[0].resumeListening()
        await p.simulator.start()
        let told = await transportEventually(40) {
            world.service.tickForTesting()
            return p.reports.reports.contains { if case .unpaired = $0 { return true } else { return false } }
        }
        let up = world.service.snapshot().relaysUp
        let count = world.service.snapshot().relayCount
        let phoneUp = await p.simulator.snapshot().relaysUp
        log.check("RK8 X removed, then A → B; the relay-state save of P's removal (29 days after the change, remove and erase) fails, A down: two days later A is still kept, and P back on A is told it was removed",
                  changed == .success([world.addresses[1]]) && removed == .taken && kept && told,
                  "changed \(changed) removed \(removed) kept \(kept) told \(told) up \(up)/\(count) phoneUp \(phoneUp) reports \(p.reports.reports.suffix(4)) state \(String(describing: state))")
        await world.stop()
    }

    /// RK9: P and Q on A, A → B (A announced, its own 30 days), Q never
    /// acknowledges; 20 days later C is added (a new announcement, pending
    /// for Q past A's 30 days); P removed 29 days after the first change:
    /// two days later, with the announcement still pending and A's own time
    /// passed, A is still kept for P.
    /// RK11 (no leak): once P's removal record has ended (30 days from it),
    /// the next upkeep lets A go.
    @MainActor static func relaysPendingAtExpiry(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let (world, p, changed) = await relaysRemovedThenChanged(log, group, "RK9", removeFirst: false) else { return }
        let a = world.addresses[0]
        world.clock.advance(seconds: 20 * 86_400)
        world.service.tickForTesting()
        await world.startRelays(1)
        let added = world.service.changeRelays(.add(world.addresses[2]), defaults: [world.addresses[1]])
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        world.clock.advance(seconds: 9 * 86_400)
        world.service.tickForTesting()
        let pHex = await p.simulator.snapshot().device
        guard let pKey = world.service.snapshot().devices.first(where: { LinkText.same($0.key.hex, pHex ?? "") })?.key,
              world.service.unpair(pKey, erase: true) == .taken else {
            log.check("RK9p P removed", false)
            await world.stop()
            return
        }
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        world.clock.advance(seconds: 2 * 86_400)
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        let state = relayState(world)
        let kept = roundOneHas(state?.kept.map(\.address), a)
        let pending = state?.announcement != nil
        log.check("RK9 P and Q on A, A → B, Q never acknowledges; C added 20 days later (pending past A's own 30 days); P removed 29 days after the first change: two days later, the announcement pending and A's own time passed, A is still kept for P",
                  changed == .success([world.addresses[1]]) && (try? added.get()) != nil && pending && kept,
                  "changed \(changed) added \(added) pending \(pending) kept \(kept) state \(String(describing: state))")
        world.clock.advance(seconds: 28 * 86_400)
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        let after = relayState(world)
        let gone = !(after?.kept.contains { $0.reason == "farewell" } ?? true)
        log.check("RK11 once P's removal record has ended (30 days after the removal), the next upkeep drops the farewell addresses (no leak)",
                  gone, "state \(String(describing: after))")
        await world.stop()
    }

    /// RK10 (fail closed): the RK6 setup, P removed 29 days after the
    /// change; then a restart with the link's pairings file unreadable and
    /// the clock past the change's 30 days: nothing is let go while the
    /// removal records cannot be read, and A is still kept once they can.
    /// RK11b: the same world past P's removal record, after a restart: the
    /// first upkeep drops the farewell addresses.
    @MainActor static func relaysRemovalUnreadable(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let (world, _, changed) = await relaysRemovedThenChanged(log, group, "RK10") else { return }
        let a = world.addresses[0]
        world.clock.advance(seconds: 29 * 86_400)
        world.service.tickForTesting()
        guard let key = world.service.snapshot().devices.first?.key, world.service.unpair(key, erase: true) == .taken else {
            log.check("RK10p P removed", false)
            await world.stop()
            return
        }
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        let pairings = LinkFile.pairings.rawValue
        world.disk.setUnreadableForTesting(pairings, true)
        await world.restart()
        world.clock.advance(seconds: 2 * 86_400)
        for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.1) }
        let whileUnreadable = roundOneHas(relayState(world)?.kept.map(\.address), a)
        world.disk.setUnreadableForTesting(pairings, false)
        let recovered = await transportEventually(10) {
            world.service.tickForTesting()
            return world.service.snapshot().pause == nil && world.service.snapshot().devices.isEmpty && world.service.relayList != nil
        }
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        let readable = roundOneHas(relayState(world)?.kept.map(\.address), a)
        log.check("RK10 the removal records unreadable (a restart with the pairings file unreadable, the clock past the change's 30 days): nothing is let go while they cannot be read; once they can, A is still kept for P (removed 29 days after the change)",
                  changed == .success([world.addresses[1]]) && whileUnreadable && recovered && readable,
                  "changed \(changed) whileUnreadable \(whileUnreadable) recovered \(recovered) readable \(readable) state \(String(describing: relayState(world)))")
        world.clock.advance(seconds: 28 * 86_400)
        await world.restart()
        _ = await transportEventually(10) {
            world.service.tickForTesting()
            return world.service.snapshot().pause == nil && world.service.relayList != nil
        }
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        let after = relayState(world)
        let gone = !(after?.kept.contains { $0.reason == "farewell" } ?? true)
        log.check("RK11b the same past P's removal record, after a restart: the first upkeep drops the farewell addresses (no leak)",
                  gone, "state \(String(describing: after))")
        await world.stop()
    }

    // MARK: R2-3, host-delivery

    enum ReadBack { case direct, narrowed, unreadable, restart }

    /// A Briglia-initiated text whose outbox save fails after the file was
    /// written. Exactly one supervision record (also after the later
    /// recovery passes, and after a restart), and one fallback to Telegram
    /// once 10 minutes pass with no pickup:
    /// - SF6: read back written (two phones);
    /// - SF7: the narrowed kept text of SF1, its final post failing so;
    /// - SF8: the file unreadable after the failure (the undetermined send,
    ///   found written by the recovery: a control);
    /// - SF9: as SF6 with a restart after the record was made.
    @MainActor static func deliveryReadBackSupervised(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ mode: ReadBack) async {
        let id: String
        switch mode {
        case .direct: id = "SF6"
        case .narrowed: id = "SF7"
        case .unreadable: id = "SF8"
        case .restart: id = "SF9"
        }
        let world = ChannelWorld(log, group, tick: 3_600_000)
        guard await world.startPaired(), await world.pairPhone() else {
            log.check("\(id)p two phones paired", false)
            await world.stop()
            return
        }
        world.phones[0].store.failStores(1_000)
        world.phones[1].store.failStores(1_000)
        let text = "\(id) a reminder whose outbox save failed after the write"
        var third = true
        switch mode {
        case .narrowed:
            world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .before)
            await sendInitiated(world, text, waitForRelay: false)
            third = await world.pairPhone()
            world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .after)
            _ = await transportEventually(15) {
                world.service.tickForTesting()
                return world.outboxHolds(text) && world.service.snapshot().heldSends == 0
            }
        case .unreadable:
            world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .after, thenUnreadable: true)
            await sendInitiated(world, text, waitForRelay: false)
            await transportPause(0.3)
            world.disk.setUnreadableForTesting(LinkFile.outbox.rawValue, false)
        case .direct, .restart:
            world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .after)
            await sendInitiated(world, text, waitForRelay: false)
        }
        _ = await roundOneRecover(world)
        for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.05) }
        let written = world.outboxHolds(text)
        let supervising = records(world)?.filter { $0.text == text } ?? []
        if mode == .restart {
            await world.restart()
            _ = await roundOneRecover(world)
            for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.05) }
        }
        let afterward = records(world)?.filter { $0.text == text } ?? []
        await world.phones[0].simulator.stop()
        await world.phones[1].simulator.stop()
        await lookAfter(world, 601)
        await lookAfter(world, 1)
        await lookAfter(world, 1)
        let handed = world.store.fallbacks.filter { $0.hasPrefix(text) }
        let what: String
        switch mode {
        case .direct: what = "read back written"
        case .narrowed: what = "the kept text narrowed to its two phones after a third paired, its final post failing so"
        case .unreadable: what = "the file then unreadable (found written by the recovery; a control)"
        case .restart: what = "read back written, a restart after the record was made"
        }
        log.check("\(id) a Briglia-initiated text whose outbox save fails after the write (\(what)): exactly one supervision record (also after the recovery passes\(mode == .restart ? " and the restart" : "")), and one fallback once 10 minutes pass with no pickup",
                  third && written && supervising.count == 1 && afterward.count == 1 && handed.count == 1,
                  "third \(third) written \(written) records \(supervising.map { $0.phones.count }) afterward \(afterward.count) handed \(handed.count)")
        await world.stop()
    }
}
