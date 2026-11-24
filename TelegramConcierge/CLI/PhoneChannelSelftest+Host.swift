import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Host groups, part 1: the exchange, lazy start, stop as an admission
// barrier.
extension PhoneChannelSelftest {

    @MainActor
    static func hostExchange(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        await world.startRelays()
        world.service.start()
        let quiet = world.service.snapshot()
        await transportPause(0.2)
        log.check("CX1 started with nothing ever paired: no key, no phone file read or written, no relay set, and no receipts to ask about (the gate says `unknown`; the manager applies its own rule)",
                  quiet.pause == .noKey && !quiet.hasSet && !world.service.hasReceipts && world.service.removalGate() == .unknown
                    && world.disk.activity.saves == 0 && world.disk.activity.reads == 0
                    && world.keys.counts.saves == 0 && world.filesInDirectory().isEmpty,
                  "\(quiet.pause as Any) \(world.disk.activity) \(world.filesInDirectory())")
        let paired = await world.pairPhone()
        let after = world.service.snapshot()
        log.check("CX2 the first pairing offer saves the key and the relay addresses; the phone pairs and its session is reconciled",
                  paired && world.keys.counts.saves == 1 && after.devices.count == 1 && after.hasSet && after.paired == 1
                    && world.filesInDirectory().contains(PhoneLinkDisk.relaysFileName),
                  "paired \(paired) \(after.devices.count) \(world.filesInDirectory())")
        guard paired else { await world.stop(); return }
        let phone = world.phones[0]

        // Acknowledgement after durability.
        world.store.held = true
        _ = try? await phone.simulator.say("first words")
        let arrived = await transportEventually { world.store.saveCalls["first words"] == 1 }
        await transportPause(0.4)
        var blocked = 0
        if case .blocked(let ids) = world.service.removalGate() { blocked = ids.count }
        log.check("CX3 nothing is acknowledged before the carrier is saved: the core has the text, the phone has no answer, the gate names the carrier",
                  arrived && phone.reports.outcomes.isEmpty && blocked == 1, "\(phone.reports.outcomes) blocked \(blocked)")
        world.store.release()
        let answered = await transportEventually { phone.reports.outcomes == ["message"] }
        log.check("CX4 saved, then settled, then answered `message`: one carrier, its id a UUID, the gate clear again",
                  answered && world.store.order == ["first words"] && world.store.ids.allSatisfy { UUID(uuidString: $0) != nil }
                    && world.service.removalGate() == .clear, "\(phone.reports.outcomes) \(world.store.order)")

        let outcome = world.service.post("the reply")
        let shown = await transportEventually { world.shown() == ["the reply"] }
        log.check("CX5 a reply is appended to the outgoing log and reaches the phone as the assistant's",
                  outcome == .taken && shown && phone.reports.shown.first?.role == "assistant", "\(outcome) \(world.shown())")

        // A refusal no later try can change is counted, never thrown: the
        // manager parks what a channel throws for and tries it again.
        var wrongAddress = true
        let savesBefore = world.disk.activity.saves
        do { try await world.service.sendText(chatId: "elsewhere", text: "not for the app chat") } catch { wrongAddress = false }
        wrongAddress = wrongAddress && world.service.snapshot().refusedSends == 1 && world.disk.activity.saves == savesBefore
        // (Stage S10) Files are sent: with no file host in a test's
        // configuration (the default: nothing on the network can be
        // reached), a small one goes through the relays.
        var media = 0
        do { try await world.service.sendPhoto(chatId: PhoneLinkService.chatId, imageData: Data([1]), caption: nil, mimeType: "image/png"); media += 1 } catch {}
        do {
            try await world.service.sendDocument(
                chatId: PhoneLinkService.chatId, documentData: Data([1]), filename: "a.pdf", caption: nil, mimeType: "application/pdf")
            media += 1
        } catch {}
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "through the channel")
        let channel = await transportEventually {
            let seen = world.shown()
            return seen.count == 4 && seen[0] == "the reply" && seen[1].hasPrefix("inline ") && seen[2].hasPrefix("inline ") && seen[3] == "through the channel"
        }
        log.check("CX6 the channel: a text to the app chat is delivered; another chat id is refused (counted, not thrown, nothing written); files are sent (stage S10: through the relays, with no file host configured)",
                  wrongAddress && media == 2 && channel && world.service.snapshot().refusedSends == 1,
                  "\(wrongAddress) \(media) \(world.shown()) refused \(world.service.snapshot().refusedSends)")

