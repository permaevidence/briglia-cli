import BrigliaLink

extension PhoneTransportSelftest {
    private struct RetryEntropy: LinkEntropySource {
        private var byte: UInt8 = 0

        mutating func nextBytes(_ count: Int) -> [UInt8] {
            byte &+= 1
            return Array(repeating: byte, count: count)
        }
    }

    // Let PhoneLink write the paired document. Each scenario loads its own
    // copy, with no pending hello to interfere with the numbered retries.
    private static func retryPair(at now: LinkTime) throws -> (device: LinkPublicKey, assistant: LinkPublicKey, bytes: [UInt8]) {
        var entropy = RetryEntropy()
        let device = LinkSecretKey.generate(entropy: &entropy)
        let assistant = LinkSecretKey.generate(entropy: &entropy)
        let disk = TransportDisk()
        var phone = PhoneLink(device: device.publicKey, storage: TransportStorage(disk: disk))
        phone.start()
        let offer = try PairingOffer(assistant: assistant.publicKey, relays: ["wss://relay.invalid"],
                                     secret: entropy.nextBytes(PairingOffer.secretBytes), name: "Test", expiresAt: now.seconds + 60)
        _ = try phone.pair(with: offer, deviceName: "Phone", app: "briglia-sim", platform: "sim", now: now)
        let ok = try ControlMessage(.pairOK, [.init("pairing", .integer(1)), .init("wipe", .integer(7))])
        let rumor = try LinkEnvelope(body: .control(ok), sentAt: now).rumor(from: assistant.publicKey, to: device.publicKey)
        let wrap = try GiftWrap.wrap(rumor, author: assistant, recipient: device.publicKey, delivery: .durable,
                                     now: now.seconds, entropy: &entropy)
        var intake = LinkIntake()
        guard case .opened(let opened) = intake.take(wrap, recipient: device, now: now, admits: phone.admitsSigner)
        else { throw LinkFailure.transport }
        _ = phone.receive(opened, now: now, entropy: &entropy)
        guard phone.currentPhase == .paired, case .bytes(let bytes) = disk.load(.app) else { throw LinkFailure.notReady }
        return (device.publicKey, assistant.publicKey, bytes)
    }

