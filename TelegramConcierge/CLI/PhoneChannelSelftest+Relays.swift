import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11: `host-relays` (see PhoneChannelSelftest+Delivery.swift).

extension PhoneChannelSelftest {
    static func hostRelays(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await relayDefaultPolish(log)
        await relaysAnnounced(log, group)
        await relaysFarewell(log, group)
        await relaysOffer(log, group)
        await relaysRefused(log, group)
        // (Codex S11 round 1, R1 and R2)
        await relaysUncertainWrite(log, group, .afterReadable)
        await relaysUncertainWrite(log, group, .afterUnreadable)
        await relaysUncertainWrite(log, group, .afterUnreadableRestart)
        await relaysUncertainWrite(log, group, .beforeUnreadable)
        await relaysChangeThenRemove(log, group)
        await relaysRemoveOthersAndBoundary(log, group)
        await relaysBackstops(log, group)
        // (Codex S11 round 2, R2-1 and R2-2)
        await relaysSecondUncertainChange(log, group, .unreadable)
        await relaysSecondUncertainChange(log, group, .unreadable, forcedOrder: true)
        await relaysSecondUncertainChange(log, group, .unreadableRestart)
        await relaysSecondUncertainChange(log, group, .failedRollback)
        await relaysSecondUncertainChangeTwoPhones(log, group)
        await relaysFailedExtension(log, group)
        await relaysPendingAtExpiry(log, group)
        await relaysRemovalUnreadable(log, group)
    }

    /// Two relays; the phone paired on the first one only.
    /// `manualTicks`: the host's own ticker is set to an hour, so the
    /// host's relay upkeep runs only in the test's `tickForTesting()`
    /// (RU6–RU8: see `adoptedThenDropped`).
    @MainActor static func pairedOnFirst(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ label: String,
                                         manualTicks: Bool = false) async -> ChannelWorld? {
        let world = ChannelWorld(log, group, tick: manualTicks ? 3_600_000 : 100, adjust: { _ in })
        await world.startRelays(2)
        world.service.start()
        let phone = world.makePhone()
        world.phones.append(phone)
        await phone.simulator.start()
        guard world.addresses.count == 2, case .success(let code) = world.service.pairingOffer(relays: [world.addresses[0]], name: "Bree"),
              (try? await phone.simulator.pair(payload: code)) != nil,
              await transportEventually(10, {
                  if manualTicks { world.service.tickForTesting() }
                  return await phone.simulator.snapshot().reconciled
              }) else {
            log.check("\(label) a phone paired on the first relay", false)
            await world.stop()
            return nil
        }
        return world
    }

    /// How long RY1 and RY5 wait for the phone to adopt an announced set:
    /// one link resend (`AssistantLink.resendSeconds`) plus 15 seconds.
    static let relaysAnnouncedWait = Double(AssistantLink.resendSeconds) + 15

    @MainActor static func adopted(_ phone: TransportPhone) -> [[String]] {
        phone.reports.reports.compactMap { if case .relays(let set) = $0 { return set } else { return nil } }
    }

    @MainActor static func relayState(_ world: ChannelWorld) -> PhoneRelayStateDocument? {
        world.fileBytes(PhoneSideFiles.relayStateFileName).flatMap { try? JSONDecoder().decode(PhoneRelayStateDocument.self, from: $0) }
    }

