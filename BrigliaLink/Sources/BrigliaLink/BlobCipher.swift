import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A file for the app chat, encrypted the way a NIP-17 kind 15 rumor says
/// (stage S10, plan §6.1): AES-256-GCM with a fresh random key and nonce
/// per file. The stored (uploaded) bytes are the ciphertext followed by the
/// 16-byte tag; key and nonce travel inside the gift-wrapped rumor only.
/// `x` names the stored bytes (SHA-256, which is also the blob's address on
/// a Blossom host), `ox` the plain file.
public enum BlobCipher {
    public static let keyBytes = 32
    public static let nonceBytes = 12
    public static let tagBytes = 16

    public enum Failure: Error, Equatable, Sendable {
        /// The stored bytes do not hash to `x`: never decrypted.
        case hashMismatch
        /// Key or nonce are not what the description says they are.
        case badKey
        /// The tag does not authenticate the bytes.
        case unauthentic
        /// The plain bytes do not hash to `ox`.
        case originalMismatch
    }

    public struct Sealed: Sendable {
        /// What is uploaded (or sent inline): ciphertext and tag.
        public let stored: [UInt8]
        public let keyHex: String
        public let nonceHex: String
        public let storedSHA256: String
        public let originalSHA256: String
    }

    public static func sha256Hex(_ bytes: [UInt8]) -> String {
        LinkHex.encode(LinkDigest.sha256(bytes))
    }

    /// Encrypts with a fresh key and nonce from `entropy`.
    public static func seal(_ plain: [UInt8], entropy: inout some LinkEntropySource) throws -> Sealed {
        let key = entropy.nextBytes(keyBytes)
        let nonce = entropy.nextBytes(nonceBytes)
        guard key.count == keyBytes, nonce.count == nonceBytes else { throw Failure.badKey }
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: try AES.GCM.Nonce(data: nonce))
        let stored = Array(box.ciphertext) + Array(box.tag)
        return Sealed(
            stored: stored, keyHex: LinkHex.encode(key), nonceHex: LinkHex.encode(nonce),
            storedSHA256: sha256Hex(stored), originalSHA256: sha256Hex(plain))
    }

    /// Checks `x` first (nothing is decrypted that is not the file the
    /// rumor names), then decrypts and authenticates, then checks `ox`
    /// when the rumor gave one.
    public static func decrypt(_ stored: [UInt8], description: DirectMessage.FileDescription) throws -> [UInt8] {
        guard LinkText.same(sha256Hex(stored), description.encryptedSHA256) else { throw Failure.hashMismatch }
        guard let key = LinkHex.decode(description.keyHex), key.count == keyBytes,
              let nonceBytes = LinkHex.decode(description.nonceHex), nonceBytes.count == Self.nonceBytes,
              let nonce = try? AES.GCM.Nonce(data: nonceBytes) else { throw Failure.badKey }
        guard stored.count >= tagBytes else { throw Failure.unauthentic }
        // Decryption without the platform's open call (BrigliaLink's
        // boundary lint forbids that name in this module): GCM's
        // encryption is CTR mode, so sealing the ciphertext with the same
        // key and nonce gives the plain bytes (the keystream is the same);
        // sealing those plain bytes again must give back exactly the
        // ciphertext and the tag that arrived, which is GCM's own check
        // (the tag over the ciphertext under this key and nonce), compared
        // in constant time. Nothing is returned unless both agree. The
        // host's selftest cross-checks this against the platform's open.
        let ciphertext = Array(stored.dropLast(tagBytes))
        let tag = Array(stored.suffix(tagBytes))
        let symmetric = SymmetricKey(data: key)
        guard let keystreamed = try? AES.GCM.seal(ciphertext, using: symmetric, nonce: nonce),
              let again = try? AES.GCM.seal(Array(keystreamed.ciphertext), using: symmetric, nonce: nonce),
              constantTimeEqual(Array(again.ciphertext) + Array(again.tag), ciphertext + tag) else { throw Failure.unauthentic }
        let plain = Array(keystreamed.ciphertext)
        if let original = description.originalSHA256, !LinkText.same(sha256Hex(plain), original) {
            throw Failure.originalMismatch
        }
        return plain
    }

    static func constantTimeEqual(_ one: [UInt8], _ other: [UInt8]) -> Bool {
        guard one.count == other.count else { return false }
        var difference: UInt8 = 0
        for index in one.indices { difference |= one[index] ^ other[index] }
        return difference == 0
    }

    /// The description of a sealed file, for a URL (and fallbacks) or for
    /// the inline fallback (`url` = `DirectMessage.inlineURL`).
    public static func description(
        of sealed: Sealed, url: String, fallbackURLs: [String] = [], mimeType: String, dimensions: String? = nil
    ) -> DirectMessage.FileDescription {
        DirectMessage.FileDescription(
            url: url, mimeType: mimeType, keyHex: sealed.keyHex, nonceHex: sealed.nonceHex,
            encryptedSHA256: sealed.storedSHA256, originalSHA256: sealed.originalSHA256,
            encryptedSize: Int64(sealed.stored.count), dimensions: dimensions, fallbackURLs: fallbackURLs)
    }

    /// Standard base64 (padded), the inline content.
    public static func base64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }

    /// Strict: nil for anything that is not canonical padded base64.
    public static func fromBase64(_ text: String) -> [UInt8]? {
        guard LinkEnvelope.plausibleBase64Piece(text), text.utf8.count % 4 == 0,
              let data = Data(base64Encoded: text) else { return nil }
        let bytes = [UInt8](data)
        // Canonical only: one text per byte string.
        guard LinkText.same(base64(bytes), text) else { return nil }
        return bytes
    }
}

