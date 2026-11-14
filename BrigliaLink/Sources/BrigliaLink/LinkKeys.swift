import Foundation
import P256K

/// What can go wrong with a key or a signature. No case carries key bytes.
public enum LinkKeyFailure: Error, Equatable, Sendable {
    /// Not 32 bytes, zero, or not below the curve order.
    case invalidSecretKey
    /// Not 32 bytes of lower-case hex, or not the x coordinate of a curve point.
    case invalidPublicKey
    /// A signature or auxiliary value of the wrong length.
    case invalidLength
}

/// A secp256k1 public key in BIP-340 form: the 32-byte x coordinate.
/// It exists only for a coordinate that is on the curve.
public struct LinkPublicKey: Sendable, Hashable, CustomStringConvertible {
    public let hex: String
    let coordinate: [UInt8]

    public init(hex: String) throws {
        guard let bytes = LinkHex.decode(hex) else { throw LinkKeyFailure.invalidPublicKey }
        try self.init(coordinate: bytes)
    }

    init(coordinate: [UInt8]) throws {
        guard coordinate.count == 32 else { throw LinkKeyFailure.invalidPublicKey }
        do {
            _ = try P256K.Schnorr.XonlyKey(dataRepresentation: coordinate)
        } catch {
            throw LinkKeyFailure.invalidPublicKey
        }
        self.coordinate = coordinate
        self.hex = LinkHex.encode(coordinate)
    }

    public var description: String { hex }

    /// BIP-340 verification of `signature` (64 bytes) over `message` (the
    /// 32-byte event id in this protocol; the vectors also use other lengths).
    func verifies(signature: [UInt8], message: [UInt8]) -> Bool {
        guard signature.count == 64,
              let key = try? P256K.Schnorr.XonlyKey(dataRepresentation: coordinate),
              let parsed = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: signature) else { return false }
        return key.isValid(parsed, for: message)
    }
}

/// A secp256k1 secret key: a scalar in `1...n-1`. The host keeps it in its
/// secret store; BrigliaLink only computes with it. Its text form never
/// shows the scalar.
public struct LinkSecretKey: Sendable, CustomStringConvertible {
    private let scalar: [UInt8]
    public let publicKey: LinkPublicKey

    public init(bytes: [UInt8]) throws {
        guard bytes.count == 32 else { throw LinkKeyFailure.invalidSecretKey }
        let coordinate: [UInt8]
        do {
            coordinate = Array(try P256K.Schnorr.PrivateKey(dataRepresentation: bytes).xonly.dataRepresentation)
        } catch {
            throw LinkKeyFailure.invalidSecretKey
        }
        self.scalar = bytes
        do {
            self.publicKey = try LinkPublicKey(coordinate: coordinate)
        } catch {
            throw LinkKeyFailure.invalidSecretKey
        }
    }

    public init(hex: String) throws {
        guard let bytes = LinkHex.decode(hex) else { throw LinkKeyFailure.invalidSecretKey }
        try self.init(bytes: bytes)
    }

    /// A fresh random key. A draw outside `1...n-1` (probability below
    /// 2^-127) is drawn again, never reduced or patched.
    public static func generate(entropy: inout some LinkEntropySource) -> LinkSecretKey {
        while true {
            if let key = try? LinkSecretKey(bytes: entropy.nextBytes(32)) { return key }
        }
    }

    /// The scalar, for the host's secret store only.
    public func secretBytes() -> [UInt8] { scalar }

    public var description: String { "LinkSecretKey(\(publicKey.hex.prefix(8))…)" }

    /// BIP-340 signature over `message` with 32 bytes of auxiliary randomness.
    /// The library verifies its own signature before returning it.
    func signature(over message: [UInt8], auxiliary: [UInt8]) throws -> [UInt8] {
        guard auxiliary.count == 32 else { throw LinkKeyFailure.invalidLength }
        do {
            let key = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar)
            let signature = try key.signature(customMessage: message, auxiliaryRand: auxiliary)
            return Array(signature.dataRepresentation)
        } catch {
            throw LinkKeyFailure.invalidSecretKey
        }
    }

    /// The unhashed x coordinate of `scalar · peer` (NIP-44's `shared_x`).
    /// The peer's point is the even-y point of its x coordinate (BIP-340
    /// `lift_x`); the x coordinate of the product does not depend on that
    /// choice.
    func sharedCoordinate(with peer: LinkPublicKey) throws -> [UInt8] {
        do {
            let secret = try P256K.KeyAgreement.PrivateKey(dataRepresentation: scalar)
            let point = try P256K.KeyAgreement.PublicKey(dataRepresentation: [0x02] + peer.coordinate, format: .compressed)
            let shared = secret.sharedSecretFromKeyAgreement(with: point, format: .compressed)
            let bytes = shared.withUnsafeBytes { Array($0) }
            guard bytes.count == 33 else { throw LinkKeyFailure.invalidPublicKey }
            return Array(bytes.dropFirst())
        } catch {
            throw LinkKeyFailure.invalidPublicKey
        }
    }
}
