import BrigliaLink
import Foundation

// Stage S10, `manager-files-copy` of `__phone-channel-selftest` (plan §5.2):
// a file sent from one paired phone is copied to the assistant's other
// phones, as a phone's text is. Not back to the phone it came from, not to
// a phone paired after the file arrived, not to a removed phone; the copy is
// the computer's own upload, so its deletion after acknowledgement, the
// 72-hour sweep, a removal and a wipe count the phones it is for. Every blob
// request goes to fake Blossom hosts on the loopback interface; a voice note
// is transcribed by a test seam.

/// A phone made inside a seam closure (selftests only).
final class FCPhoneBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: TransportPhone?
    private var flag = false
    var phone: TransportPhone? {
        get { lock.lock(); defer { lock.unlock() }; return held }
        set { lock.lock(); held = newValue; lock.unlock() }
    }
    var done: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}

extension PhoneManagerLab {
    /// The phone's files as shown, and each one's role and origin.
    /// (S10, after chain 2ad57185) The in-flight sentinel, for a check that
    /// stops a phone and then moves the clock. First the fake relay must
    /// have seen one more connection end than `leftBefore` (a relay reads
    /// all of a connection's frames before its end); then a wrap that no
    /// phone made (a valid shape addressed to the assistant, not a gift wrap
    /// that opens) is pushed through the same relay, on the assistant's
    /// subscription, and waited for until the link's count of refused wraps
    /// (`unknownWraps`) went up. The relay forwards in order on the link's
    /// one connection and the relay set hands events over in order.
    ///
    /// What it observes is narrower than "the stopped phone is drained"
    /// (Codex S10 round 4): both observations are aggregate counters. Any
    /// connection ending satisfies the first, and any refused wrap the
    /// second. It is sound in the fixtures that use it (one fake relay, no
    /// other connection churn, delivery faults or competing invalid wraps
    /// at that point), and the callers' own checks (absent in the link's
    /// view, `heard` unchanged since the stop) fail if a late frame gets
    /// through. A check with churn, held deliveries or other rejections
    /// needs connection-specific closure evidence and an identifiable
    /// processed sentinel instead.
    func fcInFlightSentinel(_ service: PhoneLinkService, leftBefore: Int) async -> Bool {
        guard let relay, let me = service.assistantKeyHexForTesting else { return false }
        guard await transportEventually(30, { await relay.currentStats().left > leftBefore }) else { return false }
        let before = service.snapshot().unknownWraps
        func hex(_ count: Int) -> String { String((0..<count).map { _ in "0123456789abcdef".randomElement()! }) }
        let event = "{\"id\":\"\(hex(64))\",\"pubkey\":\"\(hex(64))\",\"created_at\":\(Int(Date().timeIntervalSince1970)),"
            + "\"kind\":\(GiftWrap.durableKind),\"tags\":[[\"p\",\"\(me)\"]],\"content\":\"sentinel\",\"sig\":\"\(hex(128))\"}"
        await relay.inject(.text("[\"EVENT\",\"\(RelaySet.subscription)\",\(event)]"))
        return await transportEventually { service.snapshot().unknownWraps > before }
    }

    private func fcFiles(_ phone: TransportPhone) async -> [(number: Int64, body: LinkEnvelope.Body, name: String?, fileClass: LinkEnvelope.FileClass?)] {
        await phone.simulator.shownFiles()
    }

    private func fcOpens(_ body: LinkEnvelope.Body?, _ plain: [UInt8]) async -> Bool {
        switch body {
        case .file(let description)?:
            guard case .bytes(let stored) = await flClient.download(description.url, maximumBytes: 1_000_000) else { return false }
            return (try? BlobCipher.decrypt(stored, description: description)) == plain
        case .inlineFile(let description, let data)?:
            return BlobCipher.fromBase64(data).flatMap { try? BlobCipher.decrypt($0, description: description) } == plain
        default:
            return false
        }
    }

    private func fcSHA(_ body: LinkEnvelope.Body?) -> String? {
        switch body {
        case .file(let description)?: return description.encryptedSHA256
        case .inlineFile(let description, _)?: return description.encryptedSHA256
        default: return nil
        }
    }

    /// (Stage S11) Moves the clock past every failed DELETE's retry time
    /// (PhoneBlobs.deleteRetries), so the next upkeep pass asks again.
    private func fcPastDeleteRetries(_ service: PhoneLinkService) {
        let latest = service.blobs.deleteRetries.values.map(\.next).max() ?? 0
        let wait = latest - clock.now().milliseconds
        if wait >= 0 { clock.advance(seconds: wait / 1_000 + 1) }
    }

