extension BrigliaLinkSelfCheck {
    /// The worked examples printed in NIP-59 and NIP-17: gift wraps made by
    /// other people's implementations, with the keys the NIPs print.
    static func checkExamples(_ log: CheckLog) {
        guard let file = log.pinnedJSON("nip-examples.json", code: "EX0") else { return }
        let wraps = file.list("wraps")
        log.check("EX0 the three example wraps are present", wraps.count == 3, "\(wraps.count)")
        for vector in wraps {
            let name = vector.text("name")
            guard let recipient = try? LinkSecretKey(hex: vector.text("recipient_secret")),
                  let wrap = try? NostrEvent(json: vector.text("wrap_json"), maximumBytes: 100_000) else {
                log.check("EX1 \(name): reads", false)
                continue
            }
            log.check("EX1 \(name): id and signature verify", (try? wrap.verify()) != nil)
            log.check("EX2 \(name): this module writes the same JSON text", sameBytes(wrap.encoded(), vector.text("wrap_json")))
            let opened = try? GiftWrap.unwrap(wrap, recipient: recipient, now: wrap.createdAt) { _ in true }
            log.check("EX3 \(name): opens to the expected rumor", sameBytes(opened?.rumor.encoded(), vector.text("rumor_json")),
                      "got \(opened?.rumor.encoded() ?? "a refusal")")
            log.check("EX4 \(name): the seal's signer is the expected author", opened?.signer.hex == vector.text("seal_pubkey"))
        }
    }

    /// Valid messages made by the second implementation
    /// (scripts/phonelink_vectors.py): this module must read every one and,
    /// given the same random bytes, write every one byte for byte.
    static func checkCross(_ log: CheckLog) {
        guard let file = log.pinnedJSON("cross-python.json", code: "XP0") else { return }
        log.check("XP0 the fixture has its 6 payloads, 5 events and 6 wraps",
                  file.list("payloads").count == 6 && file.list("events").count == 5 && file.list("wraps").count == 6)
        checkCrossPayloads(log, file.list("payloads"))
        checkCrossEvents(log, file.list("events"))
        checkCrossWraps(log, file.list("wraps"))
        checkSwiftMade(log)
    }

    /// Gift wraps this module made with fresh randomness and that the
    /// second implementation opened before they were written to the file.
    /// Opening them again here keeps wraps of that build readable.
    private static func checkSwiftMade(_ log: CheckLog) {
        guard let file = log.pinnedJSON("cross-swift.json", code: "XS0") else { return }
        let wraps = file.list("wraps")
        log.check("XS0 the fixture has its 4 wraps", wraps.count == 4, "\(wraps.count)")
        for (index, vector) in wraps.enumerated() {
            let number = index + 1
            guard let recipient = try? LinkSecretKey(hex: vector.text("recipient_secret")),
                  let wrap = try? NostrEvent(json: vector.text("wrap_json"), maximumBytes: 100_000) else {
                log.check("XS1 wrap \(number): reads", false)
                continue
            }
            let durable = vector.text("delivery") == "durable"
            log.check("XS1 wrap \(number): is the \(durable ? "stored" : "ephemeral") kind and verifies",
                      wrap.kind == (durable ? GiftWrap.durableKind : GiftWrap.ephemeralKind) && (try? wrap.verify()) != nil)
            let opened = try? GiftWrap.unwrap(wrap, recipient: recipient, now: wrap.createdAt) { $0.hex == vector.text("author_pubkey") }
            log.check("XS2 wrap \(number): opens to the text the second implementation read",
                      sameBytes(opened?.rumor.content, vector.text("text")) && opened?.rumor.kind == Int(vector.number("kind")))
            log.check("XS3 wrap \(number): the seal's signer is the recorded author", opened?.signer.hex == vector.text("author_pubkey"))
        }
    }

    private static func checkCrossPayloads(_ log: CheckLog, _ payloads: [LinkJSON]) {
        for vector in payloads {
            let name = vector.text("name")
            guard let first = try? LinkSecretKey(hex: vector.text("sec1")), let second = try? LinkSecretKey(hex: vector.text("sec2")),
                  let key = try? NIP44.conversationKey(secret: first, peer: second.publicKey),
                  let reverse = try? NIP44.conversationKey(secret: second, peer: first.publicKey) else {
                log.check("XP1 payload \(name): keys", false)
                continue
            }
            log.check("XP1 payload \(name): the conversation key, from both sides",
                      LinkHex.encode(key.bytes) == vector.text("conversation_key") && key.bytes == reverse.bytes)
            let long = vector.member("plaintext") == nil
            let plaintext = long ? String(repeating: vector.text("repeat"), count: Int(vector.number("count"))) : vector.text("plaintext")
            let made = try? NIP44.encrypt(plaintext, key: key, nonce: vector.hexBytes("nonce"))
            if long {
                log.check("XP2 payload \(name): this module writes the same payload (checksum)",
                          made.map { LinkHex.encode(LinkDigest.sha256(Array($0.utf8))) } == vector.text("payload_sha256"))
                log.check("XP3 payload \(name): and reads it", made.flatMap { try? NIP44.decrypt($0, key: reverse) } == plaintext)
            } else {
                log.check("XP2 payload \(name): this module writes the same payload", sameBytes(made, vector.text("payload")))
                log.check("XP3 payload \(name): this module reads the other implementation's payload",
                          sameBytes(try? NIP44.decrypt(vector.text("payload"), key: reverse), plaintext))
            }
        }
    }

