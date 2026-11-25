import Foundation

extension BrigliaLinkSelfCheck {
    /// The official NIP-44 vectors (`nip44.vectors.json`), used as the NIP
    /// says, then this module's own rules: version 2 only, original format
    /// only, strict base64.
    static func checkNIP44(_ log: CheckLog) {
        guard let file = log.pinnedJSON("nip44.vectors.json", code: "N0") else { return }
        guard let valid = file.member("v2")?.member("valid"), let invalid = file.member("v2")?.member("invalid") else {
            log.check("SETUP-N0 the vector file has v2.valid and v2.invalid", false)
            return
        }
        checkNIP44Keys(log, valid)
        checkNIP44Messages(log, valid)
        checkNIP44Invalid(log, invalid)
        checkNIP44Format(log)
        checkNIP44Strictness(log)
    }

    private static func conversationKey(_ secretHex: String, _ publicHex: String) throws -> ConversationKey {
        try NIP44.conversationKey(secret: LinkSecretKey(hex: secretHex), peer: LinkPublicKey(hex: publicHex))
    }

    private static func checkNIP44Keys(_ log: CheckLog, _ valid: LinkJSON) {
        let conversations = valid.list("get_conversation_key")
        log.check("N0 35 conversation-key vectors", conversations.count == 35, "\(conversations.count)")
        for (index, vector) in conversations.enumerated() {
            let key = try? conversationKey(vector.text("sec1"), vector.text("pub2"))
            log.check("N1 conversation key, vector \(index + 1)", key.map { LinkHex.encode($0.bytes) } == vector.text("conversation_key"))
        }
        let messageKeys = valid.member("get_message_keys")
        let conversation = messageKeys?.hexBytes("conversation_key") ?? []
        let keys = messageKeys?.list("keys") ?? []
        log.check("N0 32 message-key vectors", keys.count == 32, "\(keys.count)")
        for (index, vector) in keys.enumerated() {
            let made = try? NIP44.messageKeys(conversationKey: conversation, nonce: vector.hexBytes("nonce"))
            log.check("N2 message keys, vector \(index + 1)", made?.chachaKey == vector.hexBytes("chacha_key")
                && made?.chachaNonce == vector.hexBytes("chacha_nonce") && made?.hmacKey == vector.hexBytes("hmac_key"))
        }
        let lengths = valid.list("calc_padded_len")
        log.check("N0 24 padded-length vectors", lengths.count == 24, "\(lengths.count)")
        for pair in lengths {
            let values = pair.arrayValue?.compactMap { $0.integerValue } ?? []
            guard values.count == 2 else { log.check("SETUP-N3 padded length vector is a pair", false); continue }
            log.check("N3 padded length of \(values[0]) is \(values[1])", NIP44.paddedLength(Int(values[0])) == Int(values[1]))
        }
    }

