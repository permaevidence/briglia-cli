import BrigliaLink
import Foundation
import NIOPosix

/// "Reset phone link" on the first assistant is for the whole computer.
extension PhoneChannelSelftest {
    @MainActor
    static func hostComputerReset(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        func newDevice() -> LinkSecretKey {
            var entropy = SystemEntropy()
            return LinkSecretKey.generate(entropy: &entropy)
        }
        /// What the next phone's enrollment does: a new key, never the old one.
        func rekey(_ world: MembershipWorld) async {
            world.extra.keys.put(newDevice())
            await world.extra.restart()
        }
        func isNew(_ world: ChannelWorld) -> Bool {
            let left = world.service.snapshot()
            return world.keys.current == nil && left.pause == .noKey && left.devices.isEmpty &&
                world.service.openOfferSerial == 0 && Set(world.filesInDirectory()).isDisjoint(with: PhonePhysicalStore.linkFiles)
        }
        func markReset(_ world: MembershipWorld) throws {
            guard PhoneLinkEpoch.writeFresh(directory: world.main.directory) == .written else { throw PhonePrivateFile.Unknown() }
        }

        let running = MembershipWorld(log, group)
        do {
            let a = try await running.start()
            let main = running.main, extra = running.extra
            guard let offer = running.issue(a) else { throw PhonePrivateFile.Unknown() }
            try running.submit(offer, signer: running.reserved)
            let text = "waiting at the reset"
            let waits = extra.service.post(text, only: a.device) == .taken && extra.outboxHolds(text)
            var coded = false
            if case .success = extra.service.pairingOffer(relays: extra.addresses, name: "Work") {
                coded = extra.service.openOfferSerial != 0
            }
            let pairing = extra.service.pairedPhones()?.first?.pairingGeneration ?? -1
            try markReset(running)
            main.service.tickForTesting()
            extra.service.tickForTesting()
            log.check("CR1 a reset that did not finish removes no phone from another assistant and lets none in",
                      waits && coded && running.holdsBack(a, pairing: pairing))
            let reset = main.service.reset()
            extra.service.tickForTesting()
            log.check("CR2 a finished reset is done by a running assistant too: no phone, open code, waiting text or key of before is left",
                      reset == .taken && isNew(extra))
            extra.service.tickForTesting()
            let once = extra.service.snapshot().resets
            await rekey(running)
            let device = newDevice()
            let b = try await running.scan(device)
            let old = running.issue(a)
            guard let next = running.issue(b) else { throw PhonePrivateFile.Unknown() }
            try running.submit(next, signer: running.reserved)
            let out = extra.service.snapshot().devices.isEmpty
            try running.submit(next, signer: device)
            log.check("CR3 a phone that scans the computer again gets both assistants as new ones, the phone of before neither",
                      old == nil && out && b.mainPhone != a.mainPhone && b.target.key != a.target.key &&
                      main.service.pairedPhones()?.map(\.key) == [b.mainPhone] &&
                      extra.service.pairedPhones()?.map(\.key) == [b.device] && !extra.outboxHolds(text))
            await extra.restart()
            log.check("CR4 one reset is done once: the new phone stays after a restart",
                      once == 1 && extra.service.pairedPhones()?.map(\.key) == [b.device])
            let own = extra.service.reset()
            log.check("CR5 the other assistant's own reset leaves no file that keeps it from a new key, and the first assistant keeps its phone",
                      own == .taken && isNew(extra) &&
                      main.service.pairedPhones()?.map(\.key) == [b.mainPhone])
        } catch { log.check("CR1 setup and transitions completed", false) }
        await running.stop()

        let away = MembershipWorld(log, group)
        do {
            let a = try await away.start()
            guard let offer = away.issue(a) else { throw PhonePrivateFile.Unknown() }
            try away.submit(offer, signer: away.reserved)
            await away.extra.service.stop()
            try PhonePrivateFile.write(Data("{}".utf8), away.publisher.document)
            try markReset(away)
            let reset = away.main.service.reset()
            away.publisher.forgetUnreadable()
            let device = newDevice()
            _ = try await away.scan(device)
            await away.extra.restart()
            let left = isNew(away.extra)
            await rekey(away)
            let b = try away.association(device)
            guard let next = away.issue(b) else { throw PhonePrivateFile.Unknown() }
            try away.submit(next, signer: device)
            log.check("CR6 a damaged list and a reset while the other assistant is off: it starts without the phone of before and gets the new one",
                      reset == .taken && left && b.target.key != a.target.key &&
                      away.extra.service.pairedPhones()?.map(\.key) == [b.device])
        } catch { log.check("CR6 setup and transitions completed", false) }
        await away.stop()

        let alone = MembershipWorld(log, group)
        do {
            _ = try await alone.start()
            let extra = alone.extra
            guard await extra.pairPhone(), let legacy = await extra.device() else { throw PhonePrivateFile.Unknown() }
            try markReset(alone)
            let reset = alone.main.service.reset()
            let device = newDevice()
            let b = try await alone.scan(device)
            let early = alone.issue(b)
            let before = extra.service.snapshot().devices.map(\.key)
            extra.service.tickForTesting()
            let after = isNew(extra)
            await rekey(alone)
            let next = try alone.association(device)
            _ = try? await extra.phones[0].simulator.say("from before the reset")
            await transportPause(0.6)
            log.check("CR7 a phone paired with the other assistant alone goes too, and before that no phone of the new list gets in",
                      reset == .taken && early == nil && before == [legacy] && after &&
                      extra.store.saveCalls["from before the reset"] == nil && alone.issue(next) != nil)
        } catch { log.check("CR7 setup and transitions completed", false) }
        await alone.stop()
    }
}
