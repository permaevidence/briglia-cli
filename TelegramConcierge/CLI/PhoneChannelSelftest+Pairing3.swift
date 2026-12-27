import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S6 (pairing), second session: what the builder's groups left
// unpinned. Host group `host-pairing2` (a pairing while the assistant is
// not taking pairings, a code across a restart, the offers' numbers, a
// removed phone that is told again and the end of that, the copy's edges,
// a reply that crosses a reset, a reset after a wipe, the phone key in the
// secret store). Manager group `manager-pairing2` (the chat commands
// through the poll loop and the terminal, the admission refusals, names,
// the settings writer beside the phone key).

extension PhoneChannelSelftest {
    private static let outboxFile = LinkFile.outbox.rawValue
    private static let pairingsFile = LinkFile.pairings.rawValue
    private static let receiptsFile = LinkFile.receipts.rawValue
    private static let longTick: Int64 = 3_600_000

    @MainActor
    private static func pump(_ world: ChannelWorld, _ done: @escaping @MainActor () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            world.service.tickForTesting()
            await transportPause(0.05)
            if await done() { return true }
        }
        return false
    }

    /// A world with its relay and its host started, nothing paired.
    @MainActor
    private static func opened(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, tick: Int64 = 40) async -> ChannelWorld {
        let world = ChannelWorld(log, group, tick: tick)
        await world.startRelays()
        world.service.start()
        return world
    }

    @MainActor
    private static func loose(_ world: ChannelWorld) async -> TransportPhone {
        let phone = world.makePhone()
        world.phones.append(phone)
        await phone.simulator.start()
        return phone
    }

    @MainActor
    private static func twoPhones(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ code: String) async -> ChannelWorld? {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), await world.pairPhone() else {
            log.check("\(code) two phones paired", false)
            await world.stop()
            return nil
        }
        return world
    }

    private static func erasures(_ phone: TransportPhone) -> Int {
        phone.reports.count { if case .erased = $0 { return true }; return false }
    }

    private static func farewellsSeen(_ phone: TransportPhone) -> Int {
        phone.reports.count { if case .unpaired = $0 { return true }; return false }
    }

    @MainActor
    static func hostPairing2(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await pairingGate(log, group)
        await codeAcrossRestart(log, group)
        await offerNumbers(log, group)
        await offerUncertain(log, group)
        await removedIsTold(log, group)
        await leftByItself(log, group)
        await noticeNotKnown(log, group)
        await copyEdges(log, group)
        await copyAndFailedSave(log, group)
        await replyAcrossReset(log, group)
        await resetAfterWipe(log, group)
        protectedKey(log)
    }

    // MARK: A pairing while the assistant is not taking pairings

    @MainActor
    private static func pairingGate(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PH1 the world started and a code was made", false); await world.stop(); return
        }
        // The assistant's memory is being replaced (or an update paused it).
        world.store.phonePairingIsAdmitted = false
        let late = await loose(world)
        let asked = (try? await late.simulator.pair(payload: code)) != nil
        _ = try? await world.phones[0].simulator.say("PH1 from the phone that is paired")
        let known = await transportEventually(6) { world.store.order == ["PH1 from the phone that is paired"] }
        await transportPause(0.8)
        let during = world.service.snapshot()
        let untouched = during.devices.count == 1 && during.pairingOpen && (during.counted["pairWrong"] ?? 0) == 0
            && (during.counted["pairClosed"] ?? 0) == 0 && world.store.pairedNotes == 1 && during.paired == 1
        // It takes pairings again: the phone's own repeat finishes it.
        world.store.phonePairingIsAdmitted = true
        world.resendDue()
        let finished = await transportEventually(10) { await late.simulator.snapshot().reconciled }
        log.check("PH1 while the assistant is not taking pairings (its memory is being replaced, or an update paused it) a pairing request is not opened: nobody is paired, no try of the code is spent, the code stays open, and a paired phone is still heard; afterwards the phone's own repeat pairs it",
                  asked && known && untouched && finished && world.service.snapshot().devices.count == 2 && world.store.pairedNotes == 2,
                  "asked \(asked) known \(known) untouched \(untouched) finished \(finished) counted \(during.counted)")
        await world.stop()
    }

    // MARK: A code and a restart

    @MainActor
    private static func codeAcrossRestart(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = await opened(log, group)
        guard case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PH2 a code was made", false); await world.stop(); return
        }
        let serial = world.service.snapshot().offerSerial
        await world.restart()
        _ = await pump(world) { world.service.snapshot().pause == nil }
        let after = world.service.snapshot()
        let first = await loose(world)
        let pairedFirst = (try? await first.simulator.pair(payload: code)) != nil
        let reconciled = await transportEventually(8) { await first.simulator.snapshot().reconciled }
        let second = await loose(world)
        let askedSecond = (try? await second.simulator.pair(payload: code)) != nil
        await transportPause(0.8)
        let end = world.service.snapshot()
        log.check("PH2 a code that was open when the assistant restarted still pairs one phone, once: the assistant listens for it after the restart (the open offer has no number any more: no surface shows it as its own), and a second phone with the same code is not paired",
                  serial >= 1 && after.pairingOpen && after.offerSerial == 0 && after.hasSet && pairedFirst && reconciled && askedSecond
                    && end.devices.count == 1 && !end.pairingOpen,
                  "serial \(serial) open \(after.pairingOpen) set \(after.hasSet) first \(reconciled) devices \(end.devices.count)")
        await world.stop()

        let expired = await opened(log, group, tick: longTick)
        guard case .success(let old) = expired.service.pairingOffer(name: "Bree", defaultRelays: expired.addresses) else {
            log.check("PH3 a code was made", false); await expired.stop(); return
        }
        await expired.restart()
        _ = await pump(expired) { expired.service.snapshot().pause == nil }
        let listening = expired.service.snapshot().hasSet
        expired.clock.advance(seconds: PairingOffer.lifetimeSeconds + 1)
        let phone = await loose(expired)
        var sent = false
        if let offer = try? PairingOffer(payload: old),
           let forged = try? PairingOffer(assistant: offer.assistant, relays: offer.relays, secret: offer.secret, name: offer.name,
                                          expiresAt: expired.clock.now().seconds + 600).payload() {
            sent = (try? await phone.simulator.pair(payload: forged)) != nil
        }
        await transportPause(0.6)
        expired.service.tickForTesting()
        await transportPause(0.2)
        let late = expired.service.snapshot()
        log.check("PH3 the ten minutes of a code are counted across a restart: after them the same secret pairs nothing, and with nothing left to hear the relay connections end",
                  listening && sent && late.devices.isEmpty && !late.pairingOpen && !late.hasSet && late.idleUnplugs == 1,
                  "listening \(listening) sent \(sent) devices \(late.devices.count) set \(late.hasSet) unplugs \(late.idleUnplugs)")
        await expired.stop()
    }

    // MARK: The offers' numbers

    @MainActor
    private static func offerNumbers(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = await opened(log, group)
        guard case .success(let first) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PH4 a code was made", false); await world.stop(); return
        }
        let one = world.service.snapshot().offerSerial
        guard case .success = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PH4 a second code was made", false); await world.stop(); return
        }
        let two = world.service.snapshot().offerSerial
        // The surface that showed the first code closes: only its own
        // offer would end, and that one is over already.
        world.service.cancelPairingOffer(serial: one)
        let kept = world.service.snapshot()
        let phone = await loose(world)
        let asked = (try? await phone.simulator.pair(payload: first)) != nil
        _ = await pump(world) { (world.service.snapshot().counted["pairWrong"] ?? 0) >= 1 }
        let wrong = world.service.snapshot()
        world.service.cancelPairingOffer(serial: two)
        let closed = world.service.snapshot()
        log.check("PH4 every code has a number (it says which offer is open, not whose code a phone used): a newer code ends the former one, the open offer carries the newer number, a surface that ends its own (older) offer does not end the newer one, and ending the newer one closes it",
                  one >= 1 && two == one + 1 && kept.pairingOpen && kept.offerSerial == two && asked && wrong.devices.isEmpty
                    && (wrong.counted["pairWrong"] ?? 0) >= 1 && !closed.pairingOpen && closed.offerSerial == 0,
                  "one \(one) two \(two) kept \(kept.pairingOpen)/\(kept.offerSerial) wrong \(wrong.counted) closed \(closed.pairingOpen)/\(closed.offerSerial)")
        await world.stop()
    }

    // MARK: A newer code whose save is not known

    /// A surface shows a code; another code is asked for and its save
    /// reports a failure. Whether the file was replaced (the first code is
    /// dead: the file holds the newer secret, which nobody was given) or
    /// is as it was (the first code is still good), the link is recovered
    /// from its files and no offer has a number any more: the surface that
    /// shows the first code stops showing it either way.
    @MainActor
    private static func offerUncertain(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for fault in [PhoneLinkDisk.Fault.after, .before] {
            let took = fault == .after
            let world = await opened(log, group, tick: longTick)
            guard case .success(let first) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
                log.check("PH16 a code was made", false); await world.stop(); continue
            }
            let one = world.service.snapshot().offerSerial
            world.disk.failNextSaveForTesting(of: pairingsFile, fault)
            var refused = false
            if case .failure(.storage) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) { refused = true }
            let between = world.service.snapshot().offerSerial
            world.service.tickForTesting()
            let recovered = world.service.snapshot()
            let phone = await loose(world)
            let asked = (try? await phone.simulator.pair(payload: first)) != nil
            let settled = await pump(world) {
                let now = world.service.snapshot()
                return took ? (now.counted["pairWrong"] ?? 0) >= 1 : now.devices.count == 1
            }
            let end = world.service.snapshot()
            log.check("PH16 a newer code whose save reports a failure (the file \(took ? "was replaced: the first code is dead and the newer secret, which nobody was given, is the open one" : "is as it was: the first code is still good")): no new code is handed out, and after the recovery from the files a code is open with no number, so the surface that shows the first code stops showing it; the first code \(took ? "pairs nothing" : "still pairs its phone")",
                      one >= 1 && refused && between == 0 && recovered.pairingOpen && recovered.offerSerial == 0 && recovered.pause == nil
                        && asked && settled && end.devices.count == (took ? 0 : 1),
                      "one \(one) refused \(refused) between \(between) recovered \(recovered.pairingOpen)/\(recovered.offerSerial) settled \(settled) devices \(end.devices.count) counted \(end.counted)")
            await world.stop()
        }
    }

    // MARK: A removed phone is told again, for thirty days

    @MainActor
    private static func removedIsTold(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: longTick)
        guard await world.startPaired(), let device = await world.device(0) else {
            log.check("PH5 the world started", false); await world.stop(); return
        }
        _ = world.service.post("PH5 on the phone")
        _ = await transportEventually(6) { world.shown(0).count == 1 }
        let phone = world.phones[0]
        // The relays are away when the phone is removed, and the assistant
        // starts again before they are back: the farewell never left.
        await world.relaysDown()
        let removed = world.service.unpair(device) == .taken
        await world.restart()
        let unaware = await phone.simulator.snapshot().phase == .paired && farewellsSeen(phone) == 0
        await world.relaysUp()
        let listening = await transportEventually(8) { world.service.snapshot().hasSet && world.service.snapshot().relaysUp > 0 }
        _ = await transportEventually(8) { await phone.simulator.snapshot().relaysUp > 0 }
        await phone.simulator.openSession()
        let told = await transportEventually(10) { farewellsSeen(phone) == 1 }
        let state = await phone.simulator.snapshot()
        let heard = world.service.snapshot()
        log.check("PH5 a plain removal whose farewell never left (the relays were away and the assistant started again), no phone paired: the assistant still listens, and when the removed phone says hello it is told, is unpaired, and is not asked to erase its chat",
                  removed && unaware && listening && told && state.phase == .unpaired && erasures(phone) == 0 && heard.erasuresOwed == 0
                    && (heard.counted["removedHeard"] ?? 0) >= 1 && heard.devices.isEmpty && world.store.order.isEmpty,
                  "removed \(removed) unaware \(unaware) listening \(listening) told \(told) phase \(state.phase) erased \(erasures(phone))")
        // Thirty days after the removal nothing is left to tell.
        world.clock.advance(seconds: AssistantLink.retentionSeconds + 1)
        world.service.tickForTesting()
        await transportPause(0.2)
        let ended = world.service.snapshot()
        await world.restart()
        _ = await pump(world) { world.service.snapshot().pause == nil }
        await transportPause(0.3)
        let again = world.service.snapshot()
        log.check("PH6 thirty days after the removal the record has ended: with nobody paired and no code open the relay connections end at the next tick, and a restart dials none",
                  ended.pause == nil && !ended.hasSet && ended.idleUnplugs == 1 && again.pause == nil && !again.hasSet && again.setsMade == 0,
                  "ended set \(ended.hasSet) unplugs \(ended.idleUnplugs) again set \(again.hasSet) made \(again.setsMade)")
        await world.stop()
    }

    @MainActor
    private static func leftByItself(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("PH7 the world started", false); await world.stop(); return }
        _ = world.service.post("PH7 on the phone")
        _ = await transportEventually(6) { world.shown(0).count == 1 }
        await world.phones[0].simulator.forget()
        let gone = await transportEventually(8) { world.service.snapshot().devices.isEmpty && world.service.snapshot().unpaired == 1 }
        _ = await pump(world) { !world.service.snapshot().hasSet }
        let end = world.service.snapshot()
        let file = world.fileBytes(pairingsFile).map { String(decoding: $0, as: UTF8.self) } ?? ""
        log.check("PH7 the last phone left by itself ('forget'): it is owed nothing (no record of it is written), and with nothing left to hear the relay connections end",
                  gone && !end.hasSet && end.idleUnplugs == 1 && end.erasuresOwed == 0 && !file.contains("\"removed\"") && end.pause == nil,
                  "gone \(gone) set \(end.hasSet) unplugs \(end.idleUnplugs) \(file.prefix(200))")
        await world.stop()
    }

    // MARK: A notice for the other phones while the files are not known

    @MainActor
    private static func noticeNotKnown(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await twoPhones(log, group, "PH8") else { return }
        world.disk.failNextSaveForTesting(of: outboxFile, .after, thenUnreadable: true)
        let sent = world.service.post("PH8 a text whose save is not known")
        let before = world.service.snapshot()
        world.service.notifyPhones("PH8 a notice for the other phones", except: nil)
        let after = world.service.snapshot()
        world.disk.setUnreadableForTesting(outboxFile, false)
        _ = await pump(world) { world.service.snapshot().pause == nil }
        await transportPause(0.5)
        log.check("PH8 a notice for the other phones while the phone link's files are not known (made so here by a text whose save is not known, not by a removal's own follow-up save) is not kept for whoever the next recovery finds: it is dropped and counted",
                  sent == .unknown && before.pause != nil && after.lostSends == before.lostSends + 1 && after.heldSends == before.heldSends
                    && !world.shown(0).contains("PH8 a notice for the other phones") && !world.shown(1).contains("PH8 a notice for the other phones"),
                  "sent \(sent) pause \(before.pause as Any) lost \(after.lostSends - before.lostSends) held \(after.heldSends - before.heldSends)")
        await world.stop()
    }

    // MARK: The copy for the other phones: its edges

    @MainActor
    private static func copyEdges(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // The phone that typed is removed while its text is inside.
        if let world = await twoPhones(log, group, "PH9"), let sender = await world.device(0) {
            let text = "PH9 typed on a phone that is removed meanwhile"
            world.store.held = true
            _ = try? await world.phones[0].simulator.say(text)
            _ = await transportEventually(4) { (world.store.saveCalls[text] ?? 0) == 1 }
            let removed = world.service.unpair(sender) == .taken
            world.store.release()
            let copied = await transportEventually(6) { world.shown(1) == [text] }
            await transportPause(0.4)
            log.check("PH9 the phone that typed a text is removed while the text is inside the assistant: the assistant took it, and the other phone still gets the copy, once, as the user's text",
                      removed && copied && world.phones[1].reports.shown.first?.role == "user" && world.store.order == [text]
                        && world.service.snapshot().mirrored == 1,
                      "removed \(removed) \(world.shown(1).count) store \(world.store.order.count) mirrored \(world.service.snapshot().mirrored)")
            await world.stop()
        }
        // A text long enough to travel in parts.
        if let world = await twoPhones(log, group, "PH10") {
            let long = String(repeating: "PH10 un testo lungo, in pi\u{00f9} parti. ", count: 3_000)
            _ = try? await world.phones[0].simulator.say(long)
            let copied = await transportEventually(15) { world.shown(1) == [long] }
            await transportPause(0.5)
            log.check("PH10 a text long enough to travel in parts is copied to the other phone whole, once",
                      copied && world.phones[1].reports.shown.count == 1 && world.store.order == [long] && world.service.snapshot().mirrored == 1,
                      "copied \(copied) shown \(world.phones[1].reports.shown.count) bytes \(long.utf8.count)")
            await world.stop()
        }
        // The other phone is off: the copy is an entry of the outgoing log.
        if let world = await twoPhones(log, group, "PH11") {
            let text = "PH11 typed while the other phone was off"
            let store = world.phones[1].store
            await world.phones[1].simulator.stop()
            _ = try? await world.phones[0].simulator.say(text)
            let logged = await transportEventually(6) { world.outboxHolds(text) }
            let back = world.makePhone(store: store)
            world.phones.append(back)
            await back.simulator.start()
            let later = await transportEventually(12) { back.reports.shown.map(\.text) == [text] }
            log.check("PH11 the other phone is off when a text is typed: the copy is an ordinary entry of the outgoing log, and the phone gets it when it is back",
                      logged && later && world.service.snapshot().mirrored == 1, "logged \(logged) later \(later)")
            await world.stop()
        }
        // At most once: the link is recovered while the text is inside.
        if let world = await twoPhones(log, group, "PH12") {
            let text = "PH12 typed just before the link was recovered"
            world.store.held = true
            _ = try? await world.phones[0].simulator.say(text)
            _ = await transportEventually(4) { (world.store.saveCalls[text] ?? 0) == 1 }
            world.service.start()
            world.store.release()
            _ = await transportEventually(4) { world.store.order.contains(text) }
            world.resendDue()
            await transportPause(0.8)
            world.resendDue(20)
            await transportPause(0.8)
            log.check("PH12 the copy is made at most once: the link was recovered from its files while the text was inside the assistant, so no copy is made then, and the sender's resend (a stored text, not a first acceptance) makes none either; the assistant holds the text once",
                      world.store.order == [text] && world.shown(1).isEmpty && world.service.snapshot().mirrored == 0 && !world.outboxHolds(text),
                      "store \(world.store.order) shown \(world.shown(1)) mirrored \(world.service.snapshot().mirrored)")
            await world.stop()
        }
    }

    /// The receipt's save reports a failure as the assistant's answer is
    /// given to the link: the copy is neither lost nor made twice.
    @MainActor
    private static func copyAndFailedSave(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await twoPhones(log, group, "PH15") else { return }
        let text = "PH15 typed as the receipts could not be saved"
        world.store.held = true
        _ = try? await world.phones[0].simulator.say(text)
        _ = await transportEventually(4) { (world.store.saveCalls[text] ?? 0) == 1 }
        world.disk.failNextSaveForTesting(of: receiptsFile, .before)
        world.store.release()
        let copied = await transportEventually(10) { world.shown(1) == [text] }
        world.resendDue()
        await transportPause(0.8)
        world.resendDue(20)
        await transportPause(0.8)
        log.check("PH15 the save of the receipt fails as the assistant's answer is given to the link (the files are then not known): the copy is kept and written after the recovery, once; the sender's resend makes no second one",
                  copied && world.shown(1) == [text] && world.store.order == [text] && world.service.snapshot().mirrored == 1
                    && world.service.snapshot().heldSends == 0,
                  "copied \(copied) shown \(world.shown(1).count) mirrored \(world.service.snapshot().mirrored) held \(world.service.snapshot().heldSends)")
        await world.stop()
    }

    // MARK: A reply that crosses a reset

    @MainActor
    private static func replyAcrossReset(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("PH13 the world started", false); await world.stop(); return }
        let reset = world.service.reset()
        // The turn a phone started before the reset answers now.
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "PH13 the reply of a turn that crossed the reset")
        let kept = world.service.snapshot()
        let fresh = await loose(world)
        var paired = false
        if case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) {
            paired = (try? await fresh.simulator.pair(payload: code)) != nil
        }
        let reconciled = await transportEventually(8) { await fresh.simulator.snapshot().reconciled }
        _ = await pump(world) { world.service.snapshot().heldSends == 0 }
        _ = world.service.post("PH13 written after the new pairing")
        let got = await transportEventually(6) { fresh.reports.shown.map(\.text) == ["PH13 written after the new pairing"] }
        await transportPause(0.4)
        let end = world.service.snapshot()
        log.check("PH13 a reply that crosses a reset and is handed to the channel while there is no phone key is not written for the phone that is paired next: it is dropped when the next pairing's key is made, before anybody can pair (a reply first handed over after another phone has paired is not this case: stage S7 decides it)",
                  reset == .taken && kept.heldSends == 1 && kept.pause == .noKey && paired && reconciled && got && end.heldSends == 0
                    && !world.outboxHolds("PH13 the reply of a turn that crossed the reset")
                    && fresh.reports.shown.map(\.text) == ["PH13 written after the new pairing"],
                  "reset \(reset) kept \(kept.heldSends) pause \(kept.pause as Any) got \(got) shown \(fresh.reports.shown.map(\.text)) held \(end.heldSends)")
        await world.stop()
    }

    // MARK: A reset that is interrupted on a link that was wiped once

    @MainActor
    private static func resetAfterWipe(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: longTick)
        guard await world.startPaired() else { log.check("PH14 the world started", false); await world.stop(); return }
        _ = try? await world.phones[0].simulator.say("PH14 before the wipe")
        _ = await transportEventually(6) { world.store.order.count == 1 }
        await transportPause(0.4)
        let wiped = world.service.wipe() == .taken
        _ = await transportEventually(6) { world.service.snapshot().devices.first?.wipeAcknowledged == 1 }
        _ = try? await world.phones[0].simulator.say("PH14 after the wipe")
        _ = await transportEventually(6) { world.store.order.count == 2 }
        await transportPause(0.4)
        world.disk.failNextSaveForTesting(of: receiptsFile, .before)
        let partial = world.service.reset()
        await world.restart()
        _ = await pump(world) { world.service.snapshot().pause == nil }
        let middle = world.service.snapshot()
        let gate = world.service.removalGate()
        _ = try? await world.phones[0].simulator.say("PH14 from the phone of before")
        world.resendDue()
        await transportPause(0.6)
        let quiet = world.store.order.count == 2 && world.service.pairedPhones() == nil
        let finished = world.service.reset()
        log.check("PH14 a reset that is interrupted after its first removal, on a link that was wiped once: the receipts are then ahead of a pairings file that is gone, the link stays paused on them (nothing is admitted, nothing leaves the stores) until the reset is asked again, which finishes",
                  wiped && partial == .unknown && middle.pause == .file(.receipts) && gate == .unknown && quiet && finished == .taken
                    && world.keys.current == nil && !world.filesInDirectory().contains(receiptsFile),
                  "wiped \(wiped) partial \(partial) pause \(middle.pause as Any) gate \(gate) quiet \(quiet) finished \(finished)")
        await world.stop()
    }

    // MARK: The phone key in the secret store

    /// The catalogue's two properties for the phone key, on the functions
    /// the file tools call (the tools themselves: `__fstools-selftest`
    /// section 8b). The child's own secret store; the key is removed again.
    private static func protectedKey(_ log: TransportLog) {
        let key = String(repeating: "5a", count: 32)
        guard (try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: key)) != nil else {
            log.check("KP1 a phone key was stored", false); return
        }
        defer { try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey) }
        let text = "{\n  \"assistant_name\" : \"Bree\",\n  \"\(KeychainHelper.phoneLinkKeyKey)\" : \"\(key)\"\n}"
        let masked = HarnessSecretStore.maskedForRead(text)
        log.check("KP1 the phone key is masked where the secret store is read: its value is replaced by a placeholder that names the field",
                  !masked.contains(key) && masked.contains("[REDACTED:\(KeychainHelper.phoneLinkKeyKey)]") && masked.contains("\"Bree\""), masked)
        let field = HarnessSecretStore.editRefusal(oldText: "\"\(KeychainHelper.phoneLinkKeyKey)\"", newText: "\"phone_link_key_old\"")
        let value = HarnessSecretStore.editRefusal(oldText: key, newText: String(repeating: "6b", count: 32))
        let other = HarnessSecretStore.editRefusal(oldText: "\"Bree\"", newText: "\"Brie\"")
        log.check("KP2 the phone key is edit-protected: an edit that names its field or holds its value is refused in the key's own words, and an edit of another field is not",
                  field?.contains(KeychainHelper.phoneLinkKeyKey) == true && value?.contains(KeychainHelper.phoneLinkKeyKey) == true && other == nil
                    && CredentialCatalog.editProtectedKeys == [KeychainHelper.telegramBotTokenKey, KeychainHelper.phoneLinkKeyKey],
                  "field \(field ?? "nil") value \(value ?? "nil") other \(other ?? "nil")")
    }
}