    private static func checkCrossEvents(_ log: CheckLog, _ events: [LinkJSON]) {
        for vector in events {
            let name = vector.text("name")
            let text = vector.text("event_json")
            guard let secret = try? LinkSecretKey(hex: vector.text("secret")),
                  let event = try? NostrEvent(json: text, maximumBytes: 100_000) else {
                log.check("XE1 event \(name): reads", false)
                continue
            }
            log.check("XE1 event \(name): id and signature verify here", (try? event.verify()) == secret.publicKey)
            log.check("XE2 event \(name): this module writes the same JSON text", sameBytes(event.encoded(), text))
            var replay = ReplayEntropy(vector.hexBytes("aux"))
            let made = try? NostrEvent.signed(kind: event.kind, tags: event.tags, content: event.content, createdAt: event.createdAt, secret: secret, entropy: &replay)
            log.check("XE3 event \(name): signing here gives the same id and signature", sameBytes(made?.encoded(), text) && replay.fullyConsumed)
            if name == "auth" {
                var again = ReplayEntropy(vector.hexBytes("aux"))
                let response = try? RelayAuth.response(challenge: event.tagValues("challenge").first ?? "", relayURL: event.tagValues("relay").first ?? "",
                                                       secret: secret, now: event.createdAt, entropy: &again)
                log.check("XE4 the AUTH response built here is the other implementation's, byte for byte", sameBytes(response?.encoded(), text))
                log.check("XE5 and it verifies as an AUTH response",
                          (try? RelayAuth.verify(event, challenge: "challenge-0123456789", relayURL: "wss://relay.example/", now: event.createdAt)) == secret.publicKey)
            }
            if name == "deletion" {
                var again = ReplayEntropy(vector.hexBytes("aux"))
                let request = try? Deletion.request(eventIDs: event.tagValues("e"), ofKind: 1059, secret: secret, now: event.createdAt, entropy: &again)
                log.check("XE6 the deletion request built here is the other implementation's, byte for byte", sameBytes(request?.encoded(), text))
            }
        }
    }

    private static func checkCrossWraps(_ log: CheckLog, _ wraps: [LinkJSON]) {
        for vector in wraps {
            let name = vector.text("name")
            let wrapText = vector.text("wrap_json")
            guard let author = try? LinkSecretKey(hex: vector.text("author_secret")),
                  let recipient = try? LinkSecretKey(hex: vector.text("recipient_secret")),
                  let wrap = try? NostrEvent(json: wrapText, maximumBytes: 100_000),
                  let rumor = try? NostrRumor(json: vector.text("rumor_json"), maximumBytes: 100_000) else {
                log.check("XW1 wrap \(name): reads", false)
                continue
            }
            let now = vector.number("now")
            let delivery: GiftWrap.Delivery = vector.text("delivery") == "durable" ? .durable : .ephemeral
            let opened = try? GiftWrap.unwrap(wrap, recipient: recipient, now: now) { $0 == author.publicKey }
            log.check("XW1 wrap \(name): opens here to the other implementation's rumor",
                      opened?.rumor == rumor && sameBytes(opened?.rumor.encoded(), vector.text("rumor_json")))
            log.check("XW2 wrap \(name): the seal's signer is the author", opened?.signer.hex == vector.text("seal_pubkey")
                && opened?.signer == author.publicKey)
            var replay = ReplayEntropy(vector.hexBytes("entropy"))
            let made = try? GiftWrap.wrap(rumor, author: author, recipient: recipient.publicKey, delivery: delivery, now: now, entropy: &replay)
            log.check("XW3 wrap \(name): built here from the same random bytes, it is the same wrap byte for byte",
                      sameBytes(made?.encoded(), wrapText), "sizes \(made?.encodedByteCount ?? -1) and \(wrapText.utf8.count)")
            log.check("XW4 wrap \(name): and uses exactly the recorded random bytes", replay.fullyConsumed)
            if rumor.kind == DirectMessage.chatKind {
                log.check("XW5 wrap \(name): the chat text is read", (try? DirectMessage.chatText(of: rumor, recipient: recipient.publicKey)) == rumor.content)
            } else {
                let description = try? DirectMessage.fileDescription(of: rumor, recipient: recipient.publicKey)
                let rebuilt = description.flatMap { try? DirectMessage.file($0, from: author.publicKey, to: recipient.publicKey, createdAt: rumor.createdAt) }
                log.check("XW6 wrap \(name): the file description is read and builds the same rumor", rebuilt == rumor)
            }
        }
    }

    /// Gift wraps made with fresh system randomness, for the second
    /// implementation to open (`phonelink_vectors.py live`). The keys are
    /// made for this output and used for nothing else.
    public static func liveWraps(count: Int, now: Int64) -> String {
        var entropy = SystemEntropy()
        let texts = ["hello", "line\nbreak \"quoted\" back\\slash \u{1} \u{7f} </x> perché 🐴 日本語", String(repeating: "x", count: 20_000), ""]
        var cases: [LinkJSON] = []
        for index in 0..<max(0, count) {
            let author = LinkSecretKey.generate(entropy: &entropy)
            let recipient = LinkSecretKey.generate(entropy: &entropy)
            let text = texts[index % texts.count]
            let durable = index % 3 != 2
            guard let rumor = try? DirectMessage.chat(text: text, from: author.publicKey, to: recipient.publicKey, createdAt: now),
                  let wrap = try? GiftWrap.wrap(rumor, author: author, recipient: recipient.publicKey, delivery: durable ? .durable : .ephemeral, now: now, entropy: &entropy) else { continue }
            cases.append(.object([
                .init("recipient_secret", .string(LinkHex.encode(recipient.secretBytes()))),
                .init("author_pubkey", .string(author.publicKey.hex)), .init("text", .string(text)),
                .init("kind", .integer(14)), .init("delivery", .string(durable ? "durable" : "ephemeral")),
                .init("wrap_json", .string(wrap.encoded())),
            ]))
        }
        return LinkJSON.array(cases).encoded()
    }
}
