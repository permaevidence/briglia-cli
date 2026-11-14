import Foundation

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
        guard let claimedChallenge = event.tagValues("challenge").first else { throw Failure.missingTag("challenge") }
        guard let claimedRelay = event.tagValues("relay").first else { throw Failure.missingTag("relay") }
        guard LinkText.same(claimedChallenge, challenge) else { throw Failure.challengeMismatch }
        guard let mine = canonicalRelay(relayURL), let theirs = canonicalRelay(claimedRelay), LinkText.same(mine, theirs) else {
            throw Failure.relayMismatch
        }
        // No overflow whatever clock value the caller passes.
        let (difference, overflow) = event.createdAt.subtractingReportingOverflow(now)
        guard !overflow, difference.magnitude <= UInt64(toleranceSeconds) else { throw Failure.stale }
        return signer
    }

    /// Scheme, host and port in one canonical text, with the path: `ws` or
    /// `wss` only, host lower-cased, the default port filled in, an empty
    /// path read as `/`. Nil for anything that is not a relay address.
    static func canonicalRelay(_ text: String) -> String? {
        guard !text.isEmpty, text.utf8.count <= maximumRelayURLBytes,
              let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), LinkText.same(scheme, "ws") || LinkText.same(scheme, "wss"),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil else { return nil }
        let port = components.port ?? (LinkText.same(scheme, "wss") ? 443 : 80)
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let query = components.percentEncodedQuery.map { "?" + $0 } ?? ""
        return "\(scheme)://\(host):\(port)\(path)\(query)"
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