    private static func checkNIP44Messages(_ log: CheckLog, _ valid: LinkJSON) {
        let conversations = valid.list("encrypt_decrypt")
        log.check("N0 10 encrypt-decrypt vectors", conversations.count == 10, "\(conversations.count)")
        for (index, vector) in conversations.enumerated() {
            let number = index + 1
            guard let first = try? LinkSecretKey(hex: vector.text("sec1")), let second = try? LinkSecretKey(hex: vector.text("sec2")),
                  let forward = try? NIP44.conversationKey(secret: first, peer: second.publicKey),
                  let backward = try? NIP44.conversationKey(secret: second, peer: first.publicKey) else {
                log.check("N4 encrypt-decrypt vector \(number): keys", false)
                continue
            }
            log.check("N4 encrypt-decrypt vector \(number): conversation key, both directions",
                      LinkHex.encode(forward.bytes) == vector.text("conversation_key") && forward.bytes == backward.bytes)
            let payload = try? NIP44.encrypt(vector.text("plaintext"), key: forward, nonce: vector.hexBytes("nonce"))
            log.check("N5 encrypt-decrypt vector \(number): payload, byte for byte", sameBytes(payload, vector.text("payload")))
            let plaintext = try? NIP44.decrypt(vector.text("payload"), key: backward)
            log.check("N6 encrypt-decrypt vector \(number): decrypts to the plaintext", sameBytes(plaintext, vector.text("plaintext")))
        }
        let long = valid.list("encrypt_decrypt_long_msg")
        log.check("N0 3 long-message vectors", long.count == 3, "\(long.count)")
        for (index, vector) in long.enumerated() {
            let number = index + 1
            let plaintext = String(repeating: vector.text("pattern"), count: Int(vector.number("repeat")))
            log.check("N7 long vector \(number): plaintext checksum",
                      LinkHex.encode(LinkDigest.sha256(Array(plaintext.utf8))) == vector.text("plaintext_sha256"))
            guard let key = try? ConversationKey(bytes: vector.hexBytes("conversation_key")),
                  let payload = try? NIP44.encrypt(plaintext, key: key, nonce: vector.hexBytes("nonce")) else {
                log.check("N8 long vector \(number): encrypts", false)
                continue
            }
            log.check("N8 long vector \(number): payload checksum",
                      LinkHex.encode(LinkDigest.sha256(Array(payload.utf8))) == vector.text("payload_sha256"))
            log.check("N9 long vector \(number): decrypts to the plaintext", (try? NIP44.decrypt(payload, key: key)) == plaintext)
        }
    }

    private static func checkNIP44Invalid(_ log: CheckLog, _ invalid: LinkJSON) {
        let key = try? ConversationKey(bytes: [UInt8](repeating: 5, count: 32))
        let nonce = [UInt8](repeating: 6, count: 32)
        let lengths = invalid.list("encrypt_msg_lengths").compactMap { $0.integerValue }
        log.check("N0 4 invalid plaintext lengths", lengths.count == 4, "\(lengths.count)")
        for length in lengths {
            log.refused("NX1 a plaintext of \(length) bytes is refused", NIP44.Failure.plaintextLength) {
                guard let key else { return }
                _ = try NIP44.encrypt(String(repeating: "a", count: Int(length)), key: key, nonce: nonce)
            }
        }
        let conversations = invalid.list("get_conversation_key")
        log.check("N0 8 invalid conversation-key vectors", conversations.count == 8, "\(conversations.count)")
        for (index, vector) in conversations.enumerated() {
            log.refusedSomehow("NX2 invalid key vector \(index + 1) (\(vector.text("note"))) is refused") {
                _ = try conversationKey(vector.text("sec1"), vector.text("pub2"))
            }
        }
        let payloads = invalid.list("decrypt")
        log.check("N0 12 invalid payload vectors", payloads.count == 12, "\(payloads.count)")
        for (index, vector) in payloads.enumerated() {
            log.refusedSomehow("NX3 invalid payload vector \(index + 1) (\(vector.text("note"))) is refused") {
                _ = try NIP44.decrypt(vector.text("payload"), key: ConversationKey(bytes: vector.hexBytes("conversation_key")))
            }
        }
    }

