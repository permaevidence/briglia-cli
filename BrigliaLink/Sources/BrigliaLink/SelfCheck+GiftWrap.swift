/// A gift wrap with its parts, built by the self-check so that it can also
/// build the wraps the public API refuses to make.
struct CheckParcel {
    let author = CheckKeys.secret("wrap-author")
    let recipient = CheckKeys.secret("wrap-recipient")
    let stranger = CheckKeys.secret("wrap-stranger")
    let now: Int64 = 1_794_000_000

    func rumor(_ text: String = "hello") -> NostrRumor? {
        try? DirectMessage.chat(text: text, from: author.publicKey, to: recipient.publicKey, createdAt: now)
    }

    /// Wraps arbitrary seal text for the recipient, signed by a one-time key.
    func wrap(sealText: String, kind: Int = GiftWrap.durableKind, tags: [[String]]? = nil, to target: LinkPublicKey? = nil) -> NostrEvent? {
        var entropy = SystemEntropy()
        let oneTime = LinkSecretKey.generate(entropy: &entropy)
        guard let key = try? NIP44.conversationKey(secret: oneTime, peer: target ?? recipient.publicKey),
              let content = try? NIP44.encrypt(sealText, key: key, entropy: &entropy) else { return nil }
        return try? NostrEvent.signed(kind: kind, tags: tags ?? [["p", recipient.publicKey.hex]], content: content,
                                      createdAt: now, secret: oneTime, entropy: &entropy)
    }

    /// A seal with chosen kind, tags and inner text, signed by `signer`.
    func seal(inner: String, kind: Int = GiftWrap.sealKind, tags: [[String]] = [], signer: LinkSecretKey? = nil) -> NostrEvent? {
        var entropy = SystemEntropy()
        let signer = signer ?? author
        guard let key = try? NIP44.conversationKey(secret: signer, peer: recipient.publicKey),
              let content = try? NIP44.encrypt(inner, key: key, entropy: &entropy) else { return nil }
        return try? NostrEvent.signed(kind: kind, tags: tags, content: content, createdAt: now, secret: signer, entropy: &entropy)
    }

    func unwrap(_ wrap: NostrEvent?, at time: Int64? = nil, by key: LinkSecretKey? = nil, gate: (LinkPublicKey) -> Bool = { _ in true }) throws -> GiftWrap.Unwrapped {
        guard let wrap else { throw GiftWrap.Failure.notAGiftWrap }
        return try GiftWrap.unwrap(wrap, recipient: key ?? recipient, now: time ?? now, acceptSigner: gate)
    }
}

extension BrigliaLinkSelfCheck {
    static func checkGiftWrap(_ log: CheckLog) {
        let parcel = CheckParcel()
        checkWrapShape(log, parcel)
        checkWrapTimes(log, parcel)
        checkWrapRefusals(log, parcel)
        checkSealRefusals(log, parcel)
        checkRumorRefusals(log, parcel)
    }

