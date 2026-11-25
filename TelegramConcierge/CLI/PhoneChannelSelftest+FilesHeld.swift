import BrigliaLink
import Foundation

// Stage S10, Codex round 1, `manager-files-held` of `__phone-channel-selftest`:
// what happens while a file is caught in the middle of its upload. The fake
// Blossom hosts hold every upload unanswered (`FakeBlobHost.Faults.holdUploads`)
// until the check lets it go, so the link can change in between: a wipe, a
// phone paired, a phone paired again under the same key, a phone removed
// (R1). Every blob request goes to fake hosts on the loopback interface.
// FH3 checks the recipient rule itself: a same-key re-pairing is not made
// live here (see there).

extension PhoneManagerLab {
    /// A phone paired the way `pair` does it, without becoming the lab's
    /// first phone.
    func fhPhone(_ manager: ConversationManager) async -> TransportPhone? {
        let reports = TransportReports()
        var configuration = PhoneSimulator.Configuration()
        configuration.tickMilliseconds = 40
        configuration.sessionSpacing = 0
        configuration.timing = RelayTiming.forTests
        let store = TransportSimStore()
        let simulator = PhoneSimulator(store: store, loop: group.next(), clock: clock, configuration: configuration) { reports.add($0) }
        let made = TransportPhone(store: store, reports: reports, simulator: simulator)
        await simulator.start()
        guard await fhPairAgain(manager, made) else { return nil }
        phone = phone ?? made
        pairedPhones.append(made)
        return made
    }

    /// Pairs a phone that exists already (again, after a removal).
    private func fhPairAgain(_ manager: ConversationManager, _ phone: TransportPhone) async -> Bool {
        guard let service = manager.ensurePhoneLink(), case .success(let code) = service.pairingOffer(relays: addresses, name: "Bree"),
              (try? await phone.simulator.pair(payload: code)) != nil else { return false }
        return await transportEventually { await phone.simulator.snapshot().reconciled }
    }

    func fhHold(_ hosts: [FakeBlobHost], _ on: Bool) {
        for host in hosts { host.faults.holdUploads = on }
    }

    private func fhShows(_ phone: TransportPhone, file name: String) async -> Bool {
        await phone.simulator.shownFiles().contains { $0.name == name }
    }

    private func fhSaw(_ phone: TransportPhone, _ text: String) -> Bool {
        phone.reports.shown.contains { $0.text.contains(text) }
    }

    /// Starts a document for the app chat and waits until its upload is
    /// held at the first host.
    private func fhStartSend(_ manager: ConversationManager, _ hosts: [FakeBlobHost], name: String, caption: String, seed: UInt8)
        async -> (Task<Bool, Never>, Bool)
    {
        let held = hosts[0].heldUploads
        fhHold(hosts, true)
        let bytes = Data(flFile(6_000, seed: seed))
        let send = Task { @MainActor () -> Bool in
            do {
                try await manager.sendDocument(bytes, filename: name, caption: caption, mimeType: "application/pdf", to: PhoneLinkService.address)
                return true
            } catch {
                return false
            }
        }
        let caught = await transportEventually { hosts[0].heldUploads > held }
        return (send, caught)
    }