    /// The boundary of the original format. The three checksums are the
    /// "Extended length prefix test vectors" table of NIP-44 (text of the
    /// NIP, nostr-protocol/nips 1fb3a95f): conversation key of secret keys
    /// 1 and 2, nonce 00…01, the byte `a` repeated.
    private static func checkNIP44Format(_ log: CheckLog) {
        guard let key = try? ConversationKey(bytes: LinkHex.decode("c41c775356fd92eadc63ff5a0dc1da211b268cbea22316767095b2871ea1412d") ?? []) else {
            log.check("NF0 key", false)
            return
        }
        let nonce = [UInt8](repeating: 0, count: 31) + [1]
        let largest = String(repeating: "a", count: 65_535)
        let payload = try? NIP44.encrypt(largest, key: key, nonce: nonce)
        log.check("NF1 65,535 bytes: the largest original-format payload, NIP-44's checksum",
                  payload.map { LinkHex.encode(LinkDigest.sha256(Array($0.utf8))) } == "6d8c2810d1e870fbaa1f0a0937126cca837a15f9260e27060c331d70a3c0bc84")
        log.check("NF2 its length is the maximum this module accepts", payload?.utf8.count == NIP44.maximumPayloadCharacters)
        log.check("NF3 and it decrypts", payload.flatMap { try? NIP44.decrypt($0, key: key) } == largest)
        log.refused("NF4 65,536 bytes are not encrypted (no extended format is produced)", NIP44.Failure.plaintextLength) {
            _ = try NIP44.encrypt(largest + "a", key: key, nonce: nonce)
        }
        // The NIP's own extended payload for 65,536 bytes, rebuilt here from
        // its definition so it can be shown to be refused.
        var extended: [UInt8] = [0, 0, 0, 1, 0, 0]
        extended.append(contentsOf: [UInt8](repeating: 0x61, count: 65_536))
        let official = try? NIP44.assemble(padded: extended, key: key, nonce: nonce)
        log.check("NF5 the NIP's extended-format payload for 65,536 bytes is reproduced (its checksum)",
                  official.map { LinkHex.encode(LinkDigest.sha256(Array($0.utf8))) } == "b7b4edb36ba92e267d322d56d9aebc22e7fa96ff52e3c12adc07f07a43cbc616")
        log.refused("NF6 that extended-format payload is refused by its length, before any decoding", NIP44.Failure.payloadLength) {
            _ = try NIP44.decrypt(official ?? "", key: key)
        }
        // The two zero bytes that announce the 6-byte prefix, in a payload
        // of ordinary size with a valid MAC.
        var small: [UInt8] = [0, 0, 0, 1, 0, 0]
        small.append(contentsOf: [UInt8](repeating: 0x61, count: 28))
        log.refused("NF7 a padded plaintext that starts with the extended prefix is refused", NIP44.Failure.extendedLengthFormat) {
            _ = try NIP44.decrypt(NIP44.assemble(padded: small, key: key, nonce: nonce), key: key)
        }
        var wrongPadding = try? NIP44.pad(Array("abc".utf8))
        wrongPadding?.append(contentsOf: [UInt8](repeating: 0, count: 32))
        log.refused("NF8 padding that is not the padded length of the announced size is refused", NIP44.Failure.invalidPadding) {
            _ = try NIP44.decrypt(NIP44.assemble(padded: wrongPadding ?? [], key: key, nonce: nonce), key: key)
        }
        var announcesMore = try? NIP44.pad(Array("abc".utf8))
        announcesMore?[1] = 200
        log.refused("NF9 a length prefix larger than the content is refused", NIP44.Failure.invalidPadding) {
            _ = try NIP44.decrypt(NIP44.assemble(padded: announcesMore ?? [], key: key, nonce: nonce), key: key)
        }
    }

    private static func rebuilt(_ payload: String, _ change: (inout [UInt8]) -> Void) -> String {
        var raw = Array(Data(base64Encoded: payload) ?? Data())
        change(&raw)
        return Data(raw).base64EncodedString()
    }

