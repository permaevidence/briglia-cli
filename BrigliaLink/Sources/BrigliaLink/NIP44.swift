import Foundation

/// The symmetric key two parties share (NIP-44 `conversation_key`):
/// HKDF-extract over the ECDH x coordinate. The same for both directions.
public struct ConversationKey: Sendable {
    let bytes: [UInt8]

    init(bytes: [UInt8]) throws {
        guard bytes.count == 32 else { throw NIP44.Failure.keyLength }
        self.bytes = bytes
    }
}

/// NIP-44 encrypted payloads, **version 2, original format only**: the
/// 2-byte length prefix, plaintext of 1...65,535 bytes. Version 1 was never
/// adopted and any other version byte is refused. The large-message
/// extension added to the NIP in June 2026 (a 6-byte prefix after two zero
/// bytes) is neither produced nor accepted: every Briglia Link message stays
/// far below 64 KB (plan §4.6, §9.1).
public enum NIP44 {
    public enum Failure: Error, Equatable, Sendable {
        /// Empty payload, a `#` prefix, or a version byte other than 2.
        case unknownVersion
        /// The base64 text is shorter or longer than a version-2 payload can be.
        case payloadLength
        /// Not base64, or not the canonical base64 of its own bytes.
        case invalidBase64
        /// The decoded payload is shorter or longer than version 2 allows.
        case dataLength
        case invalidMAC
        case invalidPadding
        /// The padded plaintext announces the 6-byte (large-message) prefix.
        case extendedLengthFormat
        /// Plaintext outside 1...65,535 bytes.
        case plaintextLength
        case invalidUTF8
        /// A key or nonce that is not 32 bytes.
        case keyLength
    }

    static let version: UInt8 = 2
    static let saltText = "nip44-v2"
    public static let minimumPlaintextBytes = 1
    public static let maximumPlaintextBytes = 65_535
    /// version (1) + nonce (32) + prefix (2) + padded (32...65,536) + MAC (32).
    static let minimumDataBytes = 99
    static let maximumDataBytes = 65_603
    static let minimumPayloadCharacters = 132
    /// base64 of 65,603 bytes.
    static let maximumPayloadCharacters = 87_472

    // MARK: Keys

    /// `conv(a, B) == conv(b, A)`. Throws for a public key that is not on the
    /// curve; a secret key outside `1...n-1` cannot exist as a `LinkSecretKey`.
    public static func conversationKey(secret: LinkSecretKey, peer: LinkPublicKey) throws -> ConversationKey {
        let shared = try secret.sharedCoordinate(with: peer)
        return try ConversationKey(bytes: LinkDigest.hkdfExtract(salt: Array(saltText.utf8), inputKey: shared))
    }

    struct MessageKeys {
        let chachaKey: [UInt8]
        let chachaNonce: [UInt8]
        let hmacKey: [UInt8]
    }

    static func messageKeys(conversationKey: [UInt8], nonce: [UInt8]) throws -> MessageKeys {
        guard conversationKey.count == 32, nonce.count == 32 else { throw Failure.keyLength }
        let keys = LinkDigest.hkdfExpand(pseudoRandomKey: conversationKey, info: nonce, length: 76)
        return MessageKeys(chachaKey: Array(keys[0..<32]), chachaNonce: Array(keys[32..<44]), hmacKey: Array(keys[44..<76]))
    }

    // MARK: Padding

    /// The padded length for an unpadded length of at least 1 (NIP-44
    /// `calc_padded_len`).
    static func paddedLength(_ unpadded: Int) -> Int {
        precondition(unpadded >= 1, "padded length of an empty plaintext")
        if unpadded <= 32 { return 32 }
        let nextPower = 1 << (Int.bitWidth - (unpadded - 1).leadingZeroBitCount)
        let chunk = nextPower <= 256 ? 32 : nextPower / 8
        return chunk * ((unpadded - 1) / chunk + 1)
    }

