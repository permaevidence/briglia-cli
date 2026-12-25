/// Relay addresses a pairing code may name by index (plan §5.1). The table
/// is append-only: an index, once given, means that address for ever. The
/// first `defaultCount` are the proposed default set (plan §4.5; the final
/// choice follows the relay soak test), the rest the reserve.
public enum LinkRelays {
    public static let known = [
        "wss://relay.primal.net", "wss://relay.snort.social", "wss://nostr.oxtr.dev", "wss://relay.ditto.pub",
        "wss://relay.coinos.io", "wss://purplerelay.com", "wss://relay.nos.social", "wss://auth.nostr1.com",
    ]
    public static let defaultCount = 4
    public static var defaults: [String] { Array(known.prefix(defaultCount)) }
    public static let maximumSet = 8
}

/// What the QR code on the computer says (plan §5.1):
///
///     briglia://pair?v=1&a=<key>&r=<relays>&s=<secret>&n=<name>&e=<expiry>
///
/// `a` is the assistant's public key and `s` the one-time pairing secret,
/// both base64url; `r` lists relays separated by commas, a known relay as
/// its index and any other spelled out; `n` is the assistant's name; `e` is
/// when the secret stops working (seconds). The six parameters appear once
/// each, in this order; `r` and `n` are percent-encoded in one canonical
/// way (upper-case hex, only where needed). Anything else is refused.
public struct PairingOffer: Sendable {
    public static let scheme = "briglia://pair?"
    /// What a version-10 QR code holds in byte mode at level M.
    public static let maximumPayloadBytes = 213
    public static let secretBytes = 16
    public static let maximumNameBytes = 48
    /// How long a pairing secret works (plan §5.1).
    public static let lifetimeSeconds: Int64 = 600

    public enum Failure: Error, Equatable, Sendable {
        case tooLong
        case scheme
        /// A parameter is absent, repeated, out of order or malformed;
        /// named by this module.
        case parameter(String)
        /// A version this build does not speak.
        case version
    }

    public let assistant: LinkPublicKey
    /// The relay addresses, in canonical form.
    public let relays: [String]
    public let secret: [UInt8]
    public let name: String
    public let expiresAt: Int64

    public init(assistant: LinkPublicKey, relays: [String], secret: [UInt8], name: String, expiresAt: Int64) throws {
        guard secret.count == PairingOffer.secretBytes else { throw Failure.parameter("s") }
        guard name.utf8.count <= PairingOffer.maximumNameBytes else { throw Failure.parameter("n") }
        guard expiresAt >= 0, expiresAt <= EventBody.maximumTimestamp else { throw Failure.parameter("e") }
        guard !relays.isEmpty, relays.count <= LinkRelays.maximumSet else { throw Failure.parameter("r") }
        var canonical: [String] = []
        for relay in relays {
            guard let address = RelayAuth.canonicalRelay(relay), !LinkText.list(canonical, has: address) else {
                throw Failure.parameter("r")
            }
            canonical.append(address)
        }
        self.assistant = assistant
        self.relays = canonical
        self.secret = secret
        self.name = name
        self.expiresAt = expiresAt
    }

    /// The text of the QR code.
    public func payload() throws -> String {
        let known = LinkRelays.known.compactMap { RelayAuth.canonicalRelay($0) }
        let relayItems = relays.map { relay -> String in
            if let index = known.firstIndex(where: { LinkText.same($0, relay) }) { return String(index) }
            return PairingOffer.percentEncoded(relay)
        }
        let text = PairingOffer.scheme + "v=1&a=" + LinkBase64URL.encode(assistant.coordinate) + "&r="
            + relayItems.joined(separator: ",") + "&s=" + LinkBase64URL.encode(secret) + "&n="
            + PairingOffer.percentEncoded(name) + "&e=" + String(expiresAt)
        guard text.utf8.count <= PairingOffer.maximumPayloadBytes else { throw Failure.tooLong }
        return text
    }