    static func linkRetryClock(_ log: TransportLog) {
        let now = LinkTime(milliseconds: 1_800_000_000_123)
        let ready = now.adding(seconds: 7)
        let due = ready.adding(seconds: 5)
        func before(_ time: LinkTime) -> LinkTime { LinkTime(milliseconds: time.milliseconds - 1) }
        var entropy = RetryEntropy()
        var label = "RCL01 paired phone loads in memory with no pending items"
        do {
            let pair = try retryPair(at: now)
            func phone(_ disk: TransportDisk) throws -> PhoneLink {
                try disk.save(.app, pair.bytes)
                var link = PhoneLink(device: pair.device, storage: TransportStorage(disk: disk))
                link.start()
                guard link.currentPhase == .paired, link.wipeGeneration == 7, link.unanswered == 0 else { throw LinkFailure.notReady }
                return link
            }
            func rumors(_ effects: [PhoneEffect]) throws -> [NostrRumor] {
                try effects.map { effect in
                    guard case .transmit(let send) = effect, send.delivery == .durable, send.recipient == pair.assistant
                    else { throw LinkFailure.transport }
                    return send.rumor
                }
            }
            func tick(_ link: inout PhoneLink, _ time: LinkTime) throws -> [NostrRumor] {
                try rumors(link.tick(now: time, entropy: &entropy))
            }
            let disk = TransportDisk()
            var slow = try phone(disk)
            log.check(label, true)

            label = "RCL02 multipart chat samples once after its one save"
            let chat = LinkEnvelope.Body.chat(long("retry clock", bytes: 70_000))
            let saves = disk.saveCount
            var samples: [Int] = []
            let first = try rumors(slow.compose(chat, now: now, entropy: &entropy, itemID: "chat", retryClock: {
                samples.append(disk.saveCount)
                return ready
            }))
            log.check(label, samples == [saves + 1] && disk.saveCount == saves + 1 && slow.unanswered == 3)

            label = "RCL03 three distinct parts keep the original timestamp, sequence and generation"
            let parts = try first.map { try LinkEnvelope(rumor: $0, recipient: pair.assistant) }
            log.check(label, parts.count == 3 && parts.enumerated().allSatisfy { offset, part in
                part.number == Int64(offset + 1) && part.generation == 7 && part.sentAt == now &&
                    part.messageID == "chat" && part.part?.index == offset + 1 && part.part?.count == 3
            })

            label = "RCL04 no duplicate at handoff or one millisecond before the first retry"
            log.check(label, try tick(&slow, ready).isEmpty && tick(&slow, before(due)).isEmpty)
            label = "RCL05 all three parts retry in order five seconds after handoff"
            log.check(label, try tick(&slow, due) == first && first.count == 3)
            label = "RCL06 the next interval remains fifteen seconds"
            let second = due.adding(seconds: 15)
            log.check(label, try tick(&slow, before(second)).isEmpty && tick(&slow, second) == first && samples.count == 1)

            label = "RCL07 legacy compose writes and transmits identical bytes"
            let legacyDisk = TransportDisk()
            var legacy = try phone(legacyDisk)
            let original = try rumors(legacy.compose(chat, now: now, entropy: &entropy, itemID: "chat"))
            guard case .bytes(let saved) = disk.load(.app), case .bytes(let old) = legacyDisk.load(.app)
            else { throw LinkFailure.storage(.app) }
            log.check(label, saved == old && original == first)
            label = "RCL08 without a retry clock the first interval starts at compose time"
            let legacyDue = now.adding(seconds: 5)
            log.check(label, try tick(&legacy, before(legacyDue)).isEmpty && tick(&legacy, legacyDue) == original)

            label = "RCL09 a singleton skips the clock and retries at its original deadline"
            var mixed = try phone(TransportDisk())
            var reads = 0
            let single = try rumors(mixed.compose(.chat("earlier"), now: now, entropy: &entropy, retryClock: {
                reads += 1
                return ready
            }))
            log.check(label, try reads == 0 && single.count == 1 && tick(&mixed, before(legacyDue)).isEmpty &&
                      tick(&mixed, legacyDue) == single)

            label = "RCL10 a slow inline file leaves an older retry due"
            let sealed = try BlobCipher.seal(Array(repeating: 42, count: 40_000), entropy: &entropy)
            let description = BlobCipher.description(of: sealed, url: DirectMessage.inlineURL, mimeType: "application/octet-stream")
            let body = LinkEnvelope.Body.inlineFile(description, BlobCipher.base64(sealed.stored))
            let started = legacyDue.adding(seconds: 10)
            let finished = started.adding(seconds: 7)
            let file = try rumors(mixed.compose(body, attachedTo: "caption", now: started, entropy: &entropy,
                                                itemID: "file", fileName: "test.bin", fileClass: .file, retryClock: {
                reads += 1
                return finished
            }))
            log.check(label, try reads == 1 && file.count > 1 && tick(&mixed, finished) == single)
            label = "RCL11 all inline parts keep their time and retry five seconds after handoff"
            let fileDue = finished.adding(seconds: 5)
            let envelopes = try file.map { try LinkEnvelope(rumor: $0, recipient: pair.assistant) }
            let intact = envelopes.enumerated().allSatisfy { offset, part in
                part.sentAt == started && part.number == Int64(offset + 2) && part.part?.index == offset + 1 &&
                    part.part?.count == file.count && part.attachedTo == "caption" && part.fileName == "test.bin"
            }
            log.check(label, try intact && tick(&mixed, before(fileDue)).isEmpty && tick(&mixed, fileDue) == file)

            label = "RCL12 a backwards clock cannot shorten the first interval"
            var backwards = try phone(TransportDisk())
            let split = LinkEnvelope.Body.chat(String(repeating: "x", count: 49_000))
            var backwardsReads = 0
            let sent = try rumors(backwards.compose(split, now: now, entropy: &entropy, retryClock: {
                backwardsReads += 1
                return now.adding(seconds: -7)
            }))
            log.check(label, try backwardsReads == 1 && sent.count > 1 && tick(&backwards, before(legacyDue)).isEmpty &&
                      tick(&backwards, legacyDue) == sent)

            label = "RCL13 failed save leaves no item, clock sample or retry"
            let faulty = TransportDisk()
            var failing = try phone(faulty)
            var failedReads = 0
            func refused() throws -> Bool {
                do {
                    _ = try failing.compose(split, now: now, entropy: &entropy, retryClock: {
                        failedReads += 1
                        return ready
                    })
                    return false
                } catch LinkFailure.storage(.app) { return true }
            }
            faulty.fail(.app, .before)
            log.check(label, try refused() && failedReads == 0 && failing.currentPhase == .paired &&
                      failing.unanswered == 0 && tick(&failing, ready).isEmpty)
            label = "RCL14 indeterminate save pauses without sampling and replays after reload"
            faulty.fail(.app, .after, unreadable: true)
            let paused = try refused() && failing.currentPhase == .paused && tick(&failing, ready).isEmpty
            faulty.makeUnreadable(.app, false)
            failing.start()
            log.check(label, try paused && failedReads == 0 && failing.currentPhase == .paired && failing.unanswered > 1 &&
                      tick(&failing, ready).count == failing.unanswered)
        } catch {
            log.check(label, false, String(describing: error))
        }
    }
}