    private static func checkWrapShape(_ log: CheckLog, _ parcel: CheckParcel) {
        var entropy = SystemEntropy()
        guard let rumor = parcel.rumor(),
              let durable = try? GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &entropy),
              let ephemeral = try? GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .ephemeral, now: parcel.now, entropy: &entropy) else {
            log.check("GW1 a rumor is wrapped", false)
            return
        }
        let opened = try? parcel.unwrap(durable)
        log.check("GW1 a stored wrap opens to the rumor, with the author as the seal's signer",
                  opened?.rumor == rumor && opened?.signer == parcel.author.publicKey && opened?.wrapID == durable.id)
        log.check("GW2 a stored wrap is kind 1059 and expires 7 days after it was made",
                  durable.kind == 1059 && opened?.wrapKind == 1059 && opened?.expiresAt == parcel.now + 604_800)
        log.check("GW3 its tags are the recipient and the expiration, nothing else",
                  durable.tags == [["p", parcel.recipient.publicKey.hex], ["expiration", String(parcel.now + 604_800)]])
        let openedEphemeral = try? parcel.unwrap(ephemeral)
        log.check("GW4 an ephemeral wrap is kind 21059, has no expiration, and opens the same way",
                  ephemeral.kind == 21059 && ephemeral.tags == [["p", parcel.recipient.publicKey.hex]]
                      && openedEphemeral?.rumor == rumor && openedEphemeral?.expiresAt == nil && openedEphemeral?.wrapKind == 21059)
        log.check("GW5 the wrap is signed by a one-time key: neither party's, and new for every wrap",
                  durable.pubkey != parcel.author.publicKey.hex && durable.pubkey != parcel.recipient.publicKey.hex
                      && durable.pubkey != ephemeral.pubkey && (try? durable.verify()) != nil)
        log.check("GW6 nothing of the rumor or the author is visible in the wrap",
                  !durable.encoded().contains("hello") && !durable.encoded().contains(parcel.author.publicKey.hex)
                      && !durable.encoded().contains(rumor.id))
        // Open the outer layer by hand to look at the seal.
        let sealText = (try? LinkPublicKey(hex: durable.pubkey)).flatMap { oneTime in
            try? NIP44.decrypt(durable.content, key: NIP44.conversationKey(secret: parcel.recipient, peer: oneTime))
        }
        let seal = sealText.flatMap { try? NostrEvent.verified(json: $0, maximumBytes: 65_535) }
        log.check("GW7 the seal is kind 13, signed by the author, with no tags",
                  seal?.kind == 13 && seal?.pubkey == parcel.author.publicKey.hex && seal?.tags.isEmpty == true)
        log.check("GW8 the seal does not show the rumor either", seal.map { !$0.encoded().contains("hello") } == true)
        let rumorText = seal.flatMap { try? NIP44.decrypt($0.content, key: NIP44.conversationKey(secret: parcel.recipient, peer: parcel.author.publicKey)) }
        log.check("GW9 the seal's content is the rumor's JSON, encrypted author to recipient", sameBytes(rumorText, rumor.encoded()))
        log.check("GW10 the author can open its own seal too (the conversation key is shared)",
                  seal.flatMap { try? NIP44.decrypt($0.content, key: NIP44.conversationKey(secret: parcel.author, peer: parcel.recipient.publicKey)) } == rumor.encoded())
        log.refused("GW11 a rumor by someone else cannot be sealed as the author", GiftWrap.Failure.rumorAuthorMismatch) {
            let foreign = try NostrRumor(kind: 14, tags: [], content: "x", createdAt: 1, author: parcel.stranger.publicKey)
            _ = try GiftWrap.wrap(foreign, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &entropy)
        }
    }

    private static func word(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8(value >> (56 - 8 * UInt64($0)) & 0xff) } }

    private static func checkWrapTimes(_ log: CheckLog, _ parcel: CheckParcel) {
        guard let rumor = parcel.rumor() else { return }
        var entropy = SystemEntropy()
        var inWindow = true
        var distinct = Set<Int64>()
        for _ in 0..<40 {
            guard let wrap = try? GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &entropy) else {
                inWindow = false
                break
            }
            inWindow = inWindow && wrap.createdAt <= parcel.now && wrap.createdAt >= parcel.now - 600
            distinct.insert(wrap.createdAt)
        }
        log.check("GT1 a wrap is dated 0 to 600 seconds in the past, never in the future", inWindow)
        log.check("GT2 the date is randomized", distinct.count > 5, "\(distinct.count) distinct values in 40 wraps")
        // Exact values with scripted entropy, in the order it is consumed:
        // nonce, jitter, signature bytes (seal); key, nonce, jitter, signature bytes (wrap).
        func scripted(_ sealJitter: UInt64, _ wrapJitter: UInt64) -> [UInt8] {
            let filler = [UInt8](repeating: 0x21, count: 32)
            return filler + word(sealJitter) + filler + filler + filler + word(wrapJitter) + filler
        }
        var replay = ReplayEntropy(scripted(600, 0))
        let wrap = try? GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &replay)
        let seal = wrap.flatMap { wrap in
            (try? LinkPublicKey(hex: wrap.pubkey)).flatMap { try? NIP44.decrypt(wrap.content, key: NIP44.conversationKey(secret: parcel.recipient, peer: $0)) }
        }.flatMap { try? NostrEvent(json: $0, maximumBytes: 65_535) }
        log.check("GT3 seal and wrap take their own, independent offsets (600 and 0 here)",
                  seal?.createdAt == parcel.now - 600 && wrap?.createdAt == parcel.now && replay.fullyConsumed)
        var early = ReplayEntropy(scripted(600, 600))
        let nearZero = try? GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .ephemeral, now: 100, entropy: &early)
        log.check("GT4 the date never goes below zero", nearZero?.createdAt == 0)
        log.check("GT5 the rumor keeps the real time", (try? parcel.unwrap(wrap))?.rumor.createdAt == parcel.now)
        var entropyAgain = SystemEntropy()
        for (index, clock) in [Int64(-1), Int64.max, Int64.min, EventBody.maximumTimestamp].enumerated() {
            log.refused("GT6 a clock value no event can carry is refused, not computed with (case \(index + 1))", GiftWrap.Failure.clock) {
                _ = try GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: clock, entropy: &entropyAgain)
            }
        }
    }

    private static func checkWrapRefusals(_ log: CheckLog, _ parcel: CheckParcel) {
        var entropy = SystemEntropy()
        guard let rumor = parcel.rumor(),
              let wrap = try? GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &entropy) else { return }
        let expiry = parcel.now + 604_800
        log.accepted("GR1 one second before its expiration a wrap still opens") { try parcel.unwrap(wrap, at: expiry - 1).rumor == rumor }
        log.refused("GR2 at its expiration a wrap is refused", GiftWrap.Failure.expired) { _ = try parcel.unwrap(wrap, at: expiry) }
        log.refused("GR3 after its expiration a wrap is refused", GiftWrap.Failure.expired) { _ = try parcel.unwrap(wrap, at: expiry + 86_400) }
        log.refused("GR4 a wrap for another key is refused", GiftWrap.Failure.notAddressedToRecipient) { _ = try parcel.unwrap(wrap, by: parcel.stranger) }
        if let note = try? NostrEvent.signed(kind: 1, tags: wrap.tags, content: wrap.content, createdAt: parcel.now, secret: parcel.author, entropy: &entropy) {
            log.refused("GR5 an event of another kind is not a gift wrap", GiftWrap.Failure.notAGiftWrap) { _ = try parcel.unwrap(note) }
        }
        let sealText = parcel.rumor().flatMap { try? GiftWrap.makeSeal($0, author: parcel.author, recipient: parcel.recipient.publicKey, now: parcel.now, entropy: &entropy) }?.encoded() ?? ""
        let me = parcel.recipient.publicKey.hex
        log.refused("GR6 a wrap without a p tag is refused", GiftWrap.Failure.notAddressedToRecipient) {
            _ = try parcel.unwrap(parcel.wrap(sealText: sealText, tags: []))
        }
        log.refused("GR7 a wrap with two p tags is refused", GiftWrap.Failure.notAddressedToRecipient) {
            _ = try parcel.unwrap(parcel.wrap(sealText: sealText, tags: [["p", me], ["p", parcel.stranger.publicKey.hex]]))
        }
        log.accepted("GR8 a p tag with a relay hint is still the recipient's") {
            try parcel.unwrap(parcel.wrap(sealText: sealText, tags: [["p", me, "wss://relay.example/"]])).rumor == rumor
        }
        log.refused("GR9 a malformed expiration is refused", GiftWrap.Failure.malformedExpiration) {
            _ = try parcel.unwrap(parcel.wrap(sealText: sealText, tags: [["p", me], ["expiration", "never"]]))
        }
        let changedContent = NostrEvent(id: wrap.id, body: EventBody(pubkey: wrap.pubkey, createdAt: wrap.createdAt, kind: wrap.kind, tags: wrap.tags, content: wrap.content + "A"), sig: wrap.sig)
        log.refused("GR10 a wrap whose content was changed is refused before decryption", GiftWrap.Failure.wrapInvalid(.idMismatch)) { _ = try parcel.unwrap(changedContent) }
        // Strip the expiration and recompute the id: only the signature can tell.
        let stripped = EventBody(pubkey: wrap.pubkey, createdAt: wrap.createdAt, kind: wrap.kind, tags: [["p", me]], content: wrap.content)
        log.refused("GR11 a wrap whose expiration was removed (id recomputed) fails its signature", GiftWrap.Failure.wrapInvalid(.invalidSignature)) {
            _ = try parcel.unwrap(NostrEvent(id: stripped.computedID(), body: stripped, sig: wrap.sig))
        }
        log.refused("GR12 a wrap encrypted to another key but addressed to the recipient does not decrypt", GiftWrap.Failure.wrapUndecryptable(.invalidMAC)) {
            _ = try parcel.unwrap(parcel.wrap(sealText: sealText, to: parcel.stranger.publicKey))
        }
        log.refused("GR13 a wrap whose content is not a seal is refused", GiftWrap.Failure.sealMalformed(.json(.unexpectedCharacter))) {
            _ = try parcel.unwrap(parcel.wrap(sealText: "hello"))
        }
        if let plainPayload = try? NostrEvent.signed(kind: 1059, tags: [["p", me]], content: "not base64 at all", createdAt: parcel.now, secret: parcel.stranger, entropy: &entropy) {
            log.refused("GR14 a wrap whose content is not a NIP-44 payload is refused", GiftWrap.Failure.wrapUndecryptable(.payloadLength)) { _ = try parcel.unwrap(plainPayload) }
        }
    }

    private static func checkSealRefusals(_ log: CheckLog, _ parcel: CheckParcel) {
        guard let rumor = parcel.rumor() else { return }
        let inner = rumor.encoded()
        log.accepted("GS1 a hand-built seal and wrap open (the control for the cases below)") {
            try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: inner)?.encoded() ?? "")).rumor == rumor
        }
        log.refused("GS2 a seal of another kind is refused", GiftWrap.Failure.sealKind) {
            _ = try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: inner, kind: 14)?.encoded() ?? ""))
        }
        log.refused("GS3 a seal with tags is refused", GiftWrap.Failure.sealHasTags) {
            _ = try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: inner, tags: [["p", parcel.recipient.publicKey.hex]])?.encoded() ?? ""))
        }
        if let seal = parcel.seal(inner: inner) {
            let forged = NostrEvent(id: seal.id, body: seal.body, sig: String(repeating: "0", count: 128))
            log.refused("GS4 a seal with a wrong signature is refused", GiftWrap.Failure.sealInvalid(.invalidSignature)) {
                _ = try parcel.unwrap(parcel.wrap(sealText: forged.encoded()))
            }
            let renamed = EventBody(pubkey: parcel.stranger.publicKey.hex, createdAt: seal.createdAt, kind: 13, tags: [], content: seal.content)
            log.refused("GS5 a seal put under another key's name fails that key's signature check", GiftWrap.Failure.sealInvalid(.invalidSignature)) {
                _ = try parcel.unwrap(parcel.wrap(sealText: NostrEvent(id: renamed.computedID(), body: renamed, sig: seal.sig).encoded()))
            }
        }
        var asked: [LinkPublicKey] = []
        log.refused("GS6 a seal by a key the caller does not accept is dropped", GiftWrap.Failure.signerNotAccepted) {
            _ = try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: inner)?.encoded() ?? "")) { signer in
                asked.append(signer)
                return false
            }
        }
        log.check("GS7 the caller is asked once, about the seal's signer", asked == [parcel.author.publicKey])
        // A seal by the stranger whose content cannot be decrypted at all:
        // refusing the signer must come first.
        var entropy = SystemEntropy()
        if let garbage = try? NostrEvent.signed(kind: 13, tags: [], content: "garbage", createdAt: parcel.now, secret: parcel.stranger, entropy: &entropy) {
            log.refused("GS8 the signer is refused before the seal's content is touched", GiftWrap.Failure.signerNotAccepted) {
                _ = try parcel.unwrap(parcel.wrap(sealText: garbage.encoded())) { $0 == parcel.author.publicKey }
            }
            log.refused("GS9 (control) the same seal from an accepted signer fails at its content", GiftWrap.Failure.sealUndecryptable(.payloadLength)) {
                _ = try parcel.unwrap(parcel.wrap(sealText: garbage.encoded()))
            }
        }
        log.refused("GS10 a signed seal by a stranger is not accepted by a paired-key gate", GiftWrap.Failure.signerNotAccepted) {
            let strangerRumor = try NostrRumor(kind: 14, tags: [["p", parcel.recipient.publicKey.hex]], content: "let me in", createdAt: parcel.now, author: parcel.stranger.publicKey)
            let wrap = try GiftWrap.wrap(strangerRumor, author: parcel.stranger, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &entropy)
            _ = try parcel.unwrap(wrap) { $0 == parcel.author.publicKey }
        }
    }

    private static func checkRumorRefusals(_ log: CheckLog, _ parcel: CheckParcel) {
        guard let rumor = parcel.rumor() else { return }
        // The stranger seals a rumor that names the author.
        log.refused("GU1 a rumor that names another author than the seal's signer is refused (impersonation)", GiftWrap.Failure.rumorNotBySealSigner) {
            _ = try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: rumor.encoded(), signer: parcel.stranger)?.encoded() ?? ""))
        }
        let signedLook = String(rumor.encoded().dropLast()) + ",\"sig\":\"" + String(repeating: "0", count: 128) + "\"}"
        log.refused("GU2 a signed inner event is refused", GiftWrap.Failure.rumorMalformed(.unexpected("sig"))) {
            _ = try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: signedLook)?.encoded() ?? ""))
        }
        let wrongID = rumor.encoded().replacingOccurrences(of: rumor.id, with: String(repeating: "1", count: 64))
        log.refused("GU3 a rumor with a wrong id is refused", GiftWrap.Failure.rumorMalformed(.idMismatch)) {
            _ = try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: wrongID)?.encoded() ?? ""))
        }
        log.refused("GU4 a seal whose content is not a rumor is refused", GiftWrap.Failure.rumorMalformed(.notAnObject)) {
            _ = try parcel.unwrap(parcel.wrap(sealText: parcel.seal(inner: "[1,2,3]")?.encoded() ?? ""))
        }
        // The seal encrypted for someone else, wrapped for the recipient.
        var entropy = SystemEntropy()
        log.refused("GU5 a seal made for another recipient does not open here", GiftWrap.Failure.sealUndecryptable(.invalidMAC)) {
            let seal = try GiftWrap.makeSeal(rumor, author: parcel.author, recipient: parcel.stranger.publicKey, now: parcel.now, entropy: &entropy)
            _ = try parcel.unwrap(parcel.wrap(sealText: seal.encoded()))
        }
    }
}
