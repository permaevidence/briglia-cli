import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11, Codex round 1 (review at 2ff5abef, private-docs b35725ed):
// R1 an uncertain relay-list write (RU), R2 a removal after a relay change
// (RK), R3 a kept text split among phones (SF), R4 the wake deadline of an
// older entry (PW). Each check states the required behaviour.

extension PhoneChannelSelftest {
    static func roundOneCanonical(_ address: String) -> String { (try? RelayEndpoint(loopback: address).text) ?? address }

    static func roundOneHas(_ list: [String]?, _ address: String) -> Bool {
        list?.contains { roundOneCanonical($0) == roundOneCanonical(address) } == true
    }

    /// The host recovers from a failed save (ticks until it is usable and
    /// its relay list is readable).
    @MainActor static func roundOneRecover(_ world: ChannelWorld) async -> Bool {
        await transportEventually(10) {
            world.service.tickForTesting()
            return world.service.snapshot().pause == nil && world.service.relayList != nil
        }
    }

    // MARK: R1, host-relays

    enum UncertainWrite { case afterReadable, afterUnreadable, afterUnreadableRestart, beforeUnreadable }

    /// A relay change whose save of the list fails. The phone is paired on
    /// the old relay A alone and is off; the change resets to B.
    /// - RU1: the save replaced the file (it reads back B): the change took
    ///   effect, it is said so, and the phone is told B on A and adopts it.
    /// - RU2: the save replaced the file and it cannot be read back: the
    ///   outcome is not known; A stays kept and B stays
    ///   announced (the union) until the file can be read; it then says B,
    ///   and the phone adopts B.
    /// - RU4: as RU2 with a restart while the file cannot be read.
    /// - RU3: the save failed before the file changed and the file cannot
    ///   be read back: not known, the union, then the file says A: settled
    ///   back (A alone, nothing announced, nothing kept) and the phone is
    ///   still reached on A.
    @MainActor static func relaysUncertainWrite(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ mode: UncertainWrite) async {
        let id: String
        switch mode {
        case .afterReadable: id = "RU1"
        case .afterUnreadable: id = "RU2"
        case .afterUnreadableRestart: id = "RU4"
        case .beforeUnreadable: id = "RU3"
        }
        guard let world = await pairedOnFirst(log, group, id) else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        let phone = world.phones[0]
        await phone.simulator.stop()
        let unreadable = mode != .afterReadable
        world.disk.failNextSaveForTesting(of: PhoneLinkDisk.relaysFileName, mode == .beforeUnreadable ? .before : .after, thenUnreadable: unreadable)
        let changed = world.service.changeRelays(.reset, defaults: [b])
        var union = true
        if unreadable {
            await transportPause(0.3)
            for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.05) }
            let state = relayState(world)
            union = changed == .failure(.notKnown) && roundOneHas(state?.kept.map(\.address), a)
                && state?.announcement.map { roundOneHas($0.set, b) } == true
            if mode == .afterUnreadableRestart { await world.restart() }
            world.disk.setUnreadableForTesting(PhoneLinkDisk.relaysFileName, false)
        }
        let recovered = await roundOneRecover(world)
        let label: String
        switch mode {
        case .beforeUnreadable:
            // Settled back to the old list.
            _ = await transportEventually(5) {
                world.service.tickForTesting()
                return relayState(world)?.announcement == nil
            }
            let state = relayState(world)
            let back = world.service.relayList.map { $0.map(roundOneCanonical) } == [roundOneCanonical(a)]
                && state?.announcement == nil && state?.kept.isEmpty == true
            await phone.simulator.start()
            _ = await transportEventually(10) { await phone.simulator.snapshot().reconciled }
            await sendInitiated(world, "RU3 still on the old relay")
            let reached = await transportEventually(15) { world.shown().contains("RU3 still on the old relay") }
            log.check("RU3 a relay change whose list save failed before the file changed, the file then unreadable: not known, both lists kept in the saved relay state (A kept, B announced) while it cannot be read; once it reads A again the change is settled back (A alone, nothing announced or kept) and the phone is still reached on A",
                      union && recovered && back && reached,
                      "changed \(changed) union \(union) recovered \(recovered) back \(back) reached \(reached) state \(String(describing: state))")
            await world.stop()
            return
        case .afterReadable:
            label = "RU1 a relay change whose list save failed after the file was replaced, the file reading back the new list: the change took effect and is said so; the phone, on the old relay alone, is told the new set there and adopts it"
        case .afterUnreadable:
            label = "RU2 a relay change whose list save failed after the file was replaced, the file then unreadable: not known (never \u{201c}nothing was changed\u{201d}), the old relay kept and the new set announced in the saved relay state while it cannot be read (Codex S11 round 2: the state, not connections); once it reads the new list the phone is told it on the old relay and adopts it"
        case .afterUnreadableRestart:
            label = "RU4 as RU2, with a restart while the file cannot be read: the kept relay and the waiting announcement are on disk; the phone adopts the new set"
        }
        let said = mode == .afterReadable ? changed == .success([b]) : true
        await phone.simulator.start()
        let told = await transportEventually(Double(AssistantLink.resendSeconds) + 15) {
            world.service.tickForTesting()
            return adopted(phone).last.map { $0.map(roundOneCanonical) } == [roundOneCanonical(b)]
        }
        log.check(label, said && union && recovered && told,
                  "changed \(changed) union \(union) recovered \(recovered) told \(told) adopted \(adopted(phone)) state \(String(describing: relayState(world)))")
        await world.stop()
    }

    // MARK: R2, host-relays

    /// A relay change, then the phone that knows only the old relay is
    /// removed (remove and erase). RK1 the old relay stays kept and dialled
    /// for the removal; RK2 the phone back on it is told it was removed
    /// although the first farewell could only go out on the new relay; RK3
    /// that retention survives a restart and a later relay change.
    @MainActor static func relaysChangeThenRemove(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedOnFirst(log, group, "RK1") else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        let phone = world.phones[0]
        await phone.simulator.stop()
        let changed = world.service.changeRelays(.reset, defaults: [b])
        let announced = roundOneHas(relayState(world)?.kept.map(\.address), a)
        await world.servers[0].pauseListening()
        await world.servers[0].dropConnections()
        guard let device = world.service.snapshot().devices.first?.key, world.service.unpair(device, erase: true) == .taken else {
            log.check("RK1p the phone removed", false)
            await world.stop()
            return
        }
        for _ in 0..<5 {
            world.service.tickForTesting()
            await transportPause(0.1)
        }
        let state = relayState(world)
        let kept = roundOneHas(state?.kept.filter { $0.reason == "farewell" }.map(\.address), a)
        let dialled = world.service.snapshot().relayCount == 2
        log.check("RK1 a relay change, then the phone that still knows only the old relay is removed (remove and erase): the old relay stays kept (for the removal) and dialled",
                  changed == .success([b]) && announced && kept && dialled,
                  "changed \(changed) announced \(announced) kept \(kept) relays \(world.service.snapshot().relayCount) state \(String(describing: state))")
        // RK3 first (the phone is still off): a restart, then a later change.
        await world.restart()
        await world.startRelays(1)
        let c = world.addresses[2]
        _ = await transportEventually(10) { world.service.relayList != nil && world.service.snapshot().pause == nil }
        let later = world.service.changeRelays(.add(c), defaults: [b])
        for _ in 0..<5 {
            world.service.tickForTesting()
            await transportPause(0.1)
        }
        let afterLater = relayState(world)
        let stillKept = roundOneHas(afterLater?.kept.filter { $0.reason == "farewell" }.map(\.address), a)
        log.check("RK3 that retention survives a restart and a later relay change (B, then B and C): the old relay is still kept for the removed phone",
                  later == .success([b, roundOneCanonical(c)]) && stillKept,
                  "later \(later) kept \(stillKept) state \(String(describing: afterLater))")
        try? await world.servers[0].resumeListening()
        world.clock.advance(seconds: 31)
        world.service.tickForTesting()
        await phone.simulator.start()
        let told = await transportEventually(20) {
            world.service.tickForTesting()
            return phone.reports.reports.contains { if case .unpaired = $0 { return true } else { return false } }
        }
        log.check("RK2 that phone comes back on its old relay (the first farewell went out on the new relay alone): it is told there that it was removed",
                  told, "\(phone.reports.reports.suffix(4))")
        await world.stop()
    }

    /// Two phones on the old relay; a change; one is removed; the other
    /// acknowledges the new set (the announcement ends): the old relay
    /// stays kept for the removed phone (RK4). And a removal 29 days after
    /// the change: kept for 30 days from the removal, not the change (RK5).
    @MainActor static func relaysRemoveOthersAndBoundary(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedOnFirst(log, group, "RK4") else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        let first = world.phones[0]
        let firstKey = world.service.snapshot().devices.first?.key
        let second = world.makePhone()
        world.phones.append(second)
        await second.simulator.start()
        guard case .success(let code) = world.service.pairingOffer(relays: [a], name: "Bree"),
              (try? await second.simulator.pair(payload: code)) != nil,
              await transportEventually(10, { await second.simulator.snapshot().reconciled }) else {
            log.check("RK4p a second phone paired on the first relay", false)
            await world.stop()
            return
        }
        await first.simulator.stop()
        let changed = world.service.changeRelays(.reset, defaults: [b])
        guard let firstKey, world.service.unpair(firstKey, erase: false) == .taken else {
            log.check("RK4p the first phone removed", false)
            await world.stop()
            return
        }
        // The other phone gets the new set and acknowledges it: the
        // announcement ends.
        let settled = await transportEventually(Double(AssistantLink.resendSeconds) + 15) {
            world.service.tickForTesting()
            return world.service.delivery.relayState?.announcement == nil
        }
        for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
        let kept = roundOneHas(relayState(world)?.kept.filter { $0.reason == "farewell" }.map(\.address), a)
        log.check("RK4 two phones on the old relay, a change, one removed, the other acknowledges the new set (the announcement ends): the old relay stays kept for the removed phone",
                  changed == .success([b]) && settled && kept, "changed \(changed) settled \(settled) kept \(kept) state \(String(describing: relayState(world)))")
        await world.stop()

        // RK5: removal 29 days after the change.
        guard let late = await pairedOnFirst(log, group, "RK5") else { return }
        let (a2, b2) = (late.addresses[0], late.addresses[1])
        await late.phones[0].simulator.stop()
        _ = late.service.changeRelays(.reset, defaults: [b2])
        late.clock.advance(seconds: 29 * 86_400)
        late.service.tickForTesting()
        guard let key = late.service.snapshot().devices.first?.key, late.service.unpair(key, erase: true) == .taken else {
            log.check("RK5p the phone removed", false)
            await late.stop()
            return
        }
        late.clock.advance(seconds: 2 * 86_400)
        for _ in 0..<3 { late.service.tickForTesting(); await transportPause(0.1) }
        let lateKept = roundOneHas(relayState(late)?.kept.map(\.address), a2)
        log.check("RK5 a removal 29 days after the relay change: two days later (past the change's 30 days) the old relay is still kept, for 30 days from the removal",
                  lateKept, "state \(String(describing: relayState(late)))")
        await late.stop()
    }

    /// The backstops of R1 and R2, each observable on its own (the
    /// planted-bug run of 0fed6be9 showed them masked by the main paths):
    /// - RU5: the list becomes unreadable with no failed save (the host is
    ///   not paused): the upkeep settles nothing while it cannot be read
    ///   (the announcement and the kept old relay stay), and once it can be
    ///   read the phone adopts the new set.
    /// - RK6: two phones on the old relay; one (X) is removed, then the
    ///   list changes (the old relay is kept as a farewell address for X,
    ///   for 30 days from the change, and announced to the other, P); P is
    ///   removed 29 days after the change: two days later the old relay is
    ///   still kept, for 30 days from P's removal (the removal itself
    ///   extends the farewell address; nothing else does).
    /// - RK7: the removal's own save of the relay state fails: the next
    ///   upkeep still keeps the old relay for the removed phone (the
    ///   announced address that ends becomes a farewell address).
    @MainActor static func relaysBackstops(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // RU5
        if let world = await pairedOnFirst(log, group, "RU5") {
            let (a, b) = (world.addresses[0], world.addresses[1])
            let phone = world.phones[0]
            await phone.simulator.stop()
            let changed = world.service.changeRelays(.reset, defaults: [b])
            world.disk.setUnreadableForTesting(PhoneLinkDisk.relaysFileName, true)
            for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.1) }
            let paused = world.service.snapshot().pause != nil
            let state = relayState(world)
            let held = roundOneHas(state?.kept.map(\.address), a) && state?.announcement.map { roundOneHas($0.set, b) } == true
            world.disk.setUnreadableForTesting(PhoneLinkDisk.relaysFileName, false)
            await phone.simulator.start()
            let told = await transportEventually(Double(AssistantLink.resendSeconds) + 15) {
                world.service.tickForTesting()
                return adopted(phone).last.map { $0.map(roundOneCanonical) } == [roundOneCanonical(b)]
            }
            log.check("RU5 the relay list unreadable with no failed save (the host not paused): while it cannot be read the waiting announcement and the kept old relay stay; once it reads again the phone adopts the new set",
                      changed == .success([b]) && !paused && held && told,
                      "changed \(changed) paused \(paused) held \(held) told \(told) state \(String(describing: state))")
            await world.stop()
        }
        // RK6
        if let world = await pairedOnFirst(log, group, "RK6") {
            let (a, b) = (world.addresses[0], world.addresses[1])
            let first = world.phones[0]
            let firstKey = world.service.snapshot().devices.first?.key
            let second = world.makePhone()
            world.phones.append(second)
            await second.simulator.start()
            guard case .success(let code) = world.service.pairingOffer(relays: [a], name: "Bree"),
                  (try? await second.simulator.pair(payload: code)) != nil,
                  await transportEventually(10, { await second.simulator.snapshot().reconciled }) else {
                log.check("RK6p a second phone paired on the first relay", false)
                await world.stop()
                return
            }
            await first.simulator.stop()
            await second.simulator.stop()
            guard let firstKey, world.service.unpair(firstKey, erase: false) == .taken else {
                log.check("RK6p the first phone removed", false)
                await world.stop()
                return
            }
            let changed = world.service.changeRelays(.reset, defaults: [b])
            let before = relayState(world)
            let farewellBefore = roundOneHas(before?.kept.filter { $0.reason == "farewell" }.map(\.address), a)
            world.clock.advance(seconds: 29 * 86_400)
            world.service.tickForTesting()
            guard let secondKey = world.service.snapshot().devices.first?.key, world.service.unpair(secondKey, erase: true) == .taken else {
                log.check("RK6p the second phone removed", false)
                await world.stop()
                return
            }
            world.clock.advance(seconds: 2 * 86_400)
            for _ in 0..<3 { world.service.tickForTesting(); await transportPause(0.1) }
            let state = relayState(world)
            let kept = roundOneHas(state?.kept.filter { $0.reason == "farewell" }.map(\.address), a)
            log.check("RK6 two phones on the old relay, X removed, then the change (the old relay a farewell address for X, announced to P); P removed 29 days after the change: two days later the old relay is still kept, for 30 days from P's removal",
                      changed == .success([b]) && farewellBefore && kept,
                      "changed \(changed) farewellBefore \(farewellBefore) kept \(kept) state \(String(describing: state))")
            await world.stop()
        }
        // RK7
        if let world = await pairedOnFirst(log, group, "RK7") {
            let (a, b) = (world.addresses[0], world.addresses[1])
            await world.phones[0].simulator.stop()
            let changed = world.service.changeRelays(.reset, defaults: [b])
            guard let key = world.service.snapshot().devices.first?.key else {
                log.check("RK7p a paired phone", false)
                await world.stop()
                return
            }
            world.service.delivery.files.failSavesForTesting(of: PhoneSideFiles.relayStateFileName)
            let removed = world.service.unpair(key, erase: true)
            // The failed save left the state as it was: the announced old relay.
            let afterRemoval = relayState(world)
            let notYet = !roundOneHas(afterRemoval?.kept.filter { $0.reason == "farewell" }.map(\.address), a)
            for _ in 0..<5 { world.service.tickForTesting(); await transportPause(0.1) }
            let state = relayState(world)
            let kept = roundOneHas(state?.kept.filter { $0.reason == "farewell" }.map(\.address), a)
            log.check("RK7 the removal's own save of the relay state fails: the next upkeep still keeps the old relay for the removed phone (the announced address that ends becomes a farewell address)",
                      changed == .success([b]) && removed == .taken && notYet && kept,
                      "changed \(changed) removed \(removed) notYet \(notYet) kept \(kept) state \(String(describing: state))")
            await world.stop()
        }
    }

    // MARK: R3, host-delivery

    enum KeptSplit { case nobody, oneAcknowledges, restart }

    /// One Briglia-initiated text is kept (its save failed) for phones A and
    /// B; phone C pairs before it is written, so it is written for A and B
    /// alone. It is one message: one record naming both (SF1), one fallback
    /// when nobody picked it up (SF2), also across a restart (SF4); none
    /// when one of them did (SF3); C never gets it (SF5).
    @MainActor static func deliveryKeptSplit(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ mode: KeptSplit) async {
        let id: String
        switch mode {
        case .nobody: id = "SF1"
        case .oneAcknowledges: id = "SF3"
        case .restart: id = "SF4"
        }
        let world = ChannelWorld(log, group, tick: 3_600_000)
        guard await world.startPaired(), await world.pairPhone() else {
            log.check("\(id)p two phones paired", false)
            await world.stop()
            return
        }
        let (phoneA, phoneB) = (world.phones[0], world.phones[1])
        phoneB.store.failStores(1_000)
        if mode != .oneAcknowledges { phoneA.store.failStores(1_000) }
        let text = "\(id) one reminder for both phones"
        world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .before)
        await sendInitiated(world, text, waitForRelay: false)
        let kept = world.service.snapshot().heldSends == 1
        let third = await world.pairPhone()
        let phoneC = world.phones[2]
        let written = await transportEventually(15) {
            world.service.tickForTesting()
            return world.outboxHolds(text) && world.service.snapshot().heldSends == 0
        }
        _ = await relayAccepted(world)
        if mode == .oneAcknowledges {
            _ = await transportEventually(10) {
                world.service.tickForTesting()
                return await phoneA.simulator.snapshot().reconciled && world.service.snapshot().devices.first.map { $0.acknowledged >= $0.counter } == true
            }
        }
        await transportPause(1.0)
        let cGotIt = phoneC.reports.shown.contains { $0.text == text }
        await phoneA.simulator.stop()
        await phoneB.simulator.stop()
        let supervising = records(world)?.filter { $0.text == text } ?? []
        if mode == .restart { await world.restart() }
        await lookAfter(world, 601)
        await lookAfter(world, 1)
        let handed = world.store.fallbacks.filter { $0.hasPrefix(text) }
        switch mode {
        case .oneAcknowledges:
            log.check("SF3 the kept text written for the two phones it was for, one of them picked it up: no fallback to Telegram",
                      kept && third && written && handed.isEmpty,
                      "kept \(kept) third \(third) written \(written) records \(supervising.count) handed \(handed.count)")
        case .restart:
            log.check("SF4 the same across a restart: one record, one fallback",
                      kept && third && written && supervising.count == 1 && handed.count == 1,
                      "records \(supervising.count) handed \(handed.count)")
        case .nobody:
            log.check("SF1 a kept Briglia-initiated text, written for its two phones (a third paired meanwhile): one entry, one supervision record naming both phones",
                      kept && third && written && supervising.count == 1 && supervising.first?.phones.count == 2,
                      "kept \(kept) third \(third) written \(written) records \(supervising.map { $0.phones.count })")
            log.check("SF2 nobody picked that text up: it falls back to Telegram once", handed.count == 1, "handed \(handed.count)")
            log.check("SF5 the phone paired after the text was kept never gets it", third && !cGotIt, "c got it \(cGotIt)")
        }
        await world.stop()
    }

    // MARK: R4, host-push

    /// PW1 a present phone that does not acknowledge entry N+1 (t=0) is
    /// pinged at t=5 although N+2 came at t=4. PW2 the control: N+1 is
    /// acknowledged, N+2 is not: no ping at t=5, one at t=9.
    @MainActor static func pushDeadlineKept(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ endpoint: FakeBlobHost, _ seam: BlobEndpoint,
                                            partial: Bool) async {
        let id = partial ? "PW2" : "PW1"
        let world = ChannelWorld(log, group, tick: 1_000, adjust: { $0.pushEndpoint = seam })
        guard await world.startPaired(), let register = pushRegister(token: partial ? "77cc88dd" : "55aa66bb"), let key = await world.device() else {
            log.check("\(id)p a phone paired", false); await world.stop(); return
        }
        let phone = world.phones[0]
        try? await phone.simulator.request(register)
        let registered = await transportEventually(10) { world.service.delivery.counts.registrations >= 1 }
        let present = await transportEventually { world.service.isConnected(key) }
        if !partial { phone.store.failStores(1_000) }
        let before = endpoint.pings.count
        await sendInitiated(world, "\(id) the first entry")
        // The supervisor starts an entry's 5 seconds when a look first sees
        // it: look now, so N+1's deadline is exactly t0 + 5.
        await lookAfter(world, 0)
        if partial {
            _ = await transportEventually(10) { world.service.snapshot().devices.first.map { $0.acknowledged >= $0.counter } == true }
            phone.store.failStores(1_000)
        }
        await lookAfter(world, 4)
        await sendInitiated(world, "\(id) the second entry, four seconds later")
        await lookAfter(world, 0)
        await lookAfter(world, 1)
        if partial {
            await transportPause(0.5)
            let notAtFive = endpoint.pings.count == before
            await lookAfter(world, 4)
            let atNine = await transportEventually(3) { endpoint.pings.count == before + 1 }
            log.check("PW2 the control: entry N+1 acknowledged, N+2 (sent at 4 seconds) not: no ping at 5 seconds, one at 9 (N+2's own deadline)",
                      registered && present && notAtFive && atNine, "pings \(before)→\(endpoint.pings.count) notAtFive \(notAtFive)")
        } else {
            let atFive = await transportEventually(3) { endpoint.pings.count == before + 1 }
            log.check("PW1 a present phone that does not acknowledge entry N+1 is pinged 5 seconds after it, although entry N+2 came at 4 seconds (the later entry does not move the deadline)",
                      registered && present && atFive, "registered \(registered) present \(present) pings \(before)→\(endpoint.pings.count) \(world.service.delivery.counts) devices \(world.service.snapshot().devices.map { "\($0.counter)/\($0.acknowledged)" })")
        }
        phone.store.failStores(0)
        await world.stop()
    }

    /// PW3 the deadline queue itself: a later entry never moves an earlier
    /// deadline; once full, a later entry joins the newest slot (whose
    /// deadline is earlier than its own): an overflow pings earlier, never
    /// later, and the entries it covers are still watched.
    static func pushDeadlineQueue(_ log: TransportLog) {
        func t(_ seconds: Int64) -> LinkTime { LinkTime(milliseconds: 1_000_000_000 + seconds * 1_000) }
        let capacity = 4
        var queue: [(at: LinkTime, number: Int64)] = []
        for n in 1...4 { queue = PhoneDeliverySupervisor.addDeadline(queue, number: Int64(n), at: t(5), capacity: capacity) }
        // Entries 5 and 6 come at t=3 (their own deadline would be t=8).
        queue = PhoneDeliverySupervisor.addDeadline(queue, number: 5, at: t(8), capacity: capacity)
        queue = PhoneDeliverySupervisor.addDeadline(queue, number: 6, at: t(8), capacity: capacity)
        let bounded = queue.count == capacity && queue.last?.number == 6 && queue.last?.at == t(5)
        // The phone acknowledged 1–4 (settled 4): 5 and 6 are still owed,
        // and their deadline is t=5, not later.
        let atFive = PhoneDeliverySupervisor.lookDeadlines(queue, settled: 4, now: t(5))
        let beforeFive = PhoneDeliverySupervisor.lookDeadlines(queue, settled: 4, now: t(4))
        // Not full: a later entry keeps its own deadline and does not move
        // the earlier one.
        var open = PhoneDeliverySupervisor.addDeadline([], number: 1, at: t(5), capacity: capacity)
        open = PhoneDeliverySupervisor.addDeadline(open, number: 2, at: t(9), capacity: capacity)
        let first = PhoneDeliverySupervisor.lookDeadlines(open, settled: 0, now: t(5))
        let second = PhoneDeliverySupervisor.lookDeadlines(first.left, settled: 1, now: t(8))
        let third = PhoneDeliverySupervisor.lookDeadlines(second.left, settled: 1, now: t(9))
        // N+1 acknowledged while N+2 is still owed: N+1's deadline (passed)
        // does not make the phone due; N+2's stays.
        let acknowledged = PhoneDeliverySupervisor.lookDeadlines(open, settled: 1, now: t(5))
        let ackOK = !acknowledged.due && acknowledged.left.count == 1 && acknowledged.left.first?.number == 2
        log.check("PW3 the deadline queue: a later entry never moves an earlier deadline (t=5 then t=9, each due at its own time); full (4 slots), later entries join the newest slot with its earlier deadline: acknowledged through the slots before, the covered entries are due at t=5, not later; an acknowledged entry\u{2019}s passed deadline does not make the phone due while a later one is owed",
                  bounded && atFive.due && !beforeFive.due && first.due && first.left.count == 1 && !second.due && third.due && third.left.isEmpty && ackOK,
                  "bounded \(bounded) atFive \(atFive.due) beforeFive \(beforeFive.due) first \(first.due) second \(second.due) third \(third.due) acknowledged \(ackOK)")
    }
}