    func s10FilesHeld() async {
        let hosts = await flHosts(2)
        guard hosts.count == 2 else { log.check("SETUP-FH0 two fake hosts", false); return }
        defer { for host in hosts { Task { await host.stop() } } }
        flConfigure(hosts)
        defer { ConversationManager.phoneLinkConfigurationForTesting = ChannelWorld.configuration() }

        // FH1: a wipe while the file is being uploaded. Nothing is written
        // into the link after the wipe: no file, no caption, no notice that
        // names it; the upload's record stays for the upkeep to delete.
        do {
            let manager = await fresh()
            guard let first = await pair(manager), let service = manager.phoneLink else { log.check("FH1p a phone paired", false); return }
            let (send, caught) = await fhStartSend(manager, hosts, name: "FH1-wiped.pdf", caption: "FH1 caption", seed: 61)
            let wiped = service.wipe()
            fhHold(hosts, false)
            let sent = await send.value
            await transportPause(1.5)
            let leaked = await fhShows(first, file: "FH1-wiped.pdf")
            // What was uploaded and never posted: the upkeep deletes it
            // (the link's own upkeep may have done so already).
            let uploaded = hosts.contains { $0.requests.contains { $0.method == "PUT" && $0.status == 200 } }
            await service.upkeepFilesForTesting()
            let cleaned = await transportEventually(5) {
                hosts.allSatisfy { $0.stored.isEmpty } && service.blobs.known?.isEmpty == true
                    && hosts.contains { $0.requests.contains { $0.method == "DELETE" && $0.status == 200 } }
            }
            log.check("FH1 a wipe while a file is being uploaded: nothing is written into the link after it (no file, no caption, no notice naming it); the send fails and the upkeep deletes what was uploaded",
                      caught && wiped == .taken && !sent && !leaked && !fhSaw(first, "FH1 caption") && !fhSaw(first, "FH1-wiped.pdf")
                        && uploaded && cleaned,
                      "caught \(caught) wiped \(wiped) sent \(sent) leaked \(leaked) uploaded \(uploaded) cleaned \(cleaned) \(String(describing: service.blobs.known))")
            await endSection()
        }

        // FH2: a phone paired while the file is being uploaded gets neither
        // the file nor its caption; the phone paired before gets both.
        do {
            let manager = await fresh()
            guard let first = await pair(manager), manager.phoneLink != nil else { log.check("FH2p a phone paired", false); return }
            let (send, caught) = await fhStartSend(manager, hosts, name: "FH2-late.pdf", caption: "FH2 caption", seed: 62)
            guard let late = await fhPhone(manager) else { fhHold(hosts, false); log.check("FH2p a second phone paired", false); return }
            fhHold(hosts, false)
            let sent = await send.value
            let firstGot = await transportEventually { await self.fhShows(first, file: "FH2-late.pdf") && self.fhSaw(first, "FH2 caption") }
            await transportPause(1.0)
            let lateGot = await fhShows(late, file: "FH2-late.pdf")
            log.check("FH2 a phone paired while a file is being uploaded gets neither the file nor its caption; the phone paired before gets both",
                      caught && sent && firstGot && !lateGot && !fhSaw(late, "FH2 caption"),
                      "caught \(caught) sent \(sent) first \(firstGot) late \(lateGot)/\(fhSaw(late, "FH2 caption"))")
            await endSection()
        }

        // FH3: a phone paired again under the same key is a new pairing,
        // not the one the file was for. (The link refuses a key it retired
        // until 256 later removals have pushed it off the retired list, a
        // protocol bound rather than a proof that it can never happen during
        // an upload; it is not made live here: the rule itself is checked,
        // on the function both sends use.)
        do {
            var entropy = SystemEntropy()
            let a = LinkSecretKey.generate(entropy: &entropy).publicKey
            let b = LinkSecretKey.generate(entropy: &entropy).publicKey
            let c = LinkSecretKey.generate(entropy: &entropy).publicKey
            let audience = [a.hex: Int64(3), b.hex: Int64(4)]
            let now: [(key: LinkPublicKey, generation: Int64)] = [(a, 3), (b, 7), (c, 8)]
            let kept = PhoneLinkService.stillScoped(wipe: 2, audience: audience, linkWipe: 2, devices: now)
            let afterWipe = PhoneLinkService.stillScoped(wipe: 2, audience: audience, linkWipe: 3, devices: now)
            let notSender = PhoneLinkService.stillScoped(wipe: 2, audience: audience, linkWipe: 2, devices: now, except: a)
            let removed = PhoneLinkService.stillScoped(wipe: 2, audience: audience, linkWipe: 2, devices: [(c, 8)])
            log.check("FH3 the phones a file is still for: the same key paired under the same generation only (a key paired again under a new generation, a phone paired later, a removed phone: none of them); none after a wipe; never the sender",
                      kept.map(\.hex) == [a.hex] && afterWipe.isEmpty && notSender.isEmpty && removed.isEmpty,
                      "kept \(kept.map(\.hex)) afterWipe \(afterWipe.count) notSender \(notSender.count) removed \(removed.count)")
        }

        // FH4: a phone removed while the file is being uploaded: the file
        // and its caption go to the phone that stays.
        do {
            let manager = await fresh()
            guard let first = await pair(manager), let service = manager.phoneLink else { log.check("FH4p a phone paired", false); return }
            guard let second = await pair(manager), let secondKey = await deviceOf(second) else { log.check("FH4p a second phone paired", false); return }
            let (send, caught) = await fhStartSend(manager, hosts, name: "FH4-removed.pdf", caption: "FH4 caption", seed: 64)
            let removed = service.unpair(secondKey)
            fhHold(hosts, false)
            let sent = await send.value
            let firstGot = await transportEventually { await self.fhShows(first, file: "FH4-removed.pdf") && self.fhSaw(first, "FH4 caption") }
            await transportPause(1.0)
            let secondGot = await fhShows(second, file: "FH4-removed.pdf")
            log.check("FH4 a phone removed while a file is being uploaded gets neither the file nor its caption; the phone that stays gets both",
                      caught && removed == .taken && sent && firstGot && !secondGot && !fhSaw(second, "FH4 caption"),
                      "caught \(caught) removed \(removed) sent \(sent) first \(firstGot) second \(secondGot)/\(fhSaw(second, "FH4 caption"))")
            await endSection()
        }

        // FH5 (R3, Codex's recipe): the copy of a phone's photo for the
        // other phone is held in its upload; meanwhile the photo's text
        // arrives and the window for the photo runs out. The text still
        // takes the photo: one message with it, never a turn on the photo
        // alone. (The phone uploads to a host of its own, not held.)
        do {
            let phoneHosts = await flHosts(1)
            guard let phoneHost = phoneHosts.first else { log.check("SETUP-FH5 a fake host for the phone", false); return }
            defer { Task { await phoneHost.stop() } }
            let manager = await fresh()
            guard let sender = await pair(manager), let other = await fhPhone(manager), manager.phoneLink != nil else {
                log.check("FH5p two phones paired", false); return
            }
            let of = "fe00000000000005"
            let text = "FH5 the text of the photo"
            let held = hosts[0].heldUploads
            fhHold(hosts, true)
            _ = try? await sender.simulator.sendFile(flFile(5_000, seed: 65), mimeType: "image/png", fileClass: .photo, attachedTo: of, hosts: [phoneHost.base], client: flClient)
            let waiting = await transportEventually { manager.readPhoneMedia()?.count == 1 }
            let copying = await transportEventually { hosts[0].heldUploads > held }
            h.server.script([MidturnHarness.chatText("FH5 answered")])
            _ = try? await sender.simulator.say(text, itemID: of)
            await transportPause(0.5)
            ConversationManager.phoneMediaWindowSeconds = 0
            await manager.phoneFilesTick()
            await transportPause(0.5)
            ConversationManager.phoneMediaWindowSeconds = 120
            fhHold(hosts, false)
            let arrived = await transportEventually { manager._testMessages.contains { $0.content == text } }
            _ = await manager._testAwaitIdle()
            let joined = manager._testMessages.first { $0.content == text }?.imageFileNames.count == 1
            let alone = manager._testMessages.contains { $0.content.isEmpty && !$0.imageFileNames.isEmpty && $0.originChannel?.kind == .phone }
            let copied = await transportEventually { await other.simulator.shownFiles().count == 1 }
            log.check("FH5 a copy held in its upload does not keep the photo's text from joining it: the window runs out meanwhile, and still one message carries the text and the photo, with no turn on the photo alone; the other phone gets the copy",
                      waiting && copying && arrived && joined && !alone && copied,
                      "waiting \(waiting) copying \(copying) arrived \(arrived) joined \(joined) alone \(alone) copied \(copied)")
            await endSection()
        }

        // FH6 (R3): a wipe while a copy is held in its upload is taken at
        // once (it does not wait for the copy), and the copy is ended: the
        // other phone never gets it, and the upkeep deletes what was uploaded.
        do {
            let phoneHosts = await flHosts(1)
            guard let phoneHost = phoneHosts.first else { log.check("SETUP-FH6 a fake host for the phone", false); return }
            defer { Task { await phoneHost.stop() } }
            let manager = await fresh()
            guard let sender = await pair(manager), let other = await fhPhone(manager), let service = manager.phoneLink else {
                log.check("FH6p two phones paired", false); return
            }
            let held = hosts[0].heldUploads
            fhHold(hosts, true)
            h.server.script([MidturnHarness.chatText("FH6 answered")])
            _ = try? await sender.simulator.sendFile(flFile(4_000, seed: 66), mimeType: "application/pdf", name: "FH6.pdf", hosts: [phoneHost.base], client: flClient)
            let copying = await transportEventually { hosts[0].heldUploads > held }
            _ = await manager._testAwaitIdle()
            let wiped = service.wipe()
            fhHold(hosts, false)
            await service.awaitMirrorsForTesting()
            await transportPause(1.0)
            let leaked = await other.simulator.shownFiles().contains { $0.name == "FH6.pdf" }
            await service.upkeepFilesForTesting()
            let cleaned = await transportEventually(5) { service.blobs.known?.isEmpty == true && hosts.allSatisfy { $0.stored.isEmpty } }
            log.check("FH6 a wipe while a copy is held in its upload is taken at once, the copy is ended (the other phone never gets it) and the upkeep deletes what was uploaded",
                      copying && wiped == .taken && !leaked && service.fileMirrorCountsForTesting.lost >= 1 && cleaned,
                      "copying \(copying) wiped \(wiped) leaked \(leaked) counts \(service.fileMirrorCountsForTesting) cleaned \(cleaned)")
            await endSection()
        }
    }
}