    private func fcAcknowledged(_ service: PhoneLinkService, _ device: LinkPublicKey) -> Bool {
        service.snapshot().devices.first { LinkText.same($0.key.hex, device.hex) }.map { $0.acknowledged >= $0.counter } ?? false
    }

    func s10FilesCopy() async {
        let hosts = await flHosts(2)
        guard hosts.count == 2 else { log.check("SETUP-FC0 two fake hosts", false); return }
        defer { for host in hosts { Task { await host.stop() } } }
        flConfigure(hosts)
        defer {
            ConversationManager.phoneLinkConfigurationForTesting = ChannelWorld.configuration()
            ConversationManager.phoneVoiceTranscriberForTesting = nil
        }
        let manager = await fresh()
        guard let first = await pair(manager), let service = manager.phoneLink, let firstKey = await deviceOf(first) else {
            log.check("FC0p a phone paired", false); return
        }
        let bases = hosts.map(\.base)

        // FC1: one phone alone: nothing to copy. Then a second phone; a
        // document from the first is copied to the second only.
        h.server.script([MidturnHarness.chatText("FC1 alone answered")])
        _ = try? await first.simulator.sendFile(flFile(2_000, seed: 41), mimeType: "text/plain", name: "alone.txt", hosts: bases, client: flClient)
        let alone = await transportEventually { first.reports.outcomes.last == "message" }
        _ = await manager._testAwaitIdle()
        let aloneQuiet = service.fileMirrorCountsForTesting == (0, 0) && service.blobs.known?.isEmpty == true
        guard let second = await pair(manager), let secondKey = await deviceOf(second) else { log.check("FC1p a second phone paired", false); return }
        // The link's own upkeep deletes a copy as soon as it is
        // acknowledged; while the copies are looked at the hosts keep them
        // (their deletes fail), and FC2 lets them go.
        var keep = FakeBlobHost.Faults()
        keep.failDeletes = true
        for host in hosts { host.faults = keep }
        let pdf = flFile(20_000, seed: 42)
        h.server.script([MidturnHarness.chatText("FC1 answered")])
        let firstFilesBefore = await fcFiles(first).count
        _ = try? await first.simulator.sendFile(pdf, mimeType: "application/pdf", name: "preventivo.pdf", fileClass: .file, hosts: bases, client: flClient)
        let copied = await transportEventually { await self.fcFiles(second).count == 1 }
        _ = await manager._testAwaitIdle()
        await transportPause(0.4)
        let copy = await fcFiles(second).first
        let marks = await second.simulator.fileMarks[copy?.number ?? -1]
        let opens = await fcOpens(copy?.body, pdf)
        let record = service.blobs.known?.first
        // The sender's own uploads (its two files), on the first host.
        let phoneBlobs = Set(hosts[0].stored.keys).subtracting([record?.sha ?? "-"])
        let firstFilesAfter = await fcFiles(first).count
        log.check("FC1 a document from one phone is copied to the other phone once (none while it was the only phone): kind 15 with its name and class, marked `user` with the sender's short id, the computer's own upload (its own record, not the sender's blob), and it opens; the sender gets no copy back",
                  alone && aloneQuiet && copied && opens && copy?.name == "preventivo.pdf" && copy?.fileClass == .file
                    && marks?.role == .user && marks?.origin.map { LinkText.same($0, LinkEnvelope.shortID(of: firstKey)) } == true
                    && record != nil && fcSHA(copy?.body) == record?.sha && phoneBlobs.count == 2
                    && service.blobs.known?.count == 1 && service.fileMirrorCountsForTesting == (1, 0)
                    && firstFilesAfter == firstFilesBefore,
                  "alone \(alone) quiet \(aloneQuiet) copied \(copied) opens \(opens) \(String(describing: copy?.name)) marks \(String(describing: marks)) record \(String(describing: record?.sha)) phone blobs \(phoneBlobs.count) counts \(service.fileMirrorCountsForTesting) first \(firstFilesBefore)→\(firstFilesAfter)")

        // FC2: the second phone acknowledged the copy: the computer deletes
        // its own uploads, its bytes and its record; the sender's blob is
        // the sender's.
        let acknowledged = await transportEventually { self.fcAcknowledged(service, secondKey) }
        // (Stage S11) FC1c: while the hosts refuse the DELETEs, the link's
        // ticks (40 ms here, 1 s in production) do not ask them again at
        // every tick: one DELETE per host, then the backoff's minute. (Before
        // S11: some 86 per host in 4 seconds.)
        _ = await manager._testAwaitIdle()
        let copyTries = { hosts.map { $0.requests.filter { $0.method == "DELETE" && $0.path.contains(record?.sha ?? "-") }.count } }
        await transportPause(4.0)
        let refusedTries = copyTries()
        log.check("FC1c the hosts refuse the DELETEs of the acknowledged copy: over 4 seconds of link ticks with the clock not moved, each host was asked once (the backoff), and the record stays",
                  acknowledged && refusedTries == [1, 1] && service.blobs.known?.contains { $0.sha == record?.sha } == true, "\(refusedTries)")
        for host in hosts { host.faults = FakeBlobHost.Faults() }
        // (The backoff's first minute passes: the DELETEs are tried again.)
        clock.advance(seconds: PhoneBlobs.deleteBackoffSeconds[0])
        await service.upkeepFilesForTesting()
        let copySHA = record?.sha ?? "-"
        let deletes = hosts.map { $0.requests.filter { $0.method == "DELETE" && $0.status == 200 && $0.path.contains(copySHA) }.count }
        for host in hosts { host.faults = keep }
        log.check("FC2 the other phone acknowledged the copy: the computer deletes it on both hosts, then its bytes and its record; the sender's own upload is left alone",
                  record != nil && acknowledged && deletes == [1, 1] && hosts[0].stored[copySHA] == nil && hosts[1].stored[copySHA] == nil
                    && service.blobs.known?.isEmpty == true
                    && !FileManager.default.fileExists(atPath: service.blobs.filesDirectory.appendingPathComponent(copySHA).path)
                    && phoneBlobs.allSatisfy { hosts[0].stored[$0] != nil },
                  "acknowledged \(acknowledged) deletes \(deletes) known \(String(describing: service.blobs.known))")

        // FC3: a photo that names its text: copied once, as it waits. (Here
        // the text is sent once the photo's copy is in, so the text's copy
        // follows it; since R3 a copy is made outside the receiving queue,
        // and when its upload is slow the text's copy may come first: FH5.)
        let textID = "fc03000000000001"
        let photo = flFile(6_000, seed: 43)
        _ = try? await first.simulator.sendFile(photo, mimeType: "image/png", fileClass: .photo, attachedTo: textID, hosts: bases, client: flClient)
        let buffered = await transportEventually { first.reports.outcomes.last == "buffered" }
        let photoCopied = await transportEventually { await self.fcFiles(second).count == 2 }
        h.server.script([MidturnHarness.chatText("FC3 answered")])
        _ = try? await first.simulator.say("FC3 what about this", itemID: textID)
        let textCopied = await transportEventually { self.shownBy(second).contains("FC3 what about this") }
        _ = await manager._testAwaitIdle()
        await transportPause(0.4)
        let secondFiles3 = await fcFiles(second)
        let photoEntry = secondFiles3.last
        let photoOpens = await fcOpens(photoEntry?.body, photo)
        let textNumber = second.reports.shown.last { $0.text == "FC3 what about this" }?.number ?? -1
        log.check("FC3 a photo that names its text (`of`) is copied once, while it waits; the text's copy comes after it on the other phone; nothing is copied twice",
                  buffered && photoCopied && textCopied && photoEntry?.fileClass == .photo && (photoEntry?.number ?? .max) < textNumber
                    && secondFiles3.count == 2 && service.fileMirrorCountsForTesting == (2, 0) && photoOpens,
                  "buffered \(buffered) photo \(photoCopied) text \(textCopied) \(String(describing: photoEntry?.number)) < \(textNumber) counts \(service.fileMirrorCountsForTesting)")

        // FC4: a phone paired after the file arrived (while it was inside
        // the assistant) gets no copy; the phone paired before does.
        let third = FCPhoneBox()
        let voice = flFile(3_000, seed: 44)
        ConversationManager.phoneVoiceTranscriberForTesting = { _ in
            if third.phone == nil, !third.done {
                third.done = true
                third.phone = await self.pair(manager)
            }
            return .transcribed("FC4 the transcript")
        }
        h.server.script([MidturnHarness.chatText("FC4 answered")])
        _ = try? await first.simulator.sendFile(voice, mimeType: "audio/mp4", name: "voce.m4a", fileClass: .voice, hosts: bases, client: flClient)
        let voiceCopied = await transportEventually { await self.fcFiles(second).count == 3 }
        _ = await manager._testAwaitIdle()
        await transportPause(0.6)
        let voiceEntry = await fcFiles(second).last
        let voiceOpens = await fcOpens(voiceEntry?.body, voice)
        var thirdFiles = -1
        if let made = third.phone { thirdFiles = await fcFiles(made).count }
        log.check("FC4 a phone paired while a voice note was being taken in gets no copy of it; the phone paired before gets it, as a voice note",
                  third.phone != nil && voiceCopied && voiceEntry?.fileClass == .voice && thirdFiles == 0
                    && voiceOpens && service.fileMirrorCountsForTesting == (3, 0),
                  "third \(third.phone != nil) copied \(voiceCopied) class \(String(describing: voiceEntry?.fileClass)) third files \(thirdFiles) counts \(service.fileMirrorCountsForTesting)")
        guard let thirdPhone = third.phone, let thirdKey = await deviceOf(thirdPhone) else { return }

        // FC5: a phone removed while the file was inside the assistant gets
        // no copy; the copy goes to the phone that stays.
        let gone = FCPhoneBox()
        ConversationManager.phoneVoiceTranscriberForTesting = { _ in
            if !gone.done {
                gone.done = true
                _ = manager.phoneLink?.unpair(secondKey)
            }
            return .transcribed("FC5 the transcript")
        }
        let secondBefore = await fcFiles(second).count
        h.server.script([MidturnHarness.chatText("FC5 answered")])
        _ = try? await first.simulator.sendFile(flFile(3_500, seed: 45), mimeType: "audio/mp4", fileClass: .voice, hosts: bases, client: flClient)
        let toThird = await transportEventually { await self.fcFiles(thirdPhone).count == 1 }
        _ = await manager._testAwaitIdle()
        await transportPause(0.6)
        let secondAfter = await fcFiles(second).count
        log.check("FC5 a phone removed while a voice note was being taken in gets no copy; the copy goes to the phone that stays",
                  gone.done && toThird && secondAfter == secondBefore && service.fileMirrorCountsForTesting == (4, 0),
                  "removed \(gone.done) third \(toThird) second \(secondBefore)→\(secondAfter) counts \(service.fileMirrorCountsForTesting)")
        ConversationManager.phoneVoiceTranscriberForTesting = nil

        // FC6: a copy the other phone has not acknowledged is not deleted.
        _ = await transportEventually { self.fcAcknowledged(service, thirdKey) }
        for host in hosts { host.faults = FakeBlobHost.Faults() }
        // (Stage S11) The copies whose DELETEs the hosts refused until now
        // wait for their retry times: the clock is moved past the latest.
        fcPastDeleteRetries(service)
        await service.upkeepFilesForTesting()
        thirdPhone.store.failStores(1_000)
        h.server.script([MidturnHarness.chatText("FC6 answered")])
        _ = try? await first.simulator.sendFile(flFile(4_000, seed: 46), mimeType: "text/plain", name: "FC6.txt", hosts: bases, client: flClient)
        _ = await transportEventually { service.fileMirrorCountsForTesting.mirrored == 5 }
        _ = await manager._testAwaitIdle()
        await transportPause(0.6)
        await service.upkeepFilesForTesting()
        let owed = service.blobs.known?.first
        let owedSHA = owed?.sha ?? "-"
        log.check("FC6 a copy the other phone has not acknowledged (its store fails) is kept on both hosts by the upkeep",
                  owed != nil && service.blobs.known?.count == 1 && hosts[0].stored[owedSHA] != nil && hosts[1].stored[owedSHA] != nil,
                  "\(String(describing: service.blobs.known))")

        // FC7: 72 hours: the copy's uploads are swept although that phone
        // still owes it; its bytes and record stay. (The phone that owes it
        // is away from here on, for FC7b.)
        let leftBefore = await relay?.currentStats().left ?? 0
        await thirdPhone.simulator.stop()
        // (S10, after chain 2ad57185.) Positive evidence instead of a fixed
        // pause, then the clock in two steps.
        // - No frame of the stopped phone is still in flight: the in-flight
        //   sentinel (`fcInFlightSentinel`) is handled by the link only
        //   after everything the phone published before its connection
        //   ended. A frame handled after a jump would make it present.
        // - An upkeep pass takes its list of present phones when it is
        //   started and reads the clock when its task runs: a pass the link
        //   started just before one 72-hour jump swept after it with the
        //   phone still in its list and uploaded the copy again at once
        //   (the stress FAIL of that chain). So: first past the presence
        //   window only (nothing is old enough to sweep), then every pass
        //   started before that is waited for and one more runs, and the
        //   link's own view must say absent; only then past the 72 hours.
        // - `heardAtStop`: the phone stays unheard from its stop on.
        let drained = await fcInFlightSentinel(service, leftBefore: leftBefore)
        let heardAtStop = service.snapshot().heard[thirdKey.hex]
        clock.advance(seconds: AssistantLink.presenceSeconds + 1)
        await service.upkeepFilesForTesting()
        let thirdAway = !service.isConnected(thirdKey)
        clock.advance(seconds: PhoneBlobs.sweepSeconds + 60 - AssistantLink.presenceSeconds - 1)
        await service.upkeepFilesForTesting()
        let thirdSilent = service.snapshot().heard[thirdKey.hex] == heardAtStop
        log.check("FC7 72 hours: the copy's uploads are deleted although the phone it is for still owes it; its local bytes and record stay",
                  drained && thirdAway && thirdSilent && owed != nil && hosts[0].stored[owedSHA] == nil && hosts[1].stored[owedSHA] == nil && service.blobs.known?.count == 1
                    && FileManager.default.fileExists(atPath: service.blobs.filesDirectory.appendingPathComponent(owedSHA).path),
                  "drained \(drained) away \(thirdAway) silent \(thirdSilent) \(String(describing: service.blobs.known))")

        // FC7b (Codex round 1, note 7): after the sweep the copy is
        // uploaded again only while a phone that still owes it is present:
        // not because the sender is. (Counted from the sweep on: the link's
        // own upkeep runs meanwhile too.)
        let reuploadsBefore = service.blobs.reuploads
        h.server.script([MidturnHarness.chatText("FC7b answered")])
        _ = try? await first.simulator.say("FC7b the sender is here")
        let senderHere = await transportEventually { service.isConnected(firstKey) }
        _ = await manager._testAwaitIdle()
        await service.upkeepFilesForTesting()
        let notAgain = hosts[0].stored[owedSHA] == nil && hosts[1].stored[owedSHA] == nil && service.blobs.reuploads == reuploadsBefore
            && service.snapshot().heard[thirdKey.hex] == heardAtStop  // (the owing phone still not heard since its stop)
        await thirdPhone.simulator.start()
        let thirdHere = await transportEventually { service.isConnected(thirdKey) }
        await service.upkeepFilesForTesting()
        let again = hosts[0].stored[owedSHA] != nil && hosts[1].stored[owedSHA] != nil && service.blobs.reuploads > reuploadsBefore
        log.check("FC7b after the sweep the copy is uploaded again only while the phone that owes it is present: not while only the sender is",
                  owed != nil && senderHere && notAgain && thirdHere && again,
                  "sender \(senderHere) notAgain \(notAgain) third \(thirdHere) again \(again) reuploads \(reuploadsBefore)→\(service.blobs.reuploads)")

        // FC8: the only phone that owes the copy is removed: nothing owes
        // it, so the upkeep deletes its bytes and record.
        let removed = manager.phoneLink?.unpair(thirdKey) == .taken
        await service.upkeepFilesForTesting()
        log.check("FC8 the phone that owed the copy is removed: the copy is owed by nobody, and the upkeep deletes its bytes and its record",
                  owed != nil && removed && service.blobs.known?.isEmpty == true
                    && !FileManager.default.fileExists(atPath: service.blobs.filesDirectory.appendingPathComponent(owedSHA).path),
                  "removed \(removed) \(String(describing: service.blobs.known))")
        thirdPhone.store.failStores(0)

        // FC9: a wipe empties the outgoing log: a copy still owed is
        // deleted on both hosts by the next upkeep.
        guard let fourth = await pair(manager) else { log.check("FC9p another phone paired", false); return }
        fourth.store.failStores(1_000)
        h.server.script([MidturnHarness.chatText("FC9 answered")])
        _ = try? await first.simulator.sendFile(flFile(4_500, seed: 47), mimeType: "text/plain", name: "FC9.txt", hosts: bases, client: flClient)
        _ = await transportEventually { service.fileMirrorCountsForTesting.mirrored == 6 }
        _ = await manager._testAwaitIdle()
        await transportPause(0.6)
        let wiped = service.blobs.known?.first
        let wipedSHA = wiped?.sha ?? "-"
        let held = hosts[0].stored[wipedSHA] != nil
        let wipe = service.wipe()
        await service.upkeepFilesForTesting()
        log.check("FC9 a wipe while a phone still owes a copy: the next upkeep deletes the copy on both hosts, then its bytes and record",
                  wiped != nil && held && wipe == .taken && hosts[0].stored[wipedSHA] == nil && hosts[1].stored[wipedSHA] == nil
                    && service.blobs.known?.isEmpty == true,
                  "wiped \(String(describing: wiped?.sha)) held \(held) wipe \(wipe) \(String(describing: service.blobs.known))")
        fourth.store.failStores(0)
        await first.simulator.stop()
        await second.simulator.stop()
        await thirdPhone.simulator.stop()
        await fourth.simulator.stop()
        await endSection()
    }
}
