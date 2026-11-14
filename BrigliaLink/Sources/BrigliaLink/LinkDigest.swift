import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// SHA-256, HMAC-SHA256 and HKDF (RFC 5869) over byte arrays. The hash and
/// the MAC are CryptoKit's (swift-crypto on Linux); HKDF-expand is the few
/// lines of the RFC on top of that MAC, checked by the NIP-44 vectors.
enum LinkDigest {
    static func sha256(_ bytes: [UInt8]) -> [UInt8] {
        Array(SHA256.hash(data: bytes))
    }

    static func hmacSHA256(key: [UInt8], _ message: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    /// Constant-time comparison of a received MAC (CryptoKit's own check).
    static func hmacSHA256Matches(key: [UInt8], _ message: [UInt8], mac: [UInt8]) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: SymmetricKey(data: key))
    }

    /// HKDF-extract: `HMAC(salt, input key material)`.
    static func hkdfExtract(salt: [UInt8], inputKey: [UInt8]) -> [UInt8] {
        hmacSHA256(key: salt, inputKey)
    }

    /// HKDF-expand. `length` at most 255 blocks, as the RFC requires.
    static func hkdfExpand(pseudoRandomKey: [UInt8], info: [UInt8], length: Int) -> [UInt8] {
        precondition(length >= 0 && length <= 255 * 32, "HKDF-expand length out of range")
        var out: [UInt8] = []
        var previous: [UInt8] = []
        var index: UInt8 = 1
        while out.count < length {
            previous = hmacSHA256(key: pseudoRandomKey, previous + info + [index])
            out.append(contentsOf: previous)
            index &+= 1
        }
        return Array(out.prefix(length))
    }
}
