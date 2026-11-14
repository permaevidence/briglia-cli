/// NIP-42: the signed answer to a relay's `["AUTH", <challenge>]`.
/// Kind 22242 is never published or stored; it only proves to that relay,
/// on that connection, that the client holds the key.
public enum RelayAuth {
    public static let kind = 22242
    public static let maximumChallengeBytes = 512
    public static let maximumRelayURLBytes = 512
    /// How far `created_at` may be from the verifier's clock (NIP-42: ~10 minutes).
    public static let toleranceSeconds: Int64 = 600

    public enum Failure: Error, Equatable, Sendable {
        case challenge
        case relayURL
        case wrongKind
        case missingTag(String)
        /// A tag that is repeated or has no value.
        case malformedTag(String)
        case challengeMismatch
        case relayMismatch
        case stale
        case invalid(NostrFailure)
    }

    /// The event a client returns in `["AUTH", <event>]`.
    public static func response(
        challenge: String, relayURL: String, secret: LinkSecretKey, now: Int64,
        entropy: inout some LinkEntropySource
    ) throws -> NostrEvent {
        guard !challenge.isEmpty, challenge.utf8.count <= maximumChallengeBytes else { throw Failure.challenge }
        guard canonicalRelay(relayURL) != nil else { throw Failure.relayURL }
        return try NostrEvent.signed(
            kind: kind, tags: [["relay", relayURL], ["challenge", challenge]], content: "", createdAt: now,
            secret: secret, entropy: &entropy)
    }

    /// What a relay checks (used by the fake relay and the tests): kind,
    /// time, the challenge it issued, its own address, id and signature.
    /// Returns the authenticated key.
    public static func verify(
        _ event: NostrEvent, challenge: String, relayURL: String, now: Int64
    ) throws -> LinkPublicKey {
        guard event.kind == kind else { throw Failure.wrongKind }
        let signer: LinkPublicKey
        do {
            signer = try event.verify()
        } catch let failure as NostrFailure {
            throw Failure.invalid(failure)
        }
        // Exactly one of each, with a value: a second `challenge` or `relay`
        // tag is refused, never passed over.
        func single(_ name: String) throws -> String {
            switch LinkText.singleValue(event.tags, named: name) {
            case .one(let value): return value
            case .absent: throw Failure.missingTag(name)
            case .malformed: throw Failure.malformedTag(name)
            }
        }
        let claimedChallenge = try single("challenge")
        let claimedRelay = try single("relay")
        guard LinkText.same(claimedChallenge, challenge) else { throw Failure.challengeMismatch }
        guard let mine = canonicalRelay(relayURL), let theirs = canonicalRelay(claimedRelay), LinkText.same(mine, theirs) else {
            throw Failure.relayMismatch
        }
        // No overflow whatever clock value the caller passes.
        let (difference, overflow) = event.createdAt.subtractingReportingOverflow(now)
        guard !overflow, difference.magnitude <= UInt64(toleranceSeconds) else { throw Failure.stale }
        return signer
    }

    /// The canonical text of a relay address, or nil when the text is not
    /// one. This is a **restricted address profile, not a URL parser**: it
    /// accepts what a relay address of this protocol looks like and refuses
    /// everything else.
    ///
    /// - `ws://` or `wss://`, in any case;
    /// - a host that is a DNS name or an IPv4 address: labels of letters,
    ///   digits and hyphens separated by dots, no empty label, no label that
    ///   starts or ends with a hyphen, at most 253 bytes. Lower-cased. No
    ///   bracketed IPv6 literal, no user information;
    /// - an optional port: 1 to 5 digits, 1...65,535. A port that cannot be
    ///   read makes the address invalid; it is never taken for the default;
    /// - an optional path and query in RFC 3986 syntax: unreserved
    ///   characters, sub-delimiters, `:`, `@`, `/`, `?`, and `%` only before
    ///   two hex digits. Kept as given (an absent path is `/`). No fragment.
    ///
    /// Parsed on bytes, not with Foundation's URL types, which read odd
    /// ports differently and differ between the two platforms.
    static func canonicalRelay(_ text: String) -> String? {
        RelayAddress(text)?.canonical
    }
}

/// A relay address in the profile of `RelayAuth.canonicalRelay`, taken
/// apart: what the host's transport needs to open the connection (the
/// scheme, the host name it dials and verifies, the port, the path and
/// query of the upgrade request). There is one parser for the address a
/// NIP-42 answer names and the address a socket is opened to.
public struct RelayAddress: Sendable, Equatable {
    /// `wss://` (true) or `ws://`.
    public let secure: Bool
    /// Lower-cased: a DNS name or an IPv4 address.
    public let host: String
    public let port: Int
    /// The path and query, starting with `/`.
    public let resource: String
    /// `scheme://host:port/path`, the form two addresses are compared in.
    public let canonical: String

