import BrigliaLink
import NIOPosix

extension PhoneTransportSelftest {
    // This fresh pairing has one numbered item. Receipts persist the group
    // and positions. The text pieces themselves come back over the link.
    private struct PartialReceipts {
        let caller: String
        let pairing: Int64
        let generation: Int64
        let itemID: String

        func matches(_ stored: LinkStored) -> Bool {
            guard case .bytes(let bytes) = stored,
                  let document = try? LinkJSON.parse(bytes: bytes, maximumBytes: 16_384),
                  document.members?.count == 4, document.member("v") == .integer(1),
                  document.member("requests") == .array([]), document.member("dropped") == .array([]),
                  let devices = document.member("devices")?.arrayValue, devices.count == 1,
                  let ledger = devices.first, ledger.members?.count == 6,
                  ledger.member("key") == .string(caller), ledger.member("pairing") == .integer(pairing),
                  ledger.member("gen") == .integer(generation), ledger.member("accepted") == .integer(0),
                  ledger.member("admitted") == .integer(2),
                  let receipts = ledger.member("receipts")?.arrayValue, receipts.count == 2 else { return false }
            for (offset, receipt) in receipts.enumerated() {
                let position = LinkJSON.integer(Int64(offset + 1))
                guard receipt.members?.count == 6, receipt.member("n") == position,
                      receipt.member("mid") == .string(itemID), receipt.member("carrier") == .bool(true),
                      receipt.member("part") == position, receipt.member("of") == .integer(3),
                      receipt.member("state") == .string("admitted") else { return false }
            }
            return true
        }
    }

