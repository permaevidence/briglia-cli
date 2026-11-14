extension BrigliaLinkSelfCheck {
    static func checkPrimitives(_ log: CheckLog) {
        checkDigests(log)
        checkChaCha(log)
        checkBytes(log)
        checkExactText(log)
    }

    /// Text from the wire is compared by bytes, never by Swift's `==`
    /// (canonical equivalence): U+212A KELVIN SIGN is not "K".
    private static func checkExactText(_ log: CheckLog) {
        let kelvin = "\u{212A}"
        log.check("TX0 (control) Swift itself calls KELVIN SIGN and K equal", kelvin == "K")
        log.check("TX1 this module does not", !LinkText.same(kelvin, "K") && LinkText.same("K", "K"))
        log.check("TX2 a composed and a decomposed letter are different text here",
                  !LinkText.same("\u{e9}", "e\u{301}") && "\u{e9}" == "e\u{301}")
        let object = try? LinkJSON.parse("{\"K\":1,\"\\u212a\":2}", maximumBytes: 100)
        log.check("TX3 two JSON members whose names only Swift calls equal are two members",
                  object?.members?.count == 2 && object?.member("K")?.integerValue == 1 && object?.member(kelvin)?.integerValue == 2)
        log.check("TX4 JSON values are compared by their bytes", LinkJSON.string(kelvin) != LinkJSON.string("K")
            && LinkJSON.string("K") == LinkJSON.string("K"))
        log.check("TX5 tags are found by exact name",
                  LinkText.values([[kelvin, "a"], ["K", "b"], ["K"]], named: "K") == ["b"] && LinkText.tags([[kelvin, "a"]], named: "K").isEmpty)
        let secret = CheckKeys.secret("exact-text")
        var entropy = SystemEntropy()
        if let response = try? RelayAuth.response(challenge: kelvin, relayURL: "wss://relay.example/", secret: secret, now: 1_000, entropy: &entropy) {
            log.refused("TX6 a challenge that only Swift calls equal is another challenge", RelayAuth.Failure.challengeMismatch) {
                _ = try RelayAuth.verify(response, challenge: "K", relayURL: "wss://relay.example/", now: 1_000)
            }
        }
        if let rumor = try? NostrRumor(kind: 1, tags: [[kelvin, "x"]], content: "e\u{301}", createdAt: 1, author: secret.publicKey),
           let twin = try? NostrRumor(kind: 1, tags: [["K", "x"]], content: "\u{e9}", createdAt: 1, author: secret.publicKey) {
            log.check("TX7 rumors that differ only in such text are different rumors with different ids", rumor != twin && rumor.id != twin.id)
        }
    }

    /// SHA-256 (FIPS 180-4 "abc"), HMAC (RFC 4231 case 2), HKDF (RFC 5869 case 1).
    private static func checkDigests(_ log: CheckLog) {
        log.check("HK1 SHA-256 of abc", LinkHex.encode(LinkDigest.sha256(Array("abc".utf8)))
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let mac = LinkDigest.hmacSHA256(key: Array("Jefe".utf8), Array("what do ya want for nothing?".utf8))
        log.check("HK2 HMAC-SHA256, RFC 4231 case 2", LinkHex.encode(mac)
            == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        log.check("HK3 a matching MAC is accepted", LinkDigest.hmacSHA256Matches(
            key: Array("Jefe".utf8), Array("what do ya want for nothing?".utf8), mac: mac))
        var wrong = mac
        wrong[31] ^= 1
        log.check("HK4 a MAC with one changed bit is refused", !LinkDigest.hmacSHA256Matches(
            key: Array("Jefe".utf8), Array("what do ya want for nothing?".utf8), mac: wrong))
        log.check("HK5 a truncated MAC is refused", !LinkDigest.hmacSHA256Matches(
            key: Array("Jefe".utf8), Array("what do ya want for nothing?".utf8), mac: Array(mac.prefix(31))))
        let inputKey = [UInt8](repeating: 0x0b, count: 22)
        let salt = (0...12).map { UInt8($0) }
        let info = (0xf0...0xf9).map { UInt8($0) }
        let prk = LinkDigest.hkdfExtract(salt: salt, inputKey: inputKey)
        log.check("HK6 HKDF-extract, RFC 5869 case 1", LinkHex.encode(prk)
            == "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5")
        log.check("HK7 HKDF-expand, RFC 5869 case 1", LinkHex.encode(LinkDigest.hkdfExpand(pseudoRandomKey: prk, info: info, length: 42))
            == "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
    }

    /// RFC 8439 §2.3.2, §2.4.2, Appendix A.1 and A.2.
    private static func checkChaCha(_ log: CheckLog) {
        guard let file = log.pinnedJSON("rfc8439-chacha20.json", code: "CH0") else { return }
        let blocks = file.list("block")
        let encryptions = file.list("encryption")
        log.check("CH0 the RFC's 6 block and 4 encryption vectors are present", blocks.count == 6 && encryptions.count == 4)
        for vector in blocks {
            let counter = UInt32(vector.number("counter"))
            let keyStream = ChaCha20.block(key: vector.hexBytes("key"), counter: counter, nonce: vector.hexBytes("nonce"))
            log.check("CH1 block function, RFC 8439 \(vector.text("name"))", LinkHex.encode(keyStream) == vector.text("keystream"))
        }
        for vector in encryptions {
            let counter = UInt32(vector.number("counter"))
            let key = vector.hexBytes("key")
            let nonce = vector.hexBytes("nonce")
            let ciphertext = ChaCha20.applyKeyStream(key: key, nonce: nonce, initialCounter: counter, vector.hexBytes("plaintext"))
            log.check("CH2 encryption, RFC 8439 \(vector.text("name"))", LinkHex.encode(ciphertext) == vector.text("ciphertext"))
            let plaintext = ChaCha20.applyKeyStream(key: key, nonce: nonce, initialCounter: counter, ciphertext)
            log.check("CH3 decryption, RFC 8439 \(vector.text("name"))", LinkHex.encode(plaintext) == vector.text("plaintext"))
        }
        // The counter moves from block to block: bytes 64...127 of a long
        // key stream are the block with the next counter (A.1 #1 then #2).
        if blocks.count >= 3 {
            let zeroKey = blocks[1].hexBytes("key")
            let zeroNonce = blocks[1].hexBytes("nonce")
            let stream = ChaCha20.applyKeyStream(key: zeroKey, nonce: zeroNonce, [UInt8](repeating: 0, count: 130))
            log.check("CH4 a long key stream is block 0, block 1, block 2 …",
                      LinkHex.encode(stream[0..<64]) == blocks[1].text("keystream")
                          && LinkHex.encode(stream[64..<128]) == blocks[2].text("keystream") && stream.count == 130)
        }
        log.check("CH5 nothing in, nothing out", ChaCha20.applyKeyStream(
            key: [UInt8](repeating: 1, count: 32), nonce: [UInt8](repeating: 2, count: 12), []).isEmpty)
    }

    private static func checkBytes(_ log: CheckLog) {
        log.check("BY1 hex encodes lower case", LinkHex.encode([0x00, 0x0f, 0xa5, 0xff]) == "000fa5ff")
        log.check("BY2 hex decodes lower case", LinkHex.decode("000fa5ff") == [0x00, 0x0f, 0xa5, 0xff])
        log.check("BY3 upper-case hex is refused on the wire", LinkHex.decode("000FA5FF") == nil)
        log.check("BY4 odd length and non-hex are refused", LinkHex.decode("abc") == nil && LinkHex.decode("zz") == nil
            && LinkHex.decode("0x") == nil)
        log.check("BY5 the vector reader takes upper case", LinkHex.decodeAnyCase("000FA5ff") == [0x00, 0x0f, 0xa5, 0xff])
        // uniform(upTo:): the largest value below the rejection limit maps
        // into range, a value at or above the limit is skipped.
        let span: UInt64 = 601
        let limit = UInt64.max - UInt64.max % span
        func word(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8(value >> (56 - 8 * UInt64($0)) & 0xff) } }
        var first = ReplayEntropy(word(limit - 1))
        log.check("BY6 a draw just below the limit is used", LinkWire.uniform(upTo: 600, entropy: &first) == (limit - 1) % span
            && first.fullyConsumed)
        var second = ReplayEntropy(word(limit) + word(UInt64.max) + word(1234))
        log.check("BY7 a draw at or above the limit is drawn again (no modulo bias)",
                  LinkWire.uniform(upTo: 600, entropy: &second) == 1234 % span && second.fullyConsumed)
        var third = ReplayEntropy(word(600) + word(0))
        let high = LinkWire.uniform(upTo: 600, entropy: &third)
        let low = LinkWire.uniform(upTo: 600, entropy: &third)
        log.check("BY8 both ends of the range are reachable", high == 600 && low == 0)
        var osEntropy = SystemEntropy()
        let one = osEntropy.nextBytes(32)
        let two = osEntropy.nextBytes(32)
        log.check("BY9 the operating system source returns what was asked and does not repeat", one.count == 32 && two.count == 32 && one != two
            && osEntropy.nextBytes(0).isEmpty)
        var scriptedOne = ScriptedEntropy(seed: "s")
        var scriptedTwo = ScriptedEntropy(seed: "s")
        log.check("BY10 the scripted source is reproducible", scriptedOne.nextBytes(70) == scriptedTwo.nextBytes(70))
    }
}