    static func pad(_ plaintext: [UInt8]) throws -> [UInt8] {
        guard plaintext.count >= minimumPlaintextBytes, plaintext.count <= maximumPlaintextBytes else {
            throw Failure.plaintextLength
        }
        var padded: [UInt8] = LinkWire.bigEndian(UInt16(plaintext.count))
        padded.append(contentsOf: plaintext)
        padded.append(contentsOf: [UInt8](repeating: 0, count: paddedLength(plaintext.count) - plaintext.count))
        return padded
    }

    static func unpad(_ padded: [UInt8]) throws -> [UInt8] {
        guard padded.count >= 2 else { throw Failure.invalidPadding }
        let length = Int(padded[0]) << 8 | Int(padded[1])
        // Two zero bytes announce the 6-byte prefix of the large-message
        // extension. Not accepted here, whatever follows.
        guard length != 0 else { throw Failure.extendedLengthFormat }
        guard padded.count == 2 + paddedLength(length) else { throw Failure.invalidPadding }
        return Array(padded[2..<2 + length])
    }

    // MARK: Encrypt, decrypt

    /// Encrypts with a fresh 32-byte nonce from `entropy`.
    public static func encrypt(_ plaintext: String, key: ConversationKey, entropy: inout some LinkEntropySource) throws -> String {
        try encrypt(plaintext, key: key, nonce: entropy.nextBytes(32))
    }

    /// The vectors and fixtures need a chosen nonce; nothing else may pass one.
    static func encrypt(_ plaintext: String, key: ConversationKey, nonce: [UInt8]) throws -> String {
        try assemble(padded: pad(Array(plaintext.utf8)), key: key, nonce: nonce)
    }

    /// Everything after padding. Internal so the self-check can build a
    /// payload this module refuses to produce (the extended prefix).
    static func assemble(padded: [UInt8], key: ConversationKey, nonce: [UInt8]) throws -> String {
        let keys = try messageKeys(conversationKey: key.bytes, nonce: nonce)
        let ciphertext = ChaCha20.applyKeyStream(key: keys.chachaKey, nonce: keys.chachaNonce, padded)
        let mac = LinkDigest.hmacSHA256(key: keys.hmacKey, nonce + ciphertext)
        var raw: [UInt8] = [version]
        raw.append(contentsOf: nonce)
        raw.append(contentsOf: ciphertext)
        raw.append(contentsOf: mac)
        return Data(raw).base64EncodedString()
    }

    /// The caller must have verified the signature of the event that carries
    /// the payload first (NIP-44); `GiftWrap.unwrap` does.
    public static func decrypt(_ payload: String, key: ConversationKey) throws -> String {
        let characters = payload.utf8.count
        guard characters > 0, payload.utf8.first != 0x23 else { throw Failure.unknownVersion }
        guard characters >= minimumPayloadCharacters, characters <= maximumPayloadCharacters else {
            throw Failure.payloadLength
        }
        // Foundation's decoder accepts some non-canonical forms; the payload
        // must be exactly the base64 of the bytes it decodes to.
        guard let decoded = Data(base64Encoded: payload), LinkText.same(decoded.base64EncodedString(), payload) else {
            throw Failure.invalidBase64
        }
        let data = Array(decoded)
        guard data.count >= minimumDataBytes, data.count <= maximumDataBytes else { throw Failure.dataLength }
        guard data[0] == version else { throw Failure.unknownVersion }
        let nonce = Array(data[1..<33])
        let ciphertext = Array(data[33..<data.count - 32])
        let mac = Array(data[(data.count - 32)...])
        let keys = try messageKeys(conversationKey: key.bytes, nonce: nonce)
        guard LinkDigest.hmacSHA256Matches(key: keys.hmacKey, nonce + ciphertext, mac: mac) else {
            throw Failure.invalidMAC
        }
        let padded = ChaCha20.applyKeyStream(key: keys.chachaKey, nonce: keys.chachaNonce, ciphertext)
        let plaintext = try unpad(padded)
        let text = String(decoding: plaintext, as: UTF8.self)
        guard Array(text.utf8) == plaintext else { throw Failure.invalidUTF8 }
        return text
    }
}
