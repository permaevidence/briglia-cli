extension BrigliaLinkSelfCheck {
    /// The official BIP-340 vectors: every row's signature result, and for
    /// rows with a secret key the public key and the exact signature.
    static func checkBIP340(_ log: CheckLog) {
        guard let bytes = log.pinned("bip340-test-vectors.csv", code: "BS0") else { return }
        let rows = String(decoding: bytes, as: UTF8.self).split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }).dropFirst()
        log.check("BS0 the 19 official vectors are present", rows.count == 19, "\(rows.count) rows")
        for row in rows {
            let fields = row.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 7, let secret = LinkHex.decodeAnyCase(fields[1]), let coordinate = LinkHex.decodeAnyCase(fields[2]),
                  let auxiliary = LinkHex.decodeAnyCase(fields[3]), let message = LinkHex.decodeAnyCase(fields[4]),
                  let signature = LinkHex.decodeAnyCase(fields[5]) else {
                log.check("BS0 vector row \(fields.first ?? "?") is readable", false)
                continue
            }
            let index = fields[0]
            let expected = fields[6] == "TRUE"
            if !secret.isEmpty {
                let key = try? LinkSecretKey(bytes: secret)
                log.check("BS1 vector \(index): public key of the secret key", key?.publicKey.coordinate == coordinate)
                let made = try? key?.signature(over: message, auxiliary: auxiliary)
                log.check("BS2 vector \(index): signature, byte for byte", made == signature)
            }
            let publicKey = try? LinkPublicKey(coordinate: coordinate)
            let verified = publicKey?.verifies(signature: signature, message: message) ?? false
            log.check("BS3 vector \(index): verification is \(expected ? "TRUE" : "FALSE")", verified == expected,
                      "got \(verified)")
        }
        checkKeyRules(log)
    }

    private static func checkKeyRules(_ log: CheckLog) {
        let order = "fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141"
        log.refused("BK1 secret key zero is refused", LinkKeyFailure.invalidSecretKey) {
            _ = try LinkSecretKey(bytes: [UInt8](repeating: 0, count: 32))
        }
        log.refused("BK2 secret key equal to the curve order is refused", LinkKeyFailure.invalidSecretKey) {
            _ = try LinkSecretKey(hex: order)
        }
        log.accepted("BK3 the curve order minus one is a secret key") {
            _ = try LinkSecretKey(hex: String(order.dropLast()) + "0")
            return true
        }
        log.refused("BK4 a 31-byte secret key is refused", LinkKeyFailure.invalidSecretKey) {
            _ = try LinkSecretKey(bytes: [UInt8](repeating: 1, count: 31))
        }
        log.refused("BK5 a public key that is not on the curve is refused", LinkKeyFailure.invalidPublicKey) {
            _ = try LinkPublicKey(hex: "eefdea4cdb677750a420fee807eacf21eb9898ae79b9768766e4faa04a2d4a34")
        }
        log.refused("BK6 an upper-case public key is refused", LinkKeyFailure.invalidPublicKey) {
            _ = try LinkPublicKey(hex: "F9308A019258C31049344F85F89D5229B531C845836F99B08601F113BCE036F9")
        }
        log.refused("BK7 a public key at or above the field prime is refused", LinkKeyFailure.invalidPublicKey) {
            _ = try LinkPublicKey(hex: "fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc30")
        }
        // generate(): an invalid draw is drawn again, never patched.
        let valid = [UInt8](repeating: 0x11, count: 32)
        var entropy = ReplayEntropy([UInt8](repeating: 0xff, count: 32) + [UInt8](repeating: 0, count: 32) + valid)
        let key = LinkSecretKey.generate(entropy: &entropy)
        log.check("BK8 key generation skips draws outside 1...n-1", key.secretBytes() == valid && entropy.fullyConsumed)
        var osEntropy = SystemEntropy()
        let first = LinkSecretKey.generate(entropy: &osEntropy)
        let second = LinkSecretKey.generate(entropy: &osEntropy)
        log.check("BK9 two generated keys differ", first.secretBytes() != second.secretBytes()
            && first.publicKey != second.publicKey)
        log.check("BK10 a secret key's text form does not contain the scalar",
                  !"\(first)".contains(LinkHex.encode(first.secretBytes())) && !"\(first)".contains(LinkHex.encode(first.secretBytes().prefix(4))))
        // Signing uses the auxiliary randomness it is given.
        let message = [UInt8](repeating: 7, count: 32)
        let one = try? first.signature(over: message, auxiliary: [UInt8](repeating: 1, count: 32))
        let two = try? first.signature(over: message, auxiliary: [UInt8](repeating: 2, count: 32))
        log.check("BK11 different auxiliary randomness, different signature, both valid", one != nil && two != nil && one != two
            && first.publicKey.verifies(signature: one ?? [], message: message)
            && first.publicKey.verifies(signature: two ?? [], message: message))
        log.check("BK12 a signature does not verify under another key or message",
                  !second.publicKey.verifies(signature: one ?? [], message: message)
                      && !first.publicKey.verifies(signature: one ?? [], message: [UInt8](repeating: 8, count: 32)))
        log.refused("BK13 auxiliary randomness of the wrong length is refused", LinkKeyFailure.invalidLength) {
            _ = try first.signature(over: message, auxiliary: [UInt8](repeating: 1, count: 31))
        }
        // ECDH: both sides get the same coordinate, whatever the parities.
        let sharedOne = try? first.sharedCoordinate(with: second.publicKey)
        let sharedTwo = try? second.sharedCoordinate(with: first.publicKey)
        log.check("BK14 ECDH is symmetric", sharedOne != nil && sharedOne == sharedTwo && sharedOne?.count == 32)
    }
}
