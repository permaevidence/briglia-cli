extension BrigliaLinkSelfCheck {
    /// Size limits, layer by layer (plan §4.6).
    static func checkLimits(_ log: CheckLog) {
        let parcel = CheckParcel()
        var entropy = SystemEntropy()
        func wrapped(_ text: String) throws -> NostrEvent {
            let rumor = try DirectMessage.chat(text: text, from: parcel.author.publicKey, to: parcel.recipient.publicKey, createdAt: parcel.now)
            return try GiftWrap.wrap(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &entropy)
        }
        let plain = String(repeating: "a", count: 24_000)
        let fits = try? wrapped(plain)
        log.check("LM1 24,000 bytes of plain text fit in one wrap of at most 60,000 bytes",
                  fits.map { $0.encodedByteCount <= LinkLimits.wrapBytes && $0.encodedByteCount > 50_000 } == true,
                  "\(fits?.encodedByteCount ?? -1) bytes")
        log.check("LM2 and that wrap opens", (try? parcel.unwrap(fits))?.rumor.content == plain)
        log.refused("LM3 30,000 bytes of text make a wrap over 60,000 bytes: refused", GiftWrap.Failure.wrapTooLarge) {
            _ = try wrapped(String(repeating: "a", count: 30_000))
        }
        log.refused("LM4 60,000 bytes of text make a seal over NIP-44's limit: refused", GiftWrap.Failure.sealTooLarge) {
            _ = try wrapped(String(repeating: "a", count: 60_000))
        }
        log.refused("LM5 70,000 bytes of text make a rumor over NIP-44's limit: refused", GiftWrap.Failure.rumorTooLarge) {
            _ = try wrapped(String(repeating: "a", count: 70_000))
        }
        // The length of the text proves nothing: 15,000 quotation marks are
        // 30,000 bytes of JSON, and the wrap is measured as built.
        log.check("LM6 15,000 plain bytes fit", (try? wrapped(String(repeating: "a", count: 15_000))) != nil)
        log.refused("LM6 15,000 bytes that escape badly do not fit", GiftWrap.Failure.wrapTooLarge) {
            _ = try wrapped(String(repeating: "\"", count: 15_000))
        }
        // The largest text that fits is found by building, not by a formula.
        var low = 24_000
        var high = 30_000
        while high - low > 1 {
            let middle = (low + high) / 2
            if (try? wrapped(String(repeating: "a", count: middle))) != nil { low = middle } else { high = middle }
        }
        let atBoundary = try? wrapped(String(repeating: "a", count: low))
        log.check("LM7 the largest plain text found by building fits, and its wrap is within the limit",
                  atBoundary.map { $0.encodedByteCount <= LinkLimits.wrapBytes } == true && low > 24_000, "\(low) bytes of text")
        log.refused("LM7 one byte more of text does not fit", GiftWrap.Failure.wrapTooLarge) {
            _ = try wrapped(String(repeating: "a", count: low + 1))
        }
        // The limit on arrival, to the byte: the same sealed rumor in wraps
        // of exactly 60,000 and 60,001 bytes (a filler tag sets the size).
        guard let small = parcel.rumor("exact"),
              let sealText = (try? GiftWrap.makeSeal(small, author: parcel.author, recipient: parcel.recipient.publicKey, now: parcel.now, entropy: &entropy))?.encoded() else {
            log.check("LM12 a seal is built for the size test", false)
            return
        }
        func sized(_ target: Int) -> NostrEvent? {
            let me = parcel.recipient.publicKey.hex
            guard let empty = parcel.wrap(sealText: sealText, tags: [["p", me], ["filler", ""]]) else { return nil }
            let filler = String(repeating: "f", count: target - empty.encodedByteCount)
            return parcel.wrap(sealText: sealText, tags: [["p", me], ["filler", filler]])
        }
        let exact = sized(LinkLimits.wrapBytes)
        let over = sized(LinkLimits.wrapBytes + 1)
        log.check("LM12 (control) the two wraps are exactly 60,000 and 60,001 bytes",
                  exact?.encodedByteCount == 60_000 && over?.encodedByteCount == 60_001)
        log.accepted("LM12 a wrap of exactly 60,000 bytes is opened") { try parcel.unwrap(exact).rumor == small }
        log.refused("LM13 a wrap of 60,001 bytes is refused", GiftWrap.Failure.wrapTooLarge) { _ = try parcel.unwrap(over) }
        // An oversized wrap with valid signatures at every layer.
        guard let rumor = try? DirectMessage.chat(text: String(repeating: "a", count: 30_000), from: parcel.author.publicKey, to: parcel.recipient.publicKey, createdAt: parcel.now),
              let oversized = try? GiftWrap.assemble(rumor, author: parcel.author, recipient: parcel.recipient.publicKey, delivery: .durable, now: parcel.now, entropy: &entropy) else {
            log.check("LM8 an oversized wrap is built for the test", false)
            return
        }
        log.check("LM8 (control) the oversized wrap is over the limit and correctly signed",
                  oversized.encodedByteCount > LinkLimits.wrapBytes && (try? oversized.verify()) != nil)
        log.refused("LM9 a wrap over 60,000 bytes is refused on arrival", GiftWrap.Failure.wrapTooLarge) { _ = try parcel.unwrap(oversized) }
        log.check("LM10 each encryption layer is held to NIP-44's original limit", LinkLimits.layerPlaintextBytes == 65_535)
        log.refused("LM11 a challenge longer than 512 bytes is not signed", RelayAuth.Failure.challenge) {
            _ = try RelayAuth.response(challenge: String(repeating: "c", count: 513), relayURL: "wss://relay.example/", secret: parcel.author, now: parcel.now, entropy: &entropy)
        }
    }
}