    public static func == (one: RelayAddress, other: RelayAddress) -> Bool {
        LinkText.same(one.canonical, other.canonical)
    }

    public init?(_ text: String) {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= RelayAuth.maximumRelayURLBytes else { return nil }
        func lowered(_ byte: UInt8) -> UInt8 { (0x41...0x5a).contains(byte) ? byte + 0x20 : byte }
        func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
        func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7a).contains(lowered(byte)) }
        func isHexDigit(_ byte: UInt8) -> Bool { isDigit(byte) || (0x61...0x66).contains(lowered(byte)) }
        let start = bytes.prefix(6).map(lowered)
        let secure: Bool
        if start.starts(with: Array("wss://".utf8)) {
            secure = true
        } else if start.starts(with: Array("ws://".utf8)) {
            secure = false
        } else {
            return nil
        }
        let rest = Array(bytes.dropFirst(secure ? 6 : 5))
        let authorityLength = rest.firstIndex(where: { $0 == 0x2f || $0 == 0x3f }) ?? rest.count
        let authority = Array(rest[..<authorityLength])
        var host = authority
        var portText: [UInt8]?
        if let colon = authority.lastIndex(of: 0x3a) {
            host = Array(authority[..<colon])
            portText = Array(authority[(colon + 1)...])
        }
        // Letters, digits, hyphen and dot only: this is also what refuses
        // user information (`@`), a second colon and a bracketed literal.
        guard !host.isEmpty, host.count <= 253,
              host.allSatisfy({ isDigit($0) || isLetter($0) || $0 == 0x2d || $0 == 0x2e }) else { return nil }
        for label in host.split(separator: 0x2e, omittingEmptySubsequences: false) {
            guard !label.isEmpty, label.count <= 63, label.first != 0x2d, label.last != 0x2d else { return nil }
        }
        var port = secure ? 443 : 80
        if let portText {
            guard !portText.isEmpty, portText.count <= 5, portText.allSatisfy(isDigit),
                  let value = Int(String(decoding: portText, as: UTF8.self)), value >= 1, value <= 65_535 else { return nil }
            port = value
        }
        var tail = Array(rest[authorityLength...])
        // unreserved, sub-delims, ":", "@", "/", "?"; "%" only as %HH.
        let allowed = Array("-._~!$&'()*+,;=:@/?".utf8)
        var index = 0
        while index < tail.count {
            let byte = tail[index]
            if byte == 0x25 {
                guard index + 2 < tail.count, isHexDigit(tail[index + 1]), isHexDigit(tail[index + 2]) else { return nil }
                index += 3
            } else {
                guard isDigit(byte) || isLetter(byte) || allowed.contains(byte) else { return nil }
                index += 1
            }
        }
        if tail.first != 0x2f { tail.insert(0x2f, at: 0) }
        let canonical = Array((secure ? "wss://" : "ws://").utf8) + host.map(lowered) + Array(":\(port)".utf8) + tail
        self.secure = secure
        self.host = String(decoding: host.map(lowered), as: UTF8.self)
        self.port = port
        self.resource = String(decoding: tail, as: UTF8.self)
        self.canonical = String(decoding: canonical, as: UTF8.self)
    }
}

/// NIP-09: a request to delete events. A relay honours it for events by the
/// same key, and for gift wraps whose `p` tag is the signer (NIP-59), which
/// is how a recipient removes a wrap it has stored.
public enum Deletion {
    public static let kind = 5
    public static let maximumEvents = 100

    public enum Failure: Error, Equatable, Sendable {
        case noEvents
        case tooManyEvents
        case eventID
    }

    public static func request(
        eventIDs: [String], ofKind deletedKind: Int, secret: LinkSecretKey, now: Int64,
        entropy: inout some LinkEntropySource
    ) throws -> NostrEvent {
        guard !eventIDs.isEmpty else { throw Failure.noEvents }
        guard eventIDs.count <= maximumEvents else { throw Failure.tooManyEvents }
        guard eventIDs.allSatisfy({ LinkHex.isLowerHex($0, count: 64) }) else { throw Failure.eventID }
        let tags = eventIDs.map { ["e", $0] } + [["k", String(deletedKind)]]
        return try NostrEvent.signed(
            kind: kind, tags: tags, content: "", createdAt: now, secret: secret, entropy: &entropy)
    }
}