        // One piece at a time, in the order the link admitted them.
        world.store.held = true
        _ = try? await phone.simulator.say("one")
        _ = try? await phone.simulator.say("two")
        let first = await transportEventually { world.store.saveCalls["one"] == 1 && world.service.snapshot().waiting == 1 }
        await transportPause(0.3)
        let onlyOne = world.store.saveCalls["two"] == nil
        world.store.release()
        let both = await transportEventually { world.store.order == ["first words", "one", "two"] && phone.reports.outcomes.count == 3 }
        log.check("CX7 the texts reach the core one at a time, in order: the second waits while the first is in the core",
                  first && onlyOne && both, "\(world.store.saveCalls) \(world.store.order)")

        // A typed request that changes something (since S11 every one has
        // a handler; `push_register` is the last one taken): settled with
        // its result, no carrier, nothing of the assistant run.
        if let request = laterRequest("c1") { try? await phone.simulator.request(request) }
        let settled = await transportEventually {
            phone.reports.reports.contains {
                if case .outcome(let id, let state, let ok, let code, _) = $0 { return id == "c1" && state == "result" && ok == true && code == "ok" }
                return false
            }
        }
        log.check("CX8 a typed request (`push_register`, stage S11) is settled with its result; no carrier, nothing of the assistant run",
                  settled && world.store.order.count == 3 && world.store.signInRuns.isEmpty, "\(phone.reports.outcomes)")
        await world.stop()
    }

    @MainActor
    static func hostLazy(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // A key, relay addresses, nothing paired: recovered, nothing dialled.
        do {
            let world = ChannelWorld(log, group)
            await world.startRelays()
            var entropy = SystemEntropy()
            world.keys.put(LinkSecretKey.generate(entropy: &entropy))
            try? world.disk.saveRelays(world.addresses)
            world.service.start()
            await transportPause(0.4)
            let snapshot = world.service.snapshot()
            let accepted = await world.accepted()
            log.check("CL1 a key and relay addresses but nothing paired: the link is ready and no relay is dialled",
                      snapshot.pause == nil && snapshot.phase == .ready && !snapshot.hasSet && snapshot.setsMade == 0 && accepted == 0,
                      "\(snapshot.pause as Any) sets \(snapshot.setsMade) accepted \(accepted)")
            let paired = await world.pairPhone()
            await world.restart()
            let again = await transportEventually { world.service.snapshot().hasSet }
            let reconciled = await transportEventually { await world.phones[0].simulator.snapshot().reconciled }
            let restarted = world.service.snapshot()
            log.check("CL2 a start with a paired phone recovers from the files, dials, and the phone's session is reconciled again",
                      paired && again && reconciled && restarted.devices.count == 1 && restarted.setsMade == 1 && restarted.recoveries == 1,
                      "paired \(paired) sets \(restarted.setsMade) recoveries \(restarted.recoveries)")

            // The key cannot be read: not "no key".
            world.keys.setUnreadable(true)
            await world.restart()
            await transportPause(0.2)
            let saves = world.disk.activity.saves
            let hidden = world.service.snapshot()
            let refused = world.service.post("while the key cannot be read")
            log.check("CL3 a key that cannot be read is not `no key`: no relay set, the gate unknown, a send refused without a save",
                      hidden.pause == .keyUnreadable && !hidden.hasSet && world.service.removalGate() == .unknown
                        && refused == .refused(.filesNotKnown) && world.disk.activity.saves == saves, "\(hidden.pause as Any) \(refused)")
            world.keys.setUnreadable(false)
            let back = await transportEventually { world.service.snapshot().pause == nil && world.service.snapshot().hasSet }
            log.check("CL4 read again at the next tick: recovered, dialled", back, "\(world.service.snapshot().pause as Any)")

            // The relay addresses cannot be read.
            world.disk.setUnreadableForTesting(PhoneLinkDisk.relaysFileName, true)
            await world.restart()
            await transportPause(0.2)
            let lost = world.service.snapshot()
            world.disk.setUnreadableForTesting(PhoneLinkDisk.relaysFileName, false)
            let found = await transportEventually { world.service.snapshot().pause == nil && world.service.snapshot().hasSet }
            log.check("CL5 relay addresses that cannot be read pause the link (never `no relays`); read again, it dials",
                      lost.pause == .relaysUnreadable && !lost.hasSet && found, "\(lost.pause as Any)")
            await world.stop()
        }
        // The key cannot be saved: no pairing is offered, nothing is left.
        do {
            let world = ChannelWorld(log, group)
            await world.startRelays()
            world.service.start()
            world.keys.setFailing(true)
            let offer = world.service.pairingOffer(relays: world.addresses, name: "Bree")
            log.check("CL6 a key that cannot be saved: no pairing offer (`storage`), no file, no relay set",
                      offer == .failure(.storage) && world.filesInDirectory().isEmpty && !world.service.snapshot().hasSet && !world.keys.counts.has,
                      "\(world.filesInDirectory())")
            await world.stop()
        }
    }

    @MainActor
    static func hostStop(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let device = await world.device() else {
            log.check("CS0 the world started", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        let before = world.service.snapshot()
        await world.service.stop()
        let saves = world.disk.activity.saves
        let reads = world.disk.activity.reads
        var thrown = 0
        var quiet = true
        do { try await world.service.sendText(chatId: PhoneLinkService.chatId, text: "after the stop") } catch { quiet = false }
        quiet = quiet && world.service.snapshot().refusedSends == 1
        do { try await world.service.sendPhoto(chatId: PhoneLinkService.chatId, imageData: Data(), caption: nil, mimeType: "image/png") } catch {
            if (error as? PhoneLinkRefusal) == .stopped { thrown += 1 }
        }
        let post = world.service.post("after the stop")
        let unpair = world.service.unpair(device)
        let wipe = world.service.wipe()
        let offer = world.service.pairingOffer(relays: world.addresses, name: "Bree")
        let gate = world.service.removalGate()
        world.service.tickForTesting()
        let stopped = world.service.snapshot()
        log.check("CS1 after stop() every entry refuses, each said as `stopped`: post, unpair, wipe, a pairing offer, a file; the channel's text is counted and not thrown; the gate is unknown",
                  thrown == 1 && quiet && post == .refused(.stopped) && unpair == .refused(.stopped) && wipe == .refused(.stopped)
                    && offer == .failure(.stopped) && gate == .unknown, "\(thrown) \(quiet) \(post) \(unpair) \(wipe) \(offer) \(gate)")
        log.check("CS2 and nothing was read, written, recovered or dialled by those calls",
                  world.disk.activity.saves == saves && world.disk.activity.reads == reads && !stopped.hasSet
                    && stopped.recoveries == before.recoveries && stopped.setsMade == before.setsMade && stopped.devices.count == 1,
                  "saves \(world.disk.activity.saves - saves) reads \(world.disk.activity.reads - reads)")

        // A start on the stopped instance is a start.
        world.service.start()
        let reconciled = await transportEventually { await phone.simulator.snapshot().reconciled && world.service.snapshot().relaysUp > 0 }
        let delivered = world.service.post("after the second start")
        let shown = await transportEventually { world.shown() == ["after the second start"] }
        let started = world.service.snapshot()
        log.check("CS3 started again: recovered from the files, a new relay set, the epoch moved, a reply reaches the phone",
                  reconciled && delivered == .taken && shown && started.recoveries == before.recoveries + 1
                    && started.setsMade == before.setsMade + 1 && started.epoch > stopped.epoch, "\(delivered) \(world.shown())")

        // A start on a running instance ends the former set and ticker.
        let former = world.service.currentSetForTesting()
        world.service.start()
        let latter = world.service.currentSetForTesting()
        let formerStatus = await former?.status()
        let ticksBefore = world.service.snapshot().ticks
        await transportPause(0.6)
        let ticks = world.service.snapshot().ticks - ticksBefore
        log.check("CS4 a start while running: another relay set, the former one ended, and one ticker (ticks in 0.6 s never exceed what one ticker's pause allows)",
                  former != nil && latter != nil && former !== latter && formerStatus?.up == 0 && ticks <= 17, "ticks \(ticks)")

        // A stop while the core holds a text.
        _ = await transportEventually { await phone.simulator.snapshot().reconciled }
        world.store.held = true
        _ = try? await phone.simulator.say("held across the stop")
        let inCore = await transportEventually { world.store.saveCalls["held across the stop"] == 1 }
        await world.service.stop()
        let savesAtStop = world.disk.activity.saves
        world.store.release()
        await transportPause(0.3)
        log.check("CS5 work that resumes after the stop gives the stopped link nothing: no save, no answer to the phone",
                  inCore && world.disk.activity.saves == savesAtStop && phone.reports.outcomes.isEmpty
                    && world.store.order == ["held across the stop"], "\(phone.reports.outcomes) \(world.store.order)")
        await world.restart()
        world.resendDue()
        let settled = await transportEventually { phone.reports.outcomes.count == 1 && dealt(phone.reports.outcomes.last) }
        log.check("CS6 the next process finds the carrier and settles the receipt; the phone learns it, and the text is not processed again",
                  settled && world.store.saveCalls["held across the stop"] == 1 && world.store.order == ["held across the stop"],
                  "\(phone.reports.outcomes) \(world.store.saveCalls)")
        await world.stop()
    }
}
