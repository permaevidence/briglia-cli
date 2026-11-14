import Foundation
import P256K
#if canImport(CryptoKit)
import CryptoKit
private typealias LinkSHA256 = CryptoKit.SHA256
#else
import Crypto
private typealias LinkSHA256 = Crypto.SHA256
#endif

/// Stage S0 (build proof): proves that secp256k1 (BIP-340 Schnorr and ECDH)
/// and the hash primitives BrigliaLink needs link and run on this platform.
/// Uses published vectors only; the keys below are the public test keys
/// 1, 2 and 3, not secrets.
public enum BrigliaLinkBuildProbe {
    public struct Check: Sendable {
        public let name: String
        public let ok: Bool
    }

    static func bytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return out
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func scalar(_ value: UInt8) -> [UInt8] {
        [UInt8](repeating: 0, count: 31) + [value]
    }

    public static func run() -> [Check] {
        var checks: [Check] = []
        // BIP-340 test vector 0.
        let zero32 = [UInt8](repeating: 0, count: 32)
        let expectedPublic = "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9"
        let expectedSignature = "e907831f80848d1069a5371b402410364bdf1c5f8307b0084c55f1ce2dca8215"
            + "25f66a4a85ea8b71e482a74f382d2ce5ebeee8fdb2172f477df4900d310536c0"
        do {
            let key = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar(3))
            checks.append(Check(name: "bip340 public key", ok: hex(key.xonly.dataRepresentation) == expectedPublic))
            let signature = try key.signature(message: zero32, auxiliaryRand: zero32)
            checks.append(Check(name: "bip340 signature", ok: hex(signature.dataRepresentation) == expectedSignature))
            checks.append(Check(name: "bip340 verify", ok: key.xonly.isValid(signature, for: zero32)))
            var tampered = [UInt8](signature.dataRepresentation)
            tampered[0] ^= 0x01
            let bad = try P256K.Schnorr.SchnorrSignature(dataRepresentation: tampered)
            checks.append(Check(name: "bip340 rejects a tampered signature", ok: !key.xonly.isValid(bad, for: zero32)))
        } catch {
            checks.append(Check(name: "bip340 (threw \(type(of: error)))", ok: false))
        }
        // NIP-44 v2 conversation key for the secret keys 1 and 2 (published
        // vector): HKDF-extract(salt "nip44-v2", x coordinate of the ECDH point).
        let expectedConversationKey = "c41c775356fd92eadc63ff5a0dc1da211b268cbea22316767095b2871ea1412d"
        do {
            func sharedX(_ mine: UInt8, _ theirs: UInt8) throws -> [UInt8] {
                let secret = try P256K.KeyAgreement.PrivateKey(dataRepresentation: scalar(mine))
                let other = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar(theirs))
                let peer = try P256K.KeyAgreement.PublicKey(dataRepresentation: [0x02] + Array(other.xonly.dataRepresentation), format: .compressed)
                let point = secret.sharedSecretFromKeyAgreement(with: peer, format: .compressed)
                return Array(point.withUnsafeBytes { Array($0) }.dropFirst())
            }
            let ab = try sharedX(1, 2)
            let ba = try sharedX(2, 1)
            checks.append(Check(name: "ecdh is symmetric", ok: ab == ba && ab.count == 32))
            let mac = HMAC<LinkSHA256>.authenticationCode(for: Data(ab), using: SymmetricKey(data: Data("nip44-v2".utf8)))
            checks.append(Check(name: "nip44 conversation key", ok: hex(Array(mac)) == expectedConversationKey))
        } catch {
            checks.append(Check(name: "ecdh (threw \(type(of: error)))", ok: false))
        }
        return checks
    }
}