    static func linkPersistedRestart(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let caller = String(repeating: "a", count: 64)
        let expected = PartialReceipts(caller: caller, pairing: 1, generation: 0, itemID: "one")
        func sample(key: String? = nil, secondID: String = "one", part: Int = 2) -> LinkStored {
            let json = """
            {"v":1,"devices":[{"key":"\(key ?? caller)","pairing":1,"gen":0,"accepted":0,"admitted":2,"receipts":[
              {"n":1,"mid":"one","carrier":true,"part":1,"of":3,"state":"admitted"},
              {"n":2,"mid":"\(secondID)","carrier":true,"part":\(part),"of":3,"state":"admitted"}
            ]}],"requests":[],"dropped":[]}
            """
            return .bytes(Array(json.utf8))
        }
        let readable = expected.matches(sample()) && !expected.matches(.absent) && !expected.matches(.unreadable)
            && !expected.matches(.bytes(Array("{".utf8)))
        log.check("PPR1 the receipt reader requires a complete readable document", readable)
        let distinct = !expected.matches(sample(key: String(repeating: "b", count: 64)))
            && !expected.matches(sample(secondID: "two")) && !expected.matches(sample(part: 1)) && !expected.matches(sample(part: 3))
        log.check("PPR2 the receipt reader rejects another caller, mixed groups and wrong ordinals", distinct)
        guard readable && distinct else { return }

        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 1)
        await checkPersistedRestart(world)
        await world.stop()
    }

    private static func checkPersistedRestart(_ world: TransportWorld) async {
        let log = world.log
        let pairing = "PPR3 one phone pairs and both ends settle on one relay"
        guard world.servers.count == 1, let server = world.servers.first, world.endpoints.count == 1,
              await world.pairPhone(), world.phones.count == 1, let phone = world.phones.first else {
            log.check(pairing, false)
            return
        }
        func settled() async -> Bool {
            let one = await phone.simulator.relayStatus()
            let other = await world.assistant.relayStatus()
            return one?.waiting == 0 && other?.waiting == 0
                && one?.relays.first?.caughtUp == true && other?.relays.first?.caughtUp == true
        }
        let quiet = await transportEventually { await settled() }
        guard quiet else {
            log.check(pairing, false)
            return
        }
        await transportPause(0.4)
        let assistant = await world.assistant.snapshot()
        let caller = await phone.simulator.snapshot()
        guard await settled(), assistant.phase == .ready, assistant.devices.count == 1, let device = assistant.devices.first,
              !caller.indeterminate, caller.phase == .paired, caller.reconciled, caller.device == device.key.hex, caller.unanswered == 0,
              world.stores.texts.isEmpty else {
            log.check(pairing, false)
            return
        }
        log.check(pairing, true)

        let text = long("three parts", bytes: 70_000)
        await server.setFaults { $0.silentAfter = 2 }
        let submitted = "PPR4 one submission queues three parts with one item ID"
        guard (try? await phone.simulator.say(text)) == 3 else {
            log.check(submitted, false)
            return
        }
        // Read the sender's saved ID independently of the assistant's receipts.
        // PhoneLink.start only loads the document and returns any erase duties.
        var sender = PhoneLink(device: device.key, storage: phone.store.linkStorage)
        sender.start()
        let ids = sender.unansweredItemIDs
        guard sender.currentPhase == .paired, sender.wipeGeneration == assistant.wipeGeneration,
              sender.unanswered == 3, ids.count == 1, let id = ids.first else {
            log.check(submitted, false)
            return
        }
        log.check(submitted, true)

        let expected = PartialReceipts(caller: device.key.hex, pairing: device.pairingGeneration,
                                       generation: assistant.wipeGeneration, itemID: id)
        func partial() -> Bool {
            expected.matches(world.stores.disk.load(.receipts)) && world.stores.texts.isEmpty
        }
        let admitted = await transportEventually { partial() }
        if !admitted {
            let stored = world.stores.disk.load(.receipts)
            let hasTexts = !world.stores.texts.isEmpty
            let events = await server.publishedEvents()
            diagnosePartial(stored, expected: expected, hasTexts: hasTexts, events: events, target: caller.assistant)
            let remaining = await server.withRelay { $0.storedEvents }
            diagnoseParts(events, remaining: remaining, expected: expected, receiver: world.stores.secret,
                          sender: device.key, now: world.clock.now().seconds)
        }
        log.check("PPR5 only parts one and two are admitted with no text before restart", admitted)
        guard admitted else { return }

        let previous = world.assistant
        await world.restartAssistant()
        let recovered = await world.assistant.snapshot()
        let restart = "PPR6 the same two receipts survive restart with no text before replay"
        guard world.assistant !== previous, recovered.phase == .ready,
              recovered.devices.count == 1, let restored = recovered.devices.first,
              restored.key == device.key, restored.pairingGeneration == device.pairingGeneration,
              recovered.wipeGeneration == assistant.wipeGeneration, partial() else {
            log.check(restart, false)
            return
        }
        // Keep new durable publishes suppressed until replay can reach the new subscription.
        let subscribed = await transportEventually {
            await world.assistant.relayStatus()?.relays.first?.caughtUp == true
        }
        let intact = subscribed && partial()
        log.check(restart, intact)
        guard intact else { return }

        await server.setFaults { $0.silentAfter = nil }
        await server.replayEverything()
        world.clock.advance(seconds: 6)
        func deliveredOnce() async -> Bool {
            let state = await phone.simulator.snapshot()
            let texts = world.stores.texts
            return !state.indeterminate && state.phase == .paired && state.device == device.key.hex
                && state.unanswered == 0 && texts.count == 1 && texts[0].utf8.elementsEqual(text.utf8)
        }
        let whole = await transportEventually(60) { await deliveredOnce() }
        log.check("PPR7 replay delivers one byte-exact text and leaves nothing unanswered", whole)
        guard whole else { return }
        world.clock.advance(seconds: 16)
        await transportPause(0.6)
        log.check("PPR8 the single exact delivery and zero unanswered remain stable", await deliveredOnce())
    }

    private static func diagnosePartial(
        _ stored: LinkStored, expected: PartialReceipts, hasTexts: Bool, events: [NostrEvent], target: String?
    ) {
        // The server records attempts before applying its cutoff, including retries.
        // Count consecutive large publishes from the first such attempt, considering
        // only durable events in both directions. This says nothing about admission.
        if let target {
            var large = 0
            var run = 0
            var interrupted = false
            for event in events.suffix(512) where event.kind == GiftWrap.durableKind {
                if event.tags.first == ["p", target] && event.encodedByteCount >= 16_384 {
                    large += 1
                    if !interrupted { run += 1 }
                } else if large > 0 {
                    interrupted = true
                }
            }
            print("PPRDIAG largeSeen=\(large) initialRun=\(run)")
        } else {
            print("PPRDIAG largeSeen=unknown")
        }

        func summary(_ mismatch: String?, _ one: String = "unknown", _ two: String = "unknown") {
            let first = mismatch ?? (hasTexts ? "texts" : nil)
            print("PPRDIAG first=\(first ?? "none") r1=\(one) r2=\(two)"
                  + " texts=\(hasTexts ? "yes" : "no") lateMatch=\(first == nil ? "yes" : "no")")
        }
        let document: LinkJSON
        switch stored {
        case .absent: return summary("absent")
        case .unreadable: return summary("unreadable")
        case .bytes(let bytes):
            guard bytes.count <= 16_384 else { return summary("oversize") }
            guard let parsed = try? LinkJSON.parse(bytes: bytes, maximumBytes: 16_384) else { return summary("malformed") }
            document = parsed
        }

        // Follow matches in order, retaining the counts even after a mismatch.
        var first: String?
        func check(_ field: String, _ matches: Bool) -> String {
            if !matches && first == nil { first = field }
            return matches ? "ok" : "bad"
        }
        func count(_ field: String, _ value: Int64?, _ wanted: Int64) -> String {
            _ = check(field, value == wanted)
            guard let value, value >= 0 else { return "bad" }
            return value >= 100 ? "100+" : String(value)
        }
        func size(_ field: String, _ items: [LinkJSON]?, _ wanted: Int64) -> String {
            count(field, items.map { Int64($0.count) }, wanted)
        }
        let shape = check("document.shape", document.members?.count == 4)
        let version = check("version", document.member("v") == .integer(1))
        let requests = size("requests", document.member("requests")?.arrayValue, 0)
        let dropped = size("dropped", document.member("dropped")?.arrayValue, 0)
        let devices = document.member("devices")?.arrayValue
        let deviceCount = size("devices", devices, 1)
        print("PPRDIAG doc=\(shape) version=\(version) requests=\(requests) dropped=\(dropped) devices=\(deviceCount)")

        let ledger = devices?.first
        let ledgerShape = check("ledger.shape", ledger?.members?.count == 6)
        let caller = check("caller", ledger?.member("key") == .string(expected.caller))
        let pairing = check("pairing", ledger?.member("pairing") == .integer(expected.pairing))
        let generation = check("generation", ledger?.member("gen") == .integer(expected.generation))
        let accepted = count("accepted", ledger?.member("accepted")?.integerValue, 0)
        let admitted = count("admitted", ledger?.member("admitted")?.integerValue, 2)
        let receipts = ledger?.member("receipts")?.arrayValue
        let receiptCount = size("receipts", receipts, 2)
        print("PPRDIAG ledger=\(ledgerShape) caller=\(caller) pairing=\(pairing) gen=\(generation)"
              + " accepted=\(accepted) admitted=\(admitted) receipts=\(receiptCount)")

        // A short ledger can still tell us whether the available part is the expected one.
        func receiptIssue(_ receipt: LinkJSON?, at position: LinkJSON) -> String? {
            guard let receipt else { return "missing" }
            guard receipt.members?.count == 6 else { return "shape" }
            guard receipt.member("n") == position else { return "n" }
            guard receipt.member("mid") == .string(expected.itemID) else { return "mid" }
            guard receipt.member("carrier") == .bool(true) else { return "carrier" }
            guard receipt.member("part") == position else { return "part" }
            guard receipt.member("of") == .integer(3) else { return "of" }
            guard receipt.member("state") == .string("admitted") else { return "state" }
            return nil
        }
        let one = receiptIssue(receipts?.first, at: .integer(1))
        let two = receiptIssue(receipts?.dropFirst().first, at: .integer(2))
        if first == nil, let one { first = "receipt1." + one }
        if first == nil, let two { first = "receipt2." + two }
        summary(first, one ?? "ok", two ?? "ok")
    }

    private static func diagnoseParts(
        _ events: [NostrEvent], remaining: [NostrEvent]?, expected: PartialReceipts,
        receiver: LinkSecretKey, sender: LinkPublicKey, now: Int64
    ) {
        let target = receiver.publicKey
        var seen = Set<Int>()
        var storedParts = Set<Int>()
        func describe(_ event: NostrEvent) -> String {
            guard let opened = try? GiftWrap.unwrap(event, recipient: receiver, now: now, acceptSigner: { $0 == sender }),
                  let envelope = try? LinkEnvelope(rumor: opened.rumor, recipient: target) else { return "invalid" }
            guard case .chat = envelope.body, envelope.generation == expected.generation,
                  envelope.messageID == expected.itemID, let part = envelope.part, part.group == expected.itemID,
                  part.count == 3, (1...3).contains(part.index) else { return "other" }
            // Match the exact wrap in the later snapshot. A deleted wrap can have been accepted.
            if remaining?.contains(event) == true { storedParts.insert(part.index) }
            let prefix = seen.insert(part.index).inserted ? "" : "dup"
            return prefix + String(part.index)
        }

        // Addresses only classify traffic. Between large attempts show each intervening
        // category once, in first-seen order, even during a long run of retries.
        var attempts: [String] = []
        var intervening = Set<String>()
        var large = 0
        for event in events.suffix(512) where event.kind == GiftWrap.durableKind {
            let toReceiver = event.tags.first == ["p", target.hex]
            if toReceiver && event.encodedByteCount >= 16_384 {
                attempts.append(describe(event))
                large += 1
                if large == 6 { break }
                intervening.removeAll()
            } else if large > 0 {
                let category = toReceiver ? "small" : (event.tags.first == ["p", sender.hex] ? "toPhone" : "unknown")
                if intervening.insert(category).inserted { attempts.append(category) }
            }
        }
        let order = attempts.isEmpty ? "none" : attempts.joined(separator: ",")
        let parts = storedParts.sorted().map { String($0) }.joined(separator: ",")
        let stored = remaining == nil ? "unknown" : (parts.isEmpty ? "none" : parts)
        print("PPRDIAG attempts=\(order)")
        print("PPRDIAG storedSample=\(stored)")
    }
}
