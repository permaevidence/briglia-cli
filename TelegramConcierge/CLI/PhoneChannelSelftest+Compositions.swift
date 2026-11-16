import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Host groups, part 4: what a retired relay set still delivers, what the
// host kept across a stop, a pairing offer whose saves fail, a save that
// fails between two effects of one call, a wipe and a removal while a text
// is inside the core, and a save whose outcome is not known followed by
// the end of the process, for each of the host's files.
extension PhoneChannelSelftest {

    private static let outbox = LinkFile.outbox.rawValue
    private static let pairings = LinkFile.pairings.rawValue
    private static let receipts = LinkFile.receipts.rawValue
    private static let relays = PhoneLinkDisk.relaysFileName

    @MainActor
    static func hostRetired(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let app = PhoneLinkService.chatId
        // What a relay set that is no longer the host's still delivers.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired() else {
                log.check("CD0 the world started", false)
                await world.stop()
                return
            }
            let former = world.service.currentSetForTesting()
            world.service.start()
            let latter = world.service.currentSetForTesting()
            let text = "delivered by a relay set that was retired"
            let wrap = world.handMade(.chat(text), number: 1, id: "d1")
            let before = world.service.snapshot()
            if let wrap, let former {
                world.service.deliverForTesting(.wrap(wrap, relay: 0), from: former)
                world.service.deliverForTesting(.connectivity(up: 7), from: former)
            }
            await transportPause(0.3)
            let after = world.service.snapshot()
            let dropped = wrap != nil && former != nil && latter != nil && former !== latter
                && after.retiredDeliveries >= before.retiredDeliveries + 2 && after.waiting == 0 && after.relaysUp != 7
                && world.store.saveCalls[text] == nil && world.service.removalGate() == .clear
            // The control: from the host's own set the same wrap is a text
            // of the paired phone.
            if let wrap, let latter { world.service.deliverForTesting(.wrap(wrap, relay: 0), from: latter) }
            let taken = await transportEventually(8) { world.store.order == [text] }
            log.check("CD1 what a relay set that was retired still delivers is dropped by the host (a wrap is not opened, a connectivity count is not taken); the same wrap from the host's own set is the phone's text",
                      dropped && taken, "dropped \(dropped) retired \(before.retiredDeliveries)→\(after.retiredDeliveries) up \(after.relaysUp) taken \(taken)")
            await world.stop()
        }
        // What the host kept to send, at a stop.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired() else {
                log.check("CD2 the world started", false)
                await world.stop()
                return
            }
            world.disk.failNextSaveForTesting(of: outbox, .before, thenUnreadable: true)
            let unknown = world.service.post("not written, and not known at the stop")
            try? await world.service.sendText(chatId: app, text: "kept one")
            try? await world.service.sendText(chatId: app, text: "kept two")
            let kept = world.service.snapshot()
            await world.service.stop()
            let stopped = world.service.snapshot()
            world.disk.setUnreadableForTesting(outbox, false)
            world.service.start()
            let again = await transportEventually { world.service.snapshot().relaysUp > 0 }
            let fresh = world.service.post("posted after the second start")
            let shown = await transportEventually { world.shown() == ["posted after the second start"] }
            await transportPause(0.5)
            log.check("CD2 what the host kept to send is dropped at stop() and counted: started again, the instance sends what the files hold and what is asked of it then, nothing it remembered",
                      unknown == .unknown && kept.heldSends == 2 && kept.undetermined && stopped.heldSends == 0 && !stopped.undetermined
                        && stopped.lostSends == 2 && again && fresh == .taken && shown && world.shown().count == 1,
                      "\(unknown) kept \(kept.heldSends) lost \(stopped.lostSends) \(world.shown())")
            await world.stop()
        }
        // A stop in the middle of the flush.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired() else {
                log.check("CD3 the world started", false)
                await world.stop()
                return
            }
            world.disk.failNextSaveForTesting(of: outbox, .before, thenUnreadable: true)
            _ = world.service.post("flush zero")
            for text in ["flush one", "flush two", "flush three"] { try? await world.service.sendText(chatId: app, text: text) }
            world.disk.setUnreadableForTesting(outbox, false)
            // The flush: two entries are written, the third one's save fails.
            world.disk.failNextSaveForTesting(of: outbox, .before, skipping: 2)
            world.service.tickForTesting()
            let middle = world.service.snapshot()
            let old = world.service
            await old.stop()
            let stopped = old.snapshot()
            let saves = world.disk.activity.saves
            old.tickForTesting()
            _ = old.post("asked of the stopped instance")
            try? await old.sendText(chatId: app, text: "sent through the stopped channel")
            let silent = world.disk.activity.saves == saves && old.snapshot().heldSends == 0
            await world.restart()
            let delivered = await transportEventually { world.shown() == ["flush zero", "flush one"] }
            await transportPause(0.6)
            log.check("CD3 a stop in the middle of the flush of kept sends: what was written is delivered by the next process, the rest is lost with the process and counted, and the stopped instance writes nothing more",
                      middle.heldSends == 2 && stopped.heldSends == 0 && stopped.lostSends == 2 && silent && delivered && world.shown().count == 2,
                      "middle \(middle.heldSends) lost \(stopped.lostSends) silent \(silent) \(world.shown())")
            await world.stop()
        }
    }

    @MainActor
    static func hostDeferred(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // A task of the host that begins after the stop.
        let world = ChannelWorld(log, group)
        let text = "admitted just before the stop"
        guard await world.startPaired(), let wrap = world.handMade(.chat(text), number: 1, id: "d4"),
              let set = world.service.currentSetForTesting() else {
            log.check("CD4 the world started", false)
            await world.stop()
            return
        }
        // (Handed over in this step: the hand-over to the core is a task
        // that has not begun when the next line stops the host.)
        world.service.deliverForTesting(.wrap(wrap, relay: 0), from: set)
        let waiting = world.service.snapshot().waiting
        await world.service.stop()
        let saves = world.disk.activity.saves
        await transportPause(0.3)
        log.check("CD4 a text was admitted and its hand-over to the core had not begun when the host was stopped: the task begins afterwards and does nothing (the core is not called, nothing is saved); the receipt stays admitted for the next process",
                  waiting == 1 && world.store.saveCalls[text] == nil && world.disk.activity.saves == saves && world.receiptState("d4") == "admitted",
                  "waiting \(waiting) calls \(world.store.saveCalls) state \(world.receiptState("d4") as Any)")
        await world.stop()
    }

    @MainActor
    static func hostOffer(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // Before the first write, and the key.
        do {
            let world = ChannelWorld(log, group)
            await world.startRelays()
            world.service.start()
            let badRelay = world.service.pairingOffer(relays: ["not an address"], name: "Bree")
            let longName = world.service.pairingOffer(relays: world.addresses, name: String(repeating: "n", count: 60))
            let none = world.service.pairingOffer(relays: [], name: "Bree")
            log.check("CK1 an offer that cannot be made (an address this build does not dial, a name that does not fit a code, no address) is refused before the first write: no key, no file",
                      badRelay == .failure(.relays) && longName == .failure(.offer) && none == .failure(.offer) && world.keys.counts.saves == 0
                        && !world.keys.counts.has && world.filesInDirectory().isEmpty && world.disk.activity.saves == 0,
                      "\(badRelay) \(longName) \(none) \(world.filesInDirectory())")
            world.keys.failNextSaveAfterStoring()
            let failed = world.service.pairingOffer(relays: world.addresses, name: "Bree")
            let first = world.keys.current?.publicKey.hex
            let afterFailure = world.service.snapshot()
            let paired = await world.pairPhone()
            log.check("CK2 the key's save reports a failure after it stored the key: no offer, nothing else written; the next offer reads the store again and uses that key (no second key is made)",
                      failed == .failure(.storage) && afterFailure.pause == .noKey && !afterFailure.hasSet && paired && world.keys.counts.saves == 1
                        && first != nil && first == world.keys.current?.publicKey.hex,
                      "\(failed) saves \(world.keys.counts.saves) paired \(paired)")
            await world.stop()
        }
        // The relay addresses, the opening of the pairing, other addresses.
        do {
            let world = ChannelWorld(log, group)
            await world.startRelays(2)
            var entropy = SystemEntropy()
            world.keys.put(LinkSecretKey.generate(entropy: &entropy))
            world.service.start()
            let one = [world.addresses[0]]
            world.disk.failNextSaveForTesting(of: relays, .before)
            let before = world.service.pairingOffer(relays: one, name: "Bree")
            let dark = world.service.snapshot()
            let recovered = await transportEventually { world.service.snapshot().pause == nil }
            let nothing = !world.service.snapshot().hasSet && world.fileBytes(relays) == nil
            world.disk.failNextSaveForTesting(of: relays, .after)
            let after = world.service.pairingOffer(relays: one, name: "Bree")
            let again = await transportEventually { world.service.snapshot().pause == nil }
            await transportPause(0.2)
            let saved = world.fileBytes(relays).flatMap { try? JSONDecoder().decode([String].self, from: $0) } == one
            log.check("CK3 the relay addresses' save fails during an offer: no offer and no pairing is opened either way (the transport ends until the files are read again); the file is absent when it was not replaced, and holds the addresses when it was",
                      before == .failure(.storage) && dark.pause == .failedSave && recovered && nothing && after == .failure(.storage) && again && saved
                        && !world.service.snapshot().hasSet, "\(before) \(after) saved \(saved)")

            world.disk.failNextSaveForTesting(of: pairings, .before)
            let unopened = world.service.pairingOffer(relays: one, name: "Bree")
            _ = await transportEventually { world.service.snapshot().pause == nil }
            await transportPause(0.2)
            let closed = !world.service.snapshot().hasSet
            world.disk.failNextSaveForTesting(of: pairings, .after)
            let opened = world.service.pairingOffer(relays: one, name: "Bree")
            _ = await transportEventually { world.service.snapshot().pause == nil }
            let open = await transportEventually(5) { world.service.snapshot().hasSet }
            let paired = await world.pairPhone()
            log.check("CK4 the save that opens the pairing fails: no offer; with the file unchanged nothing is open; with the file replaced a pairing is open whose code nobody was given, and the next offer ends it: the phone pairs with the new code",
                      unopened == .failure(.storage) && closed && opened == .failure(.storage) && open && paired,
                      "\(unopened) closed \(closed) \(opened) open \(open) paired \(paired)")

            let set = world.service.currentSetForTesting()
            let bytes = world.fileBytes(relays)
            let other = world.service.pairingOffer(relays: one, name: "Bree")
            var same = false
            if case .success = world.service.pairingOffer(relays: world.addresses, name: "Bree") { same = true }
            let reachable = world.service.post("still reachable")
            let shown = await transportEventually { world.shown() == ["still reachable"] }
            log.check("CK5 an offer with other relay addresses while a phone is paired is refused (`relays`): the list, the relay set and the paired phone are as they were; the saved addresses can be offered again",
                      other == .failure(.relays) && world.fileBytes(relays) == bytes && bytes != nil && world.service.currentSetForTesting() === set
                        && same && reachable == .taken && shown, "\(other) same \(same) \(world.shown())")
            await world.stop()
        }
    }

    @MainActor
    static func hostEffects(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // A save that fails between two effects of one call.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired(), let one = command("h1", "/prune"), let two = command("h2", "/prune"),
                  let first = world.handMade(.control(one), number: 1, id: "h1"),
                  let second = world.handMade(.control(two), number: 2, id: "h2"),
                  let set = world.service.currentSetForTesting() else {
                log.check("CV0 the world started", false)
                await world.stop()
                return
            }
            // The second arrives first and waits for the gap to close.
            world.service.deliverForTesting(.wrap(second, relay: 0), from: set)
            let early = world.service.snapshot().counted["gap"] == 1 && world.receiptState("h2") == nil
            // The call that admits both: two admissions are saved; the
            // settlement of the first replaces the file and reports a
            // failure.
            world.disk.failNextSaveForTesting(of: receipts, .after, skipping: 2)
            world.service.deliverForTesting(.wrap(first, relay: 0), from: set)
            let dark = world.service.snapshot()
            // (A settled receipt at the head of the stream is compacted
            // into the accepted number: the file then holds no record of
            // it, and the number says it.)
            let states = [world.receiptState("h1"), world.receiptState("h2")]
            let accepted = world.acceptedInFile()
            let recovered = await transportEventually { world.service.snapshot().pause == nil }
            log.check("CV1 a save fails between two effects of one call: the second effect is not run from memory (its receipt is as the call left it, and the first one's settlement, which the file holds, is not written over); the recovery settles it without running it",
                      early && dark.pause == .failedSave && !dark.hasSet && states == [nil, "started"] && accepted == 1 && recovered
                        && world.acceptedInFile() == 2,
                      "early \(early) \(dark.pause as Any) \(states) accepted \(accepted as Any) then \(world.acceptedInFile() as Any)")
            await world.stop()
        }
        // A wipe while a text is inside the core.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired() else {
                log.check("CV2 the world started", false)
                await world.stop()
                return
            }
            let phone = world.phones[0]
            world.store.held = true
            _ = try? await phone.simulator.say("in the core at the wipe")
            let inCore = await transportEventually { world.store.saveCalls["in the core at the wipe"] == 1 }
            let generation = world.service.snapshot().wipeGeneration
            let busy = world.service.wipe()
            // A recovery meanwhile: the link it makes knows of no handler.
            world.disk.failNextSaveForTesting(of: outbox, .before)
            _ = world.service.post("this save fails and the link is recovered")
            let recoveries = world.service.snapshot().recoveries
            let still = world.service.wipe()
            let unchanged = world.service.snapshot().wipeGeneration == generation
            world.store.release()
            let idle = await transportEventually { world.service.removalGate() == .clear && world.service.snapshot().pause == nil }
            await transportPause(0.2)
            let then = world.service.wipe()
            log.check("CV2 a wipe while a text is inside the core is refused (`busy`), also after a recovery made a link that knows of no handler; once the core has returned and the receipt is settled, it is taken",
                      inCore && busy == .refused(.link(.busy)) && recoveries >= 2 && still == .refused(.link(.busy)) && unchanged && idle
                        && then == .taken && world.service.snapshot().wipeGeneration == generation + 1,
                      "\(busy) \(still) \(then) generation \(generation)→\(world.service.snapshot().wipeGeneration)")
            await world.stop()
        }
        // Two phones; one is removed, with a save whose outcome is not
        // known, while the other's text is inside the core.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired(), await world.pairPhone(), let other = await world.device(1), let mine = await world.device(0) else {
                log.check("CV3 the world started", false)
                await world.stop()
                return
            }
            let phone = world.phones[0]
            let text = "the first phone's text, in the core"
            world.store.held = true
            _ = try? await phone.simulator.say(text)
            let inCore = await transportEventually { world.store.saveCalls[text] == 1 }
            world.disk.failNextSaveForTesting(of: pairings, .after, thenUnreadable: true)
            let removal = world.service.unpair(other)
            let saves = world.disk.activity.saves
            world.store.release()
            await transportPause(0.4)
            let nothing = world.disk.activity.saves == saves && phone.reports.outcomes.isEmpty && world.store.order == [text]
            world.disk.setUnreadableForTesting(pairings, false)
            let known = await transportEventually { world.service.snapshot().pause == nil && world.service.removalGate() == .clear }
            world.resendDue()
            let learned = await transportEventually { phone.reports.outcomes.count == 1 && dealt(phone.reports.outcomes.last) }
            let devices = world.service.snapshot().devices
            log.check("CV3 two phones, one removed with a save whose outcome is not known while the other's text is inside the core: the core's return gives the link nothing while its files are not known; read again, the file says the phone is removed, and the other phone's text is settled once from its carrier",
                      inCore && removal == .unknown && nothing && known && learned && devices.count == 1
                        && devices.first.map { LinkText.same($0.key.hex, mine.hex) } == true && world.store.saveCalls[text] == 1,
                      "\(removal) nothing \(nothing) devices \(devices.count) \(phone.reports.outcomes)")
            await world.stop()
        }
    }

    @MainActor
    static func hostFiles(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired(), let device = await world.device() else {
                log.check("CY0 the world started", false)
                await world.stop()
                return
            }
            let phone = world.phones[0]

            world.disk.failNextSaveForTesting(of: outbox, .after, thenUnreadable: true)
            let sent = world.service.post("written, not known, then the process ends")
            await world.restart()
            let dark = world.service.snapshot()
            let gate = world.service.removalGate()
            let refused = world.service.post("asked while the log cannot be read")
            world.disk.setUnreadableForTesting(outbox, false)
            let delivered = await transportEventually { world.shown() == ["written, not known, then the process ends"] }
            await transportPause(0.4)
            log.check("CY1 the outgoing log: a save whose outcome is not known, then the process ends: the next process is paused on that file (no relay set, the gate unknown, a send refused before it writes); read again, the entry the file holds is delivered once",
                      sent == .unknown && dark.pause == .file(.outbox) && !dark.hasSet && gate == .unknown && refused == .refused(.filesNotKnown)
                        && delivered && world.shown().count == 1, "\(sent) \(dark.pause as Any) \(gate) \(refused) \(world.shown())")

            let text = "stored; its settlement is not known"
            world.disk.failNextSaveForTesting(of: receipts, .after, skipping: 1, thenUnreadable: true)
            _ = try? await phone.simulator.say(text)
            let stored = await transportEventually { world.store.order == [text] }
            await world.restart()
            let hidden = world.service.snapshot()
            let unknownGate = world.service.removalGate()
            world.disk.setUnreadableForTesting(receipts, false)
            let known = await transportEventually { world.service.snapshot().pause == nil }
            world.resendDue()
            let learned = await transportEventually { phone.reports.outcomes.count == 1 && dealt(phone.reports.outcomes.last) }
            log.check("CY2 the receipts: a settlement whose outcome is not known, then the process ends: the next process is paused on that file and infers nothing; read again, the phone is answered and the text was given to the core once",
                      stored && hidden.pause == .file(.receipts) && unknownGate == .unknown && known && learned && world.store.saveCalls[text] == 1,
                      "\(hidden.pause as Any) \(unknownGate) \(phone.reports.outcomes) \(world.store.saveCalls)")

            world.disk.failNextSaveForTesting(of: pairings, .after, thenUnreadable: true)
            let removal = world.service.unpair(device)
            await world.restart()
            let paused = world.service.snapshot()
            world.disk.setUnreadableForTesting(pairings, false)
            let read = await transportEventually { world.service.snapshot().pause == nil }
            await transportPause(0.2)
            // (Stage S6: a phone that was removed on the computer is told so
            // when it is heard, for thirty days: the relays are dialled for
            // that, and for nothing else.)
            log.check("CY3 the pairings: an unpairing whose outcome is not known, then the process ends: paused on that file and no relay is dialled; read again, the file says the phone is removed, and the only reason to listen is that removed phone",
                      removal == .unknown && paused.pause == .file(.pairings) && !paused.hasSet && read && world.service.snapshot().devices.isEmpty
                        && world.service.snapshot().hasSet && world.service.reach == .none, "\(removal) \(paused.pause as Any)")

            // (No phone is paired now: the addresses may change.)
            await world.startRelays()
            world.disk.failNextSaveForTesting(of: relays, .after, thenUnreadable: true)
            let offer = world.service.pairingOffer(relays: world.addresses, name: "Bree")
            await world.restart()
            let lost = world.service.snapshot()
            world.disk.setUnreadableForTesting(relays, false)
            let found = await transportEventually { world.service.snapshot().pause == nil }
            let list = world.fileBytes(relays).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
            let paired = await world.pairPhone()
            log.check("CY4 the relay addresses: a save whose outcome is not known during an offer, then the process ends: paused (`relaysUnreadable`); read again, the file holds the new addresses and a phone pairs over them",
                      offer == .failure(.storage) && lost.pause == .relaysUnreadable && !lost.hasSet && found && list == world.addresses && paired,
                      "\(offer) \(lost.pause as Any) paired \(paired)")
            await world.stop()
        }
        do {
            let world = ChannelWorld(log, group)
            await world.startRelays()
            world.service.start()
            world.keys.failNextSaveAfterStoring()
            let offer = world.service.pairingOffer(relays: world.addresses, name: "Bree")
            await world.restart()
            let started = world.service.snapshot()
            let paired = await world.pairPhone()
            log.check("CY5 the key: its save reported a failure after it stored the key, then the process ends: the next process has that key (ready, nothing dialled), and a pairing uses it",
                      offer == .failure(.storage) && started.pause == nil && !started.hasSet && started.setsMade == 0 && paired && world.keys.counts.saves == 1,
                      "\(offer) \(started.pause as Any) saves \(world.keys.counts.saves)")
            await world.stop()
        }
    }
}