    @MainActor static func relaysAnnounced(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedOnFirst(log, group, "RY1") else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        // (What the host stores for an address it was given: its canonical
        // form. The pairing stored `a` as the code named it.)
        let cb = (try? RelayEndpoint(loopback: b).text) ?? b
        let phone = world.phones[0]
        let added = world.service.changeRelays(.add(b), defaults: [a])
        // (The set's connections are made again by the change: a stored
        // publish counts as published once ONE relay accepted it, so when
        // the relay the phone does not listen to comes up first the phone
        // gets the announcement from the link's resend, `resendSeconds`
        // later. The wait covers one resend; a set never announced still
        // fails here.)
        let told = await transportEventually(Self.relaysAnnouncedWait) { adopted(phone).last == [a, cb] }
        let settled = await transportEventually(10) { world.service.delivery.relayState?.announcement == nil }
        log.check("RY1 `relays add`: the list is saved, the paired phone is told the new set on the old one (a numbered `relays`), adopts it once stored, and the announcement ends when it is acknowledged",
                  added == .success([a, cb]) && told && settled && world.service.relayList == [a, cb] && relayState(world)?.custom == true
                      && world.service.snapshot().relayCount == 2, "\(added) \(adopted(phone)) \(world.service.snapshot().relayCount)")

        // Remove the relay the phone was paired on: it stays dialled until
        // the phone has the new set.
        await phone.simulator.stop()
        let removed = world.service.changeRelays(.remove(a), defaults: [a])
        let kept = world.service.snapshot().relayCount == 2 && relayState(world)?.kept.contains { $0.address == a && $0.reason == "announced" } == true
        world.clock.advance(seconds: 30)
        world.service.tickForTesting()
        log.check("RY2 `relays remove`: the list is the new one, but the removed address stays dialled while a paired phone has not acknowledged the new set (it is off here)",
                  removed == .success([cb]) && kept && world.service.relayList == [cb] && world.service.snapshot().relayCount == 2,
                  "\(removed) \(world.service.snapshot().relayCount) \(String(describing: relayState(world)))")
        await phone.simulator.start()
        let toldAgain = await transportEventually(15) { adopted(phone).last == [cb] }
        let released = await transportEventually(15) {
            world.service.tickForTesting()
            return world.service.delivery.relayState?.kept.isEmpty == true && world.service.snapshot().relayCount == 1
        }
        log.check("RY3 the phone comes back (on the old relay), gets and adopts the new set; once it acknowledged it the old address is let go and only the new one is dialled",
                  toldAgain && released, "\(adopted(phone)) \(world.service.snapshot().relayCount) \(String(describing: world.service.delivery.relayState))")
        await sendInitiated(world, "RY4 over the new relay")
        let arrived = await transportEventually(15) { world.shown().contains("RY4 over the new relay") }
        log.check("RY4 a text written after the change reaches the phone over the new relay alone", arrived, "\(world.shown())")
        // The phone starts again: it dials what its own file says.
        await phone.simulator.stop()
        await phone.simulator.start()
        await sendInitiated(world, "RY6 after the phone started again")
        let afterStart = await transportEventually(15) { world.shown().contains("RY6 after the phone started again") }
        log.check("RY6 the phone, started again from its own file, reaches the host over the adopted set (it was saved, not only reported): a text written then arrives",
                  afterStart, "\(world.shown()) \(world.service.snapshot().relayCount)")
        let reset = world.service.changeRelays(.reset, defaults: [a])
        // (As RY1: the phone's relay may come up after the other relay
        // accepted the announcement; then the resend tells it.)
        let back = await transportEventually(Self.relaysAnnouncedWait) { adopted(phone).last == [a] }
        log.check("RY5 `relays reset`: back to the default set, announced the same way, and the list is no longer the user's own",
                  reset == .success([a]) && back && relayState(world)?.custom == false, "\(reset) \(adopted(phone))")
        await world.stop()
    }