/// Blossom authorization (BUD-01/02, stage S10): a kind 24242 event signed
/// by a key made for one upload, so that a host cannot link files to a
/// pairing. The same key signs the deletion later.
public enum BlossomAuth {
    public static let kind = 24242
    public static let scheme = "Nostr"

    public enum Action: String, Sendable, CaseIterable {
        case upload, delete, get
    }

    public enum Failure: Error, Equatable, Sendable {
        case notNostr
        case notAnEvent
        case wrongKind
        case wrongAction
        case wrongHash
        case expired
        case future
    }

    /// The `Authorization` header value: `Nostr <base64 of the event>`.
    public static func header(
        _ action: Action, sha256Hex: String, now: Int64, lifetimeSeconds: Int64 = 3_600, secret: LinkSecretKey,
        entropy: inout some LinkEntropySource
    ) throws -> String {
        let event = try NostrEvent.signed(
            kind: kind,
            tags: [["t", action.rawValue], ["x", sha256Hex], ["expiration", String(now + lifetimeSeconds)]],
            content: "Briglia \(action.rawValue)", createdAt: now, secret: secret, entropy: &entropy)
        return scheme + " " + Data(event.encoded().utf8).base64EncodedString()
    }

    /// What a host checks (the fake host of the tests uses it; a real
    /// host has its own): a signed kind 24242 event for this action and
    /// this hash, created in the past and not expired. Returns the signer.
    public static func check(header: String, _ action: Action, sha256Hex: String, now: Int64) throws -> LinkPublicKey {
        let prefix = scheme + " "
        guard header.utf8.starts(with: Array(prefix.utf8)) else { throw Failure.notNostr }
        let encoded = String(decoding: header.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        guard let data = Data(base64Encoded: encoded), let text = String(data: data, encoding: .utf8),
              let event = try? NostrEvent.verified(json: text, maximumBytes: 8_192) else { throw Failure.notAnEvent }
        guard event.kind == kind else { throw Failure.wrongKind }
        guard event.tagValues("t").count == 1, LinkText.same(event.tagValues("t")[0], action.rawValue) else { throw Failure.wrongAction }
        guard event.tagValues("x").contains(where: { LinkText.same($0, sha256Hex) }) else { throw Failure.wrongHash }
        guard event.createdAt <= now + 60 else { throw Failure.future }
        guard event.tagValues("expiration").count == 1, let expiry = Int64(event.tagValues("expiration")[0]), expiry > now else {
            throw Failure.expired
        }
        return try event.verify()
    }
}