    /// Reads what the phone scanned.
    public init(payload: String) throws {
        let bytes = Array(payload.utf8)
        guard bytes.count <= PairingOffer.maximumPayloadBytes else { throw Failure.tooLong }
        guard bytes.starts(with: Array(PairingOffer.scheme.utf8)) else { throw Failure.scheme }
        let query = Array(bytes.dropFirst(PairingOffer.scheme.utf8.count))
        let parameters = query.split(separator: 0x26, omittingEmptySubsequences: false).map { Array($0) }
        let names = ["v", "a", "r", "s", "n", "e"]
        guard parameters.count == names.count else { throw Failure.parameter("count") }
        var values: [String] = []
        for (parameter, name) in zip(parameters, names) {
            let prefix = Array((name + "=").utf8)
            guard parameter.starts(with: prefix) else { throw Failure.parameter(name) }
            values.append(String(decoding: parameter.dropFirst(prefix.count), as: UTF8.self))
        }
        guard LinkText.same(values[0], "1") else { throw Failure.version }
        guard let coordinate = LinkBase64URL.decode(values[1]), let assistant = try? LinkPublicKey(coordinate: coordinate) else {
            throw Failure.parameter("a")
        }
        var relays: [String] = []
        for item in values[2].split(separator: ",", omittingEmptySubsequences: false).map({ String($0) }) {
            if let index = LinkText.decimal(item, 0, Int64(LinkRelays.known.count - 1)) {
                relays.append(LinkRelays.known[Int(index)])
            } else if let address = PairingOffer.percentDecoded(item) {
                relays.append(address)
            } else {
                throw Failure.parameter("r")
            }
        }
        guard let secret = LinkBase64URL.decode(values[3]) else { throw Failure.parameter("s") }
        guard let name = PairingOffer.percentDecoded(values[4]) else { throw Failure.parameter("n") }
        guard let expiresAt = LinkText.decimal(values[5], 0, EventBody.maximumTimestamp) else { throw Failure.parameter("e") }
        try self.init(assistant: assistant, relays: relays, secret: secret, name: name, expiresAt: expiresAt)
        // One spelling per offer: a known relay by its index, a canonical address.
        guard LinkText.same(try self.payload(), payload) else { throw Failure.parameter("canonical") }
    }

    private static let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

    private static func unreserved(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
            || byte == 0x2d || byte == 0x2e || byte == 0x5f || byte == 0x7e
    }

    static func percentEncoded(_ text: String) -> String {
        var out: [UInt8] = []
        for byte in text.utf8 {
            if unreserved(byte) {
                out.append(byte)
            } else {
                out.append(contentsOf: [0x25, hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0f)]])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Nil unless `text` is exactly what `percentEncoded` produces for some
    /// valid UTF-8 text.
    static func percentDecoded(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x25 {
                guard index + 2 < bytes.count, let high = hexDigits.firstIndex(of: bytes[index + 1]),
                      let low = hexDigits.firstIndex(of: bytes[index + 2]) else { return nil }
                out.append(UInt8(high << 4 | low))
                index += 3
            } else {
                guard unreserved(byte) else { return nil }
                out.append(byte)
                index += 1
            }
        }
        let decoded = String(decoding: out, as: UTF8.self)
        guard Array(decoded.utf8) == out, LinkText.same(percentEncoded(decoded), text) else { return nil }
        return decoded
    }
}

/// The open pairing secret as the assistant keeps it: its SHA-256, never
/// the secret (plan §5.5). 128 random bits, valid ten minutes, single use,
/// with a small number of wrong tries.
public struct PendingPairing: Sendable, Equatable {
    public static let maximumAttempts = 5

    public let digest: String
    public let expiresAt: Int64
    public var attemptsLeft: Int
    public let association: LinkAssociation?

    init(digest: String, expiresAt: Int64, attemptsLeft: Int, association: LinkAssociation? = nil) {
        self.digest = digest
        self.expiresAt = expiresAt
        self.attemptsLeft = attemptsLeft
        self.association = association
    }

    public enum Verdict: Sendable, Equatable {
        case match
        case wrong
        case expired
        case exhausted
    }

    /// A new secret and its record.
    public static func issue(now: LinkTime, entropy: inout some LinkEntropySource) -> (secret: [UInt8], pending: PendingPairing) {
        issue(for: nil, now: now, entropy: &entropy)
    }

    static func issue(for association: LinkAssociation?, now: LinkTime, entropy: inout some LinkEntropySource)
        -> (secret: [UInt8], pending: PendingPairing) {
        let secret = entropy.nextBytes(PairingOffer.secretBytes)
        let pending = PendingPairing(
            digest: LinkHex.encode(LinkDigest.sha256(secret)), expiresAt: now.seconds + PairingOffer.lifetimeSeconds,
            attemptsLeft: maximumAttempts, association: association)
        return (secret, pending)
    }

    public func isOpen(now: LinkTime) -> Bool {
        attemptsLeft > 0 && now.seconds < expiresAt
            && (association == nil || expiresAt <= now.seconds + PairingOffer.lifetimeSeconds)
    }

    /// Checks a candidate. The comparison is of two SHA-256 values and
    /// looks at every byte, so its time says nothing about the secret. A
    /// wrong try is counted by the caller, which stores the record.
    public func verdict(on candidate: [UInt8], now: LinkTime) -> Verdict {
        guard now.seconds < expiresAt else { return .expired }
        guard attemptsLeft > 0 else { return .exhausted }
        let mine = LinkHex.decode(digest) ?? []
        let theirs = LinkDigest.sha256(candidate)
        guard mine.count == theirs.count else { return .wrong }
        var difference: UInt8 = 0
        for (one, other) in zip(mine, theirs) { difference |= one ^ other }
        return difference == 0 && candidate.count == PairingOffer.secretBytes ? .match : .wrong
    }
}
