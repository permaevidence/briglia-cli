extension BrigliaLinkSelfCheck {
    static func checkEvents(_ log: CheckLog) {
        checkEventIdentity(log)
        checkEventParsing(log)
        checkRumorParsing(log)
        checkRelayAuth(log)
        checkDeletion(log)
        checkExpiration(log)
    }

    private static func checkEventIdentity(_ log: CheckLog) {
        let secret = CheckKeys.secret("event")
        let pub = secret.publicKey.hex
        let body = EventBody(pubkey: pub, createdAt: 1_700_000_000, kind: 1,
                             tags: [["t", "a\"b"], ["e", "x", ""]], content: "line\nbreak \\ \u{1} é 🐴 </x>")
        let expected = "[0,\"" + pub + "\",1700000000,1,[[\"t\",\"a\\\"b\"],[\"e\",\"x\",\"\"]],\"line\\nbreak \\\\ \\u0001 é 🐴 </x>\"]"
        log.check("EV1 the id preimage is NIP-01's serialization, byte for byte",
                  body.idPreimage() == Array(expected.utf8))
        log.check("EV2 the id is the SHA-256 of the preimage",
                  body.computedID() == LinkHex.encode(LinkDigest.sha256(Array(expected.utf8))))
        var entropy = ReplayEntropy([UInt8](repeating: 4, count: 32))
        guard let event = try? NostrEvent.signed(kind: 1, tags: body.tags, content: body.content, createdAt: body.createdAt,
                                                 secret: secret, entropy: &entropy) else {
            log.check("EV3 an event is signed", false)
            return
        }
        log.check("EV3 a signed event carries the id, the signer and verifies",
                  event.id == body.computedID() && event.pubkey == pub && (try? event.verify()) == secret.publicKey
                      && entropy.fullyConsumed)
        let expectedSignature = try? secret.signature(over: LinkHex.decode(event.id) ?? [], auxiliary: [UInt8](repeating: 4, count: 32))
        log.check("EV4 the signature is BIP-340 over the id with the given auxiliary bytes",
                  expectedSignature.map { LinkHex.encode($0) } == event.sig)
        let text = event.encoded()
        log.check("EV5 the wire text has the seven members in order and no whitespace",
                  text.hasPrefix("{\"id\":\"" + event.id + "\",\"pubkey\":\"" + pub + "\",\"created_at\":1700000000,\"kind\":1,\"tags\":[[")
                      && text.hasSuffix(",\"sig\":\"" + event.sig + "\"}") && event.encodedByteCount == text.utf8.count)
        log.check("EV6 the wire text reads back as the same event",
                  (try? NostrEvent.verified(json: text, maximumBytes: 10_000)) == event)

        func changed(_ id: String? = nil, pubkey: String? = nil, createdAt: Int64? = nil, kind: Int? = nil,
                     tags: [[String]]? = nil, content: String? = nil, sig: String? = nil) -> NostrEvent {
            NostrEvent(id: id ?? event.id,
                       body: EventBody(pubkey: pubkey ?? event.pubkey, createdAt: createdAt ?? event.createdAt,
                                       kind: kind ?? event.kind, tags: tags ?? event.tags, content: content ?? event.content),
                       sig: sig ?? event.sig)
        }
        log.refused("EV7 changed content: the id no longer matches", NostrFailure.idMismatch) { try changed(content: "x").verify() }
        log.refused("EV8 changed created_at: the id no longer matches", NostrFailure.idMismatch) { try changed(createdAt: 5).verify() }
        log.refused("EV9 changed kind: the id no longer matches", NostrFailure.idMismatch) { try changed(kind: 2).verify() }
        log.refused("EV10 changed tags: the id no longer matches", NostrFailure.idMismatch) { try changed(tags: []).verify() }
        let otherKey = CheckKeys.secret("event-other").publicKey.hex
        log.refused("EV11 changed pubkey: the id no longer matches", NostrFailure.idMismatch) { try changed(pubkey: otherKey).verify() }
        // A consistent id under another key: only the signature can refuse it.
        let forgedBody = EventBody(pubkey: otherKey, createdAt: event.createdAt, kind: event.kind, tags: event.tags, content: event.content)
        log.refused("EV12 someone else's signature under a recomputed id is refused", NostrFailure.invalidSignature) {
            try NostrEvent(id: forgedBody.computedID(), body: forgedBody, sig: event.sig).verify()
        }
        var signatureBytes = LinkHex.decode(event.sig) ?? []
        signatureBytes[63] ^= 1
        log.refused("EV13 one changed signature bit is refused", NostrFailure.invalidSignature) {
            try changed(sig: LinkHex.encode(signatureBytes)).verify()
        }
        log.refused("EV14 an upper-case id is refused", NostrFailure.shape("id or sig")) { try changed(event.id.uppercased()).verify() }
        log.refused("EV15 a kind above 65,535 cannot be signed", NostrFailure.shape("kind")) {
            var entropy = SystemEntropy()
            _ = try NostrEvent.signed(kind: 65_536, tags: [], content: "", createdAt: 1, secret: secret, entropy: &entropy)
        }
        log.refused("EV16 a negative created_at cannot be signed", NostrFailure.shape("created_at")) {
            var entropy = SystemEntropy()
            _ = try NostrEvent.signed(kind: 1, tags: [], content: "", createdAt: -1, secret: secret, entropy: &entropy)
        }
        log.refused("EV17 an empty tag cannot be signed", NostrFailure.shape("tags")) {
            var entropy = SystemEntropy()
            _ = try NostrEvent.signed(kind: 1, tags: [[]], content: "", createdAt: 1, secret: secret, entropy: &entropy)
        }
    }

    private static func eventText(_ members: [(String, String)]) -> String {
        "{" + members.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
    }

    private static func checkEventParsing(_ log: CheckLog) {
        let secret = CheckKeys.secret("parse")
        var entropy = SystemEntropy()
        guard let event = try? NostrEvent.signed(kind: 7, tags: [["p", "x"]], content: "c", createdAt: 9, secret: secret, entropy: &entropy) else { return }
        let good: [(String, String)] = [
            ("id", "\"\(event.id)\""), ("pubkey", "\"\(event.pubkey)\""), ("created_at", "9"), ("kind", "7"),
            ("tags", "[[\"p\",\"x\"]]"), ("content", "\"c\""), ("sig", "\"\(event.sig)\""),
        ]
        log.check("EP1 the members may come in any order", (try? NostrEvent.verified(json: eventText(good.reversed()), maximumBytes: 5_000)) == event)
        func with(_ name: String, _ value: String?) -> String {
            eventText(good.compactMap { member in member.0 == name ? value.map { (name, $0) } : member })
        }
        for name in ["id", "pubkey", "created_at", "kind", "tags", "content", "sig"] {
            log.refused("EP2 an event without \(name) is refused", NostrFailure.missing(name)) {
                _ = try NostrEvent(json: with(name, nil), maximumBytes: 5_000)
            }
        }
        log.refused("EP3 an extra member is refused", NostrFailure.unexpected("relay")) {
            _ = try NostrEvent(json: eventText(good + [("relay", "\"x\"")]), maximumBytes: 5_000)
        }
        log.refused("EP4 a repeated member is refused", NostrFailure.json(.duplicateName)) {
            _ = try NostrEvent(json: eventText(good + [("content", "\"d\"")]), maximumBytes: 5_000)
        }
        log.refused("EP5 created_at as a string is refused", NostrFailure.shape("created_at")) {
            _ = try NostrEvent(json: with("created_at", "\"9\""), maximumBytes: 5_000)
        }
        log.refused("EP6 created_at with a fraction is refused", NostrFailure.json(.invalidNumber)) {
            _ = try NostrEvent(json: with("created_at", "9.0"), maximumBytes: 5_000)
        }
        log.refused("EP7 a kind above 65,535 is refused", NostrFailure.shape("kind")) {
            _ = try NostrEvent(json: with("kind", "65536"), maximumBytes: 5_000)
        }
        log.refused("EP8 a negative kind is refused", NostrFailure.shape("kind")) {
            _ = try NostrEvent(json: with("kind", "-1"), maximumBytes: 5_000)
        }
        log.refused("EP9 a tag that is not a list of strings is refused", NostrFailure.shape("tags")) {
            _ = try NostrEvent(json: with("tags", "[[\"p\",1]]"), maximumBytes: 5_000)
        }
        log.refused("EP10 an empty tag is refused", NostrFailure.shape("tags")) {
            _ = try NostrEvent(json: with("tags", "[[]]"), maximumBytes: 5_000)
        }
        log.refused("EP11 an id that is not 64 lower-case hex characters is refused", NostrFailure.shape("id")) {
            _ = try NostrEvent(json: with("id", "\"\(event.id.dropLast())\""), maximumBytes: 5_000)
        }
        log.refused("EP12 a signature that is not 128 lower-case hex characters is refused", NostrFailure.shape("sig")) {
            _ = try NostrEvent(json: with("sig", "\"\(event.sig.uppercased())\""), maximumBytes: 5_000)
        }
        log.refused("EP13 a pubkey that is not 64 lower-case hex characters is refused", NostrFailure.shape("pubkey")) {
            _ = try NostrEvent(json: with("pubkey", "\"abc\""), maximumBytes: 5_000)
        }
        log.refused("EP14 a list where an object belongs is refused", NostrFailure.notAnObject) {
            _ = try NostrEvent(json: "[]", maximumBytes: 5_000)
        }
        log.refused("EP15 an event larger than the caller's limit is refused", NostrFailure.json(.tooLarge)) {
            _ = try NostrEvent(json: eventText(good), maximumBytes: 100)
        }
        log.refused("EP16 a pubkey that is no curve point fails verification", NostrFailure.invalidPublicKey) {
            let body = EventBody(pubkey: "eefdea4cdb677750a420fee807eacf21eb9898ae79b9768766e4faa04a2d4a34", createdAt: 9, kind: 7, tags: [], content: "c")
            try NostrEvent(id: body.computedID(), body: body, sig: event.sig).verify()
        }
    }

    private static func checkRumorParsing(_ log: CheckLog) {
        let author = CheckKeys.secret("rumor").publicKey
        guard let rumor = try? NostrRumor(kind: 14, tags: [["p", "x"]], content: "hello", createdAt: 77, author: author) else {
            log.check("ER1 a rumor is built", false)
            return
        }
        log.check("ER1 a rumor has the id of its content and no signature",
                  rumor.id == rumor.body.computedID() && !rumor.encoded().contains("\"sig\""))
        log.check("ER2 a rumor reads back", (try? NostrRumor(json: rumor.encoded(), maximumBytes: 5_000)) == rumor)
        let signedLook = String(rumor.encoded().dropLast()) + ",\"sig\":\"" + String(repeating: "0", count: 128) + "\"}"
        log.refused("ER3 a rumor that carries a signature is refused", NostrFailure.unexpected("sig")) {
            _ = try NostrRumor(json: signedLook, maximumBytes: 5_000)
        }
        let wrongID = rumor.encoded().replacingOccurrences(of: rumor.id, with: String(repeating: "0", count: 64))
        log.refused("ER4 a rumor whose id is not the hash of its content is refused", NostrFailure.idMismatch) {
            _ = try NostrRumor(json: wrongID, maximumBytes: 5_000)
        }
        let noID = "{\"pubkey\":\"\(rumor.pubkey)\",\"created_at\":77,\"kind\":14,\"tags\":[[\"p\",\"x\"]],\"content\":\"hello\"}"
        log.refused("ER5 a rumor without an id is refused", NostrFailure.missing("id")) {
            _ = try NostrRumor(json: noID, maximumBytes: 5_000)
        }
    }

    private static func checkRelayAuth(_ log: CheckLog) {
        let secret = CheckKeys.secret("auth")
        let relay = "wss://relay.example/"
        let now: Int64 = 1_794_000_000
        var entropy = SystemEntropy()
        guard let response = try? RelayAuth.response(challenge: "c-123", relayURL: relay, secret: secret, now: now, entropy: &entropy) else {
            log.check("AU1 an AUTH response is built", false)
            return
        }
        log.check("AU1 the AUTH response is kind 22242 with the relay and challenge tags, dated now, empty",
                  response.kind == 22242 && response.tags == [["relay", relay], ["challenge", "c-123"]]
                      && response.createdAt == now && response.content.isEmpty)
        log.check("AU2 it verifies and names the key", (try? RelayAuth.verify(response, challenge: "c-123", relayURL: relay, now: now)) == secret.publicKey)
        log.check("AU3 the relay address is compared in canonical form",
                  (try? RelayAuth.verify(response, challenge: "c-123", relayURL: "WSS://Relay.Example:443", now: now)) == secret.publicKey)
        log.refused("AU4 another challenge is refused", RelayAuth.Failure.challengeMismatch) {
            _ = try RelayAuth.verify(response, challenge: "c-124", relayURL: relay, now: now)
        }
        log.refused("AU5 another relay is refused", RelayAuth.Failure.relayMismatch) {
            _ = try RelayAuth.verify(response, challenge: "c-123", relayURL: "wss://other.example/", now: now)
        }
        log.refused("AU6 the same host on another port is another relay", RelayAuth.Failure.relayMismatch) {
            _ = try RelayAuth.verify(response, challenge: "c-123", relayURL: "wss://relay.example:444/", now: now)
        }
        log.refused("AU7 a response older than ten minutes is refused", RelayAuth.Failure.stale) {
            _ = try RelayAuth.verify(response, challenge: "c-123", relayURL: relay, now: now + 601)
        }
        log.refused("AU8 a response from more than ten minutes ahead is refused", RelayAuth.Failure.stale) {
            _ = try RelayAuth.verify(response, challenge: "c-123", relayURL: relay, now: now - 601)
        }
        for (index, clock) in [Int64.min, Int64.max].enumerated() {
            log.refused("AU8 an absurd clock value is refused without overflow (case \(index + 1))", RelayAuth.Failure.stale) {
                _ = try RelayAuth.verify(response, challenge: "c-123", relayURL: relay, now: clock)
            }
        }
        log.accepted("AU9 exactly ten minutes is still accepted") {
            try RelayAuth.verify(response, challenge: "c-123", relayURL: relay, now: now + 600) == secret.publicKey
        }
        if let note = try? NostrEvent.signed(kind: 1, tags: response.tags, content: "", createdAt: now, secret: secret, entropy: &entropy) {
            log.refused("AU10 an event of another kind is not an AUTH response", RelayAuth.Failure.wrongKind) {
                _ = try RelayAuth.verify(note, challenge: "c-123", relayURL: relay, now: now)
            }
        }
        if let bare = try? NostrEvent.signed(kind: 22242, tags: [["relay", relay]], content: "", createdAt: now, secret: secret, entropy: &entropy) {
            log.refused("AU11 a response without the challenge tag is refused", RelayAuth.Failure.missingTag("challenge")) {
                _ = try RelayAuth.verify(bare, challenge: "c-123", relayURL: relay, now: now)
            }
        }
        let tampered = NostrEvent(id: response.id, body: EventBody(pubkey: response.pubkey, createdAt: response.createdAt, kind: response.kind,
                                                                  tags: [["relay", relay], ["challenge", "c-124"]], content: ""), sig: response.sig)
        log.refused("AU12 a response whose tags were changed after signing is refused", RelayAuth.Failure.invalid(.idMismatch)) {
            _ = try RelayAuth.verify(tampered, challenge: "c-124", relayURL: relay, now: now)
        }
        log.refused("AU13 an empty challenge is not signed", RelayAuth.Failure.challenge) {
            _ = try RelayAuth.response(challenge: "", relayURL: relay, secret: secret, now: now, entropy: &entropy)
        }
        log.refused("AU14 an address that is not ws or wss is not signed", RelayAuth.Failure.relayURL) {
            _ = try RelayAuth.response(challenge: "c", relayURL: "https://relay.example/", secret: secret, now: now, entropy: &entropy)
        }
        let refusedAddresses = [
            "wss://relay.example:65536", "wss://relay.example:0", "wss://relay.example:99999999999999999999999999",
            "wss://relay.example:", "wss://relay.example:44a", "wss://relay.example:-1", "wss://relay.example:+443",
            "wss://relay.example:443:443", "wss://relay.example/#x", "wss://relay.example/a b", "wss://rel\u{e9}.example/",
            "wss:///path", "wss://[::1", "wss://[::1]x", "wss://[zz]/", "http://relay.example/", "wss:relay.example",
            // no bracketed literal at all (the profile has no IPv6), and the review's cases
            "wss://[::1]:7777/", "ws://[2001:db8::1]", "wss://[abc]", "wss://[:::]", "wss://[1:2:3]",
            // path and query must be RFC 3986 syntax
            "wss://relay.example/%GG", "wss://relay.example/%2", "wss://relay.example/a%", "wss://relay.example/a\\b",
            "wss://relay.example/a|b", "wss://relay.example/?q=\"x\"", "wss://relay.example/<x>", "wss://relay.example/[x]",
            // host labels
            "wss://-relay.example/", "wss://relay-.example/", "wss://relay..example/", "wss://relay.example./", "wss://.relay.example/",
            "wss://" + String(repeating: "a", count: 64) + ".example/",
        ]
        for (index, address) in refusedAddresses.enumerated() {
            log.check("AU16 not a relay address, case \(index + 1): \(address.prefix(40))", RelayAuth.canonicalRelay(address) == nil)
        }
        log.check("AU16 accepted relay addresses and their canonical form",
                  RelayAuth.canonicalRelay("wss://relay.example:65535") == "wss://relay.example:65535/"
                      && RelayAuth.canonicalRelay("wss://relay.example:0443/") == "wss://relay.example:443/"
                      && RelayAuth.canonicalRelay("ws://127.0.0.1:7777") == "ws://127.0.0.1:7777/"
                      && RelayAuth.canonicalRelay("WS://Relay-1.Example") == "ws://relay-1.example:80/"
                      && RelayAuth.canonicalRelay("wss://relay.example/a%2Fb/~c_d.e?x=%20&y=(1)!") == "wss://relay.example:443/a%2Fb/~c_d.e?x=%20&y=(1)!"
                      && RelayAuth.canonicalRelay("wss://" + String(repeating: "a", count: 63) + ".example/") != nil
                      && RelayAuth.canonicalRelay("wss://relay.example?x=1") == "wss://relay.example:443/?x=1"
                      && RelayAuth.canonicalRelay("wss://relay.example/Path/X") == "wss://relay.example:443/Path/X")
        // The review's reproduction: a port that cannot be read must not
        // become the default port.
        if let odd = try? NostrEvent.signed(kind: 22242, tags: [["relay", "wss://relay.example:99999999999999999999999999"], ["challenge", "c-123"]],
                                             content: "", createdAt: now, secret: secret, entropy: &entropy) {
            log.refused("AU16 a response naming an unreadable port does not verify for the default port", RelayAuth.Failure.relayMismatch) {
                _ = try RelayAuth.verify(odd, challenge: "c-123", relayURL: "wss://relay.example", now: now)
            }
        }
        let repeated: [(String, [[String]], RelayAuth.Failure)] = [
            ("two challenge tags", [["relay", relay], ["challenge", "c-123"], ["challenge", "c-124"]], .malformedTag("challenge")),
            ("a valueless challenge tag before the real one", [["relay", relay], ["challenge"], ["challenge", "c-123"]], .malformedTag("challenge")),
            ("two relay tags", [["relay", relay], ["relay", "wss://other.example/"], ["challenge", "c-123"]], .malformedTag("relay")),
            ("no relay tag", [["challenge", "c-123"]], .missingTag("relay")),
        ]
        for (index, (what, tags, expected)) in repeated.enumerated() {
            guard let event = try? NostrEvent.signed(kind: 22242, tags: tags, content: "", createdAt: now, secret: secret, entropy: &entropy) else { continue }
            log.refused("AU17 a response with \(what) is refused (case \(index + 1))", expected) {
                _ = try RelayAuth.verify(event, challenge: "c-123", relayURL: relay, now: now)
            }
        }
        log.check("AU15 canonical relay addresses",
                  RelayAuth.canonicalRelay("wss://Relay.Example") == "wss://relay.example:443/"
                      && RelayAuth.canonicalRelay("ws://127.0.0.1:7777/x?y=1") == "ws://127.0.0.1:7777/x?y=1"
                      && RelayAuth.canonicalRelay("wss://user@relay.example/") == nil
                      && RelayAuth.canonicalRelay("relay.example") == nil && RelayAuth.canonicalRelay("") == nil)
    }

    private static func checkDeletion(_ log: CheckLog) {
        let secret = CheckKeys.secret("deletion")
        var entropy = SystemEntropy()
        let ids = [String(repeating: "ab", count: 32), String(repeating: "cd", count: 32)]
        let request = try? Deletion.request(eventIDs: ids, ofKind: GiftWrap.durableKind, secret: secret, now: 50, entropy: &entropy)
        log.check("DL1 a deletion request is kind 5 with one e tag per event and the k tag, and verifies",
                  request?.kind == 5 && request?.tags == [["e", ids[0]], ["e", ids[1]], ["k", "1059"]]
                      && request?.content == "" && request?.createdAt == 50 && (try? request?.verify()) == secret.publicKey)
        log.refused("DL2 a deletion of nothing is refused", Deletion.Failure.noEvents) {
            _ = try Deletion.request(eventIDs: [], ofKind: 1059, secret: secret, now: 50, entropy: &entropy)
        }
        log.refused("DL3 an id that is not an event id is refused", Deletion.Failure.eventID) {
            _ = try Deletion.request(eventIDs: ["abc"], ofKind: 1059, secret: secret, now: 50, entropy: &entropy)
        }
        log.refused("DL4 more than 100 events in one request are refused", Deletion.Failure.tooManyEvents) {
            _ = try Deletion.request(eventIDs: [String](repeating: ids[0], count: 101), ofKind: 1059, secret: secret, now: 50, entropy: &entropy)
        }
    }

    private static func checkExpiration(_ log: CheckLog) {
        log.check("XR1 the expiration tag", Expiration.tag(at: 1_794_604_800) == ["expiration", "1794604800"])
        log.check("XR2 it reads back", (try? Expiration.value(in: [["p", "x"], ["expiration", "1794604800"]])) == 1_794_604_800)
        log.check("XR3 no expiration tag, no expiration", (try? Expiration.value(in: [["p", "x"]])) == .some(nil))
        for (index, tags) in [[["expiration"]], [["expiration", ""]], [["expiration", "soon"]], [["expiration", "-5"]],
                              [["expiration", "1.5"]], [["expiration", " 5"]], [["expiration", "12345678901234567"]],
                              [["expiration", "5"], ["expiration", "6"]]].enumerated() {
            log.refused("XR4 malformed expiration case \(index + 1) is refused", GiftWrap.Failure.malformedExpiration) {
                _ = try Expiration.value(in: tags)
            }
        }
    }
}