    private static func checkNIP44Strictness(_ log: CheckLog) {
        guard let key = try? ConversationKey(bytes: [UInt8](repeating: 9, count: 32)),
              let other = try? ConversationKey(bytes: [UInt8](repeating: 10, count: 32)) else { return }
        let nonce = [UInt8](repeating: 3, count: 32)
        // 33 bytes of text: 131 payload bytes, so the base64 ends in "=".
        let text = String(repeating: "m", count: 33)
        guard let payload = try? NIP44.encrypt(text, key: key, nonce: nonce) else {
            log.check("NS0 encrypts", false)
            return
        }
        log.check("NS1 round trip", (try? NIP44.decrypt(payload, key: key)) == text && payload.hasSuffix("="))
        log.refused("NS2 another conversation key cannot open it", NIP44.Failure.invalidMAC) {
            _ = try NIP44.decrypt(payload, key: other)
        }
        log.refused("NS3 one changed ciphertext bit is refused by the MAC", NIP44.Failure.invalidMAC) {
            _ = try NIP44.decrypt(rebuilt(payload) { $0[40] ^= 1 }, key: key)
        }
        log.refused("NS4 one changed nonce bit is refused by the MAC", NIP44.Failure.invalidMAC) {
            _ = try NIP44.decrypt(rebuilt(payload) { $0[5] ^= 1 }, key: key)
        }
        log.refused("NS5 one changed MAC bit is refused", NIP44.Failure.invalidMAC) {
            _ = try NIP44.decrypt(rebuilt(payload) { $0[$0.count - 1] ^= 1 }, key: key)
        }
        for version in [UInt8(0), 1, 3, 255] {
            log.refused("NS6 version byte \(version) is refused", NIP44.Failure.unknownVersion) {
                _ = try NIP44.decrypt(rebuilt(payload) { $0[0] = version }, key: key)
            }
        }
        log.refused("NS7 a payload marked # is an unknown version", NIP44.Failure.unknownVersion) {
            _ = try NIP44.decrypt("#" + payload, key: key)
        }
        log.refused("NS8 an empty payload is refused", NIP44.Failure.unknownVersion) {
            _ = try NIP44.decrypt("", key: key)
        }
        log.refused("NS9 a payload longer than the original format allows is refused before decoding", NIP44.Failure.payloadLength) {
            _ = try NIP44.decrypt(String(repeating: "A", count: NIP44.maximumPayloadCharacters + 4), key: key)
        }
        // Non-canonical base64: the same bytes under another spelling (the
        // unused bits of the last character before "=" set).
        var characters = Array(payload.utf8)
        let last = characters.count - 2
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        if let value = alphabet.firstIndex(of: characters[last]) { characters[last] = alphabet[value | 1] == characters[last] ? alphabet[value ^ 1] : alphabet[value | 1] }
        log.refused("NS10 base64 that is not the canonical spelling of its bytes is refused", NIP44.Failure.invalidBase64) {
            _ = try NIP44.decrypt(String(decoding: characters, as: UTF8.self), key: key)
        }
        log.refused("NS11 base64 with a line break inside is refused", NIP44.Failure.invalidBase64) {
            _ = try NIP44.decrypt(String(payload.prefix(60)) + "\n" + String(payload.dropFirst(60)), key: key)
        }
        log.refused("NS12 a plaintext that is not UTF-8 is refused", NIP44.Failure.invalidUTF8) {
            _ = try NIP44.decrypt(NIP44.assemble(padded: NIP44.pad([0xff, 0xfe, 0x41]), key: key, nonce: nonce), key: key)
        }
        log.refused("NS13 a nonce that is not 32 bytes is refused", NIP44.Failure.keyLength) {
            _ = try NIP44.encrypt("a", key: key, nonce: [UInt8](repeating: 3, count: 31))
        }
        var entropy = SystemEntropy()
        let first = try? NIP44.encrypt(text, key: key, entropy: &entropy)
        let second = try? NIP44.encrypt(text, key: key, entropy: &entropy)
        log.check("NS14 two encryptions of the same text use different nonces", first != nil && second != nil && first != second
            && first.flatMap { try? NIP44.decrypt($0, key: key) } == text && second.flatMap { try? NIP44.decrypt($0, key: key) } == text)
        var replay = ReplayEntropy(nonce)
        log.check("NS15 the nonce is 32 bytes taken from the entropy source",
                  (try? NIP44.encrypt(text, key: key, entropy: &replay)) == payload && replay.fullyConsumed)
    }
}