// MARK: - Manager group `manager-pairing2`

extension PhoneManagerLab {
    private func namedPhone(_ name: String) async -> TransportPhone {
        let reports = TransportReports()
        var configuration = PhoneSimulator.Configuration()
        configuration.tickMilliseconds = 40
        configuration.sessionSpacing = 0
        configuration.timing = RelayTiming.forTests
        configuration.deviceName = name
        let store = TransportSimStore()
        let simulator = PhoneSimulator(store: store, loop: group.next(), clock: clock, configuration: configuration) { reports.add($0) }
        await simulator.start()
        return TransportPhone(store: store, reports: reports, simulator: simulator)
    }

    private func pairNamed(_ manager: ConversationManager, _ name: String) async -> TransportPhone? {
        guard case .success(let code) = manager.phonePairingCode() else { return nil }
        let made = await namedPhone(name)
        guard (try? await made.simulator.pair(payload: code.payload)) != nil,
              await transportEventually(8, { await made.simulator.snapshot().reconciled }) else { return nil }
        return made
    }

    private func removalNotices(_ texts: [String]) -> Int { texts.filter { $0.contains("was removed from the Briglia app") }.count }

    func s6Pairing2() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = false
        ConversationManager.phonePairingRelaysForTesting = addresses
        defer {
            ConversationManager.phoneSecurityNoticesMutedForTesting = true
            ConversationManager.phonePairingRelaysForTesting = nil
        }
        await s6Commands()
        await s6Admission()
        s6Names()
        await s6SettingsWriter()
    }

    /// `/phones` and `/unpair` through the poll loop and the terminal.
    private func s6Commands() async {
        let manager = await fresh()
        let telegram = addTelegram(manager)
        guard let tab = await pairNamed(manager, "Tab"), let other = await pairNamed(manager, "Tab erase") else {
            log.check("MQ1 two phones were paired", false); return
        }
        _ = await transportEventually(4) { telegram.delivered.filter { $0.contains("was paired with the Briglia app") }.count == 2 }
        await transportPause(0.4)
        let entries = manager.pairedPhoneEntries() ?? []
        guard entries.count == 2, let tabEntry = entries.first(where: { $0.name == "Tab" }),
              let otherEntry = entries.first(where: { $0.name == "Tab erase" }) else {
            log.check("MQ1 two phones are listed by the names they gave", false, "\(entries.map(\.name))"); return
        }
        // The app is the latest channel (the pairings made it so).
        let latest = manager.ambientAddress == appChat
        var before = (tab.reports.shown.count, other.reports.shown.count, telegram.delivered.count)
        await manager._testProcessPolledUpdate(MidturnHarness.tgUpdate(9301, ["text": "/phones"]))
        await transportPause(0.4)
        let listed = telegram.delivered.dropFirst(before.2).contains { $0.contains(tabEntry.id) && $0.contains(otherEntry.id) }
        log.check("MQ1 /phones typed on Telegram while the app is the latest channel, through the poll loop: the list is answered on Telegram and no phone gets it",
                  latest && listed && tab.reports.shown.count == before.0 && other.reports.shown.count == before.1
                    && ConversationManager.telegramReplyScope == nil,
                  "latest \(latest) listed \(listed) telegram \(telegram.delivered.dropFirst(before.2))")
        // "/unpair Tab erase": the whole argument is a phone's name.
        before = (tab.reports.shown.count, other.reports.shown.count, telegram.delivered.count)
        let notices = manager.phoneSecurityNotices
        await manager._testProcessPolledUpdate(MidturnHarness.tgUpdate(9302, ["text": "/unpair Tab erase"]))
        let toldTab = await transportEventually(6) { self.removalNotices(tab.reports.shown.map(\.text)) == 1 }
        await transportPause(0.4)
        let answer = telegram.delivered.dropFirst(before.2)
        log.check("MQ2 /unpair through the poll loop, with a phone whose whole name ends in 'erase': that phone is removed, without the erase; the answer goes to Telegram and no second notice there; the phone that stays is told",
                  manager.pairedPhoneEntries() == [tabEntry] && manager.phoneLink?.snapshot().erasuresOwed == 0
                    && answer.count == 1 && answer.first?.contains("The chat stays readable") == true && manager.phoneSecurityNotices == notices && toldTab,
                  "left \(manager.pairedPhoneEntries()?.map(\.name) ?? []) owed \(manager.phoneLink?.snapshot().erasuresOwed ?? -1) answer \(answer) told \(toldTab)")
        // From the terminal: the answer goes to the terminal, and Telegram is told.
        let tgBefore = telegram.delivered.count
        let lines = await manager.handleTerminalCommand("/unpair \(tabEntry.id) erase") ?? []
        let toldTelegram = await transportEventually(4) { self.removalNotices(Array(telegram.delivered.dropFirst(tgBefore))) == 1 }
        log.check("MQ3 /unpair <id> erase typed in the terminal: the answer comes back to the terminal, the phone is removed and owed an erase, and Telegram is told (the removal was not asked there)",
                  lines.joined(separator: "\n").contains("Briglia tells it to erase its chat") && !lines.joined(separator: "\n").contains("will be erased")
                    && lines.joined(separator: "\n").contains("30 days") && manager.pairedPhoneEntries() == [] && manager.phoneLink?.snapshot().erasuresOwed == 1
                    && toldTelegram && manager.phoneSecurityNotices == notices + 1,
                  "lines \(lines) owed \(manager.phoneLink?.snapshot().erasuresOwed ?? -1) telegram \(toldTelegram)")
        let commands = await manager.handleTerminalCommand("/commands") ?? []
        log.check("MQ4 with the switch on the command list names /phones and /unpair",
                  commands.joined(separator: "\n").contains("/phones") && commands.joined(separator: "\n").contains("/unpair"))
        await tab.simulator.stop()
        await other.simulator.stop()
    }

    /// A code, a removal and a reset while memory is being replaced or an
    /// update has paused admission; a pairing that arrives then.
    private func s6Admission() async {
        let manager = await fresh()
        let telegram = addTelegram(manager)
        guard let solo = await pairNamed(manager, "Solo"), let entry = manager.pairedPhoneEntries()?.first else {
            log.check("MQ5 a phone was paired", false); return
        }
        _ = await transportEventually(4) { telegram.delivered.count == 1 }
        var codes: [String] = []
        func tryAll() {
            if case .failure(let why) = manager.phonePairingCode() { codes.append(why.code) } else { codes.append("made") }
            codes.append(manager.removePhone(entry.id, erase: true).code)
            codes.append(manager.resetPhoneLink().code)
        }
        manager.isRestoringMind = true
        tryAll()
        let held = manager.phoneStatus()["held"] as? String
        manager.isRestoringMind = false
        manager.admissionPaused = true
        tryAll()
        manager.admissionPaused = false
        log.check("MQ5 while the assistant's memory is being replaced, and while an update has paused it, a code, a removal and a reset are refused in those words and nothing changes: the phone is still paired, no erase is owed, the key is there",
                  codes == ["restoring", "restoring", "restoring", "updating", "updating", "updating"] && held == "restoring"
                    && manager.pairedPhoneEntries() == [entry] && manager.phoneLink?.snapshot().erasuresOwed == 0
                    && manager.phoneLink?.snapshot().pairingOpen == false && KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) != nil
                    && manager.phonePairingIsAdmitted,
                  "codes \(codes) held \(held ?? "nil")")
        // A code is open; then the memory is being replaced and a phone answers the code.
        guard case .success(let code) = manager.phonePairingCode() else { log.check("MQ6 a code was made", false); return }
        let notices = manager.phoneSecurityNotices
        manager.noteUserActivity(on: telegramAddress)
        manager.isRestoringMind = true
        let late = await namedPhone("Late")
        let asked = (try? await late.simulator.pair(payload: code.payload)) != nil
        await transportPause(1.0)
        let during = (manager.pairedPhoneEntries()?.count ?? -1, manager.phoneSecurityNotices - notices,
                      manager.phoneLink?.snapshot().pairingOpen ?? false, savedLatest() == telegramAddress)
        manager.isRestoringMind = false
        clock.advance(seconds: 6)
        let done = await transportEventually(10) { await late.simulator.snapshot().reconciled }
        let told = await transportEventually(4) { manager.phoneSecurityNotices == notices + 1 }
        log.check("MQ6 a pairing request that arrives while the assistant's memory is being replaced is not taken: nobody is paired, no notice is made, the latest channel does not move, the code stays open; when the replacement is over the phone's repeat pairs it and the notices are made",
                  asked && during.0 == 1 && during.1 == 0 && during.2 && during.3 && done && told && manager.pairedPhoneEntries()?.count == 2
                    && savedLatest() == appChat,
                  "asked \(asked) during \(during) done \(done) told \(told)")
        // A code whose save reports a failure after it replaced the file.
        _ = manager.phonePairingCode()
        manager.phoneLink?.diskForTesting.failNextSaveForTesting(of: LinkFile.pairings.rawValue, .after)
        var said = (code: "made", text: "")
        if case .failure(let why) = manager.phonePairingCode() { said = (why.code, why.text) }
        manager.phoneLink?.tickForTesting()
        log.check("MQ9 a code whose save reports a failure: the surface is told that no new code was made and that a code shown before may have stopped working (it is not told that nothing was changed), and after the recovery the status names no open offer of a surface",
                  said.code == "code_storage" && said.text.contains("may have stopped working") && !said.text.contains("Nothing was changed")
                    && (manager.phoneStatus()["pairing_serial"] as? Int) == 0 && manager.pairedPhoneEntries()?.count == 2,
                  "\(said) serial \(String(describing: manager.phoneStatus()["pairing_serial"]))")
        manager.cancelPhonePairing()
        await solo.simulator.stop()
        await late.simulator.stop()
    }

    /// What of a phone's own name a surface shows.
    private func s6Names() {
        let hostile = "\u{202E}evil\u{2066}\u{009B}31m name\u{2028}line\u{0007}\u{200B}\u{E000}\u{061C}!"
        let long = String(repeating: "x", count: 60)
        log.check("MQ7 a phone's name as a surface shows it: bidirectional overrides and isolates, C0 and C1 controls, line separators, zero-width and private-use characters are gone; an ordinary name with an apostrophe and an emoji is kept; 48 characters at most; an empty one is 'phone'",
                  ConversationManager.phoneDisplayName(hostile) == "evil31m nameline!"
                    && ConversationManager.phoneDisplayName("Matteo\u{2019}s iPhone \u{1F4F1}") == "Matteo\u{2019}s iPhone \u{1F4F1}"
                    && ConversationManager.phoneDisplayName(long).count == 48 && ConversationManager.phoneDisplayName(" \u{200B}\n ") == "phone",
                  "\(ConversationManager.phoneDisplayName(hostile).unicodeScalars.map { String($0.value, radix: 16) })")
    }

    /// The phone key is written beside the settings writer, not through
    /// it: a prepared settings change neither brings back a key that a
    /// reset removed nor removes one that a pairing made.
    private func s6SettingsWriter() async {
        let manager = await fresh()
        let made = await SettingsCapture.prepare(origin: "selftest", label: "MQ8 a name") {
            try? KeychainHelper.save(key: KeychainHelper.userNameKey, value: "MQ8 a name")
            return ["ok": true]
        }
        // The phone key appears after the change was prepared.
        var keyMade = false
        if case .success = manager.phonePairingCode() { keyMade = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) != nil }
        let own = made.change.map { $0.writes.keys.sorted() == [KeychainHelper.userNameKey] && $0.deletes.isEmpty } ?? false
        if let change = made.change { _ = await manager.settingsWriter.commit(change) }
        let stays = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) != nil
        // And the other way: prepared while the key is there, committed after a reset removed it.
        let second = await SettingsCapture.prepare(origin: "selftest", label: "MQ8 another name") {
            try? KeychainHelper.save(key: KeychainHelper.userNameKey, value: "MQ8 another name")
            return ["ok": true]
        }
        let reset = manager.resetPhoneLink()
        let ownAgain = second.change.map { !$0.writes.keys.contains(KeychainHelper.phoneLinkKeyKey) && !$0.deletes.contains(KeychainHelper.phoneLinkKeyKey) } ?? false
        if let change = second.change { _ = await manager.settingsWriter.commit(change) }
        log.check("MQ8 the phone key beside the settings writer: a settings change that was prepared before the key was made carries only its own writes and leaves the key; one prepared while the key was there does not bring it back after a reset removed it",
                  keyMade && own && stays && reset.ok && ownAgain && KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) == nil,
                  "made \(keyMade) own \(own) stays \(stays) reset \(reset.code) ownAgain \(ownAgain) after \(KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) != nil)")
    }
}