    /// Codex S6: the relay commands must keep the addresses a removed phone
    /// that is still told so was told.
    @MainActor static func relaysFarewell(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedOnFirst(log, group, "RF1") else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        let phone = world.phones[0]
        await phone.simulator.stop()
        guard let device = world.service.snapshot().devices.first?.key, world.service.unpair(device) == .taken else {
            log.check("RF1 the phone removed", false)
            await world.stop()
            return
        }
        let changed = world.service.changeRelays(.reset, defaults: [b])
        let farewell = relayState(world)?.kept.contains { $0.address == a && $0.reason == "farewell" } == true
        log.check("RF1 with no phone paired and a removed phone still to be told, a new list that drops its relay keeps that relay dialled (farewell)",
                  changed == .success([b]) && farewell && world.service.snapshot().relayCount == 2, "\(changed) \(String(describing: relayState(world)))")
        // (A removed phone is told again at most once in 30 seconds: it
        // was told at the removal, while it was off.)
        world.clock.advance(seconds: 31)
        await phone.simulator.start()
        let told = await transportEventually(15) { phone.reports.reports.contains { if case .unpaired = $0 { return true } else { return false } } }
        log.check("RF2 the removed phone comes back on its old relay and is told it was removed there", told, "\(phone.reports.reports.suffix(4))")
        await world.stop()
    }

    /// A new code: the user's own list when one was chosen; a new code with
    /// no phone paired does not drop what a removed phone is owed.
    @MainActor static func relaysOffer(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedOnFirst(log, group, "RO1") else { return }
        let (a, b) = (world.addresses[0], world.addresses[1])
        await world.phones[0].simulator.stop()
        guard let device = world.service.snapshot().devices.first?.key, world.service.unpair(device) == .taken else {
            log.check("RO1 the phone removed", false)
            await world.stop()
            return
        }
        let code = world.service.pairingOffer(relays: [b], name: "Bree")
        let farewell = relayState(world)?.kept.contains { $0.address == a && $0.reason == "farewell" } == true
        log.check("RO1 a new code that moves the list while a removed phone is still told keeps that phone's relay dialled (plan §29 row 22)",
                  (try? code.get()) != nil && farewell && world.service.snapshot().relayCount == 2, "\(String(describing: relayState(world)))")
        world.service.cancelPairingOffer()
        _ = world.service.changeRelays(.add(a), defaults: [b])
        if case .success(let payload) = world.service.pairingOffer(name: "Bree", defaultRelays: [b]), let offer = try? PairingOffer(payload: payload) {
            let canonical = [b, a].compactMap { try? RelayEndpoint(loopback: $0).text }
            log.check("RO2 with the user's own list and no phone paired, a new code names that list, not the default set",
                      offer.relays == canonical, "\(offer.relays) \(canonical)")
        } else {
            log.check("RO2 a code was made", false)
        }
        await world.stop()
    }

    @MainActor static func relaysRefused(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await pairedOnFirst(log, group, "RR1") else { return }
        let a = world.addresses[0]
        log.check("RJ1 an address this build does not dial (here: not the loopback seam; in production: not wss://) is refused, and nothing changes",
                  world.service.changeRelays(.add("wss://relay.example.org"), defaults: [a]) == .failure(.address)
                      && world.service.changeRelays(.add("not an address"), defaults: [a]) == .failure(.address) && world.service.relayList == [a])
        log.check("RJ2 the list cannot be emptied", world.service.changeRelays(.remove(a), defaults: [a]) == .failure(.empty) && world.service.relayList == [a])
        var many = [a]
        for port in 1...8 { many.append("ws://127.0.0.1:\(40_000 + port)") }
        var last: Result<[String], PhoneLinkService.RelayRefusal> = .success([])
        for address in many.dropFirst() { last = world.service.changeRelays(.add(address), defaults: [a]) }
        log.check("RJ3 at most 8 relays (what one announcement carries)", last == .failure(.tooMany) && (world.service.relayList?.count ?? 0) == 8,
                  "\(last) \(world.service.relayList ?? [])")
        world.service.delivery.files.failSavesForTesting(of: PhoneSideFiles.relayStateFileName)
        let before = world.service.relayList
        log.check("RJ4 the relay state cannot be saved: refused, and the list is unchanged",
                  world.service.changeRelays(.reset, defaults: [a]) == .failure(.storage) && world.service.relayList == before)
        await world.stop()
    }
}
