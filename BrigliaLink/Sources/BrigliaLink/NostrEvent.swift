/// Why an event, a seal or a rumor was refused. No case carries content.
public enum NostrFailure: Error, Equatable, Sendable {
    /// Not JSON this module reads (see `LinkJSON`), with the reason.
    case json(LinkJSON.Failure)
    case notAnObject
    /// A required member is absent.
    case missing(String)
    /// A member has the wrong type or shape (bad hex, kind out of range, …).
    case shape(String)
    /// A member this protocol does not define.
    case unexpected(String)
    case idMismatch
    case invalidPublicKey
    case invalidSignature
}

/// The fields every Nostr event has, signed or not. One place for the id
/// preimage and the member checks.
struct EventBody: Sendable {
    let pubkey: String
    let createdAt: Int64
    let kind: Int
    let tags: [[String]]
    let content: String

    static let maximumKind = 65_535
    /// 2^53 - 1: every JSON implementation carries it exactly.
    static let maximumTimestamp: Int64 = 9_007_199_254_740_991

    /// `[0,<pubkey>,<created_at>,<kind>,<tags>,<content>]`, UTF-8, no
    /// whitespace (NIP-01).
    func idPreimage() -> [UInt8] {
        LinkJSON.array([
            .integer(0), .string(pubkey), .integer(createdAt), .integer(Int64(kind)),
            EventBody.json(tags: tags), .string(content),
        ]).encodedBytes()
    }

    func computedID() -> String {
        LinkHex.encode(LinkDigest.sha256(idPreimage()))
    }

    static func json(tags: [[String]]) -> LinkJSON {
        .array(tags.map { .array($0.map { .string($0) }) })
    }

    func validateShape() throws {
        guard LinkHex.isLowerHex(pubkey, count: 64) else { throw NostrFailure.shape("pubkey") }
        guard createdAt >= 0, createdAt <= EventBody.maximumTimestamp else { throw NostrFailure.shape("created_at") }
        guard kind >= 0, kind <= EventBody.maximumKind else { throw NostrFailure.shape("kind") }
        guard tags.allSatisfy({ !$0.isEmpty }) else { throw NostrFailure.shape("tags") }
    }

    /// Reads the five common members out of an object's members.
    init(members: [LinkJSON.Member]) throws {
        func required(_ name: String) throws -> LinkJSON {
            guard let value = members.first(where: { LinkText.same($0.name, name) })?.value else { throw NostrFailure.missing(name) }
            return value
        }
        guard let pubkey = try required("pubkey").stringValue else { throw NostrFailure.shape("pubkey") }
        guard let createdAt = try required("created_at").integerValue else { throw NostrFailure.shape("created_at") }
        guard let kind = try required("kind").integerValue, kind >= 0, kind <= Int64(EventBody.maximumKind) else {
            throw NostrFailure.shape("kind")
        }
        guard let rawTags = try required("tags").arrayValue else { throw NostrFailure.shape("tags") }
        var tags: [[String]] = []
        for rawTag in rawTags {
            guard let elements = rawTag.arrayValue else { throw NostrFailure.shape("tags") }
            var tag: [String] = []
            for element in elements {
                guard let text = element.stringValue else { throw NostrFailure.shape("tags") }
                tag.append(text)
            }
            tags.append(tag)
        }
        guard let content = try required("content").stringValue else { throw NostrFailure.shape("content") }
        self.init(pubkey: pubkey, createdAt: createdAt, kind: Int(kind), tags: tags, content: content)
        try validateShape()
    }

    init(pubkey: String, createdAt: Int64, kind: Int, tags: [[String]], content: String) {
        self.pubkey = pubkey
        self.createdAt = createdAt
        self.kind = kind
        self.tags = tags
        self.content = content
    }
}

extension LinkJSON {
    static func parseObject(_ text: String, maximumBytes: Int) throws -> [Member] {
        let value: LinkJSON
        do {
            value = try parse(text, maximumBytes: maximumBytes)
        } catch let failure as LinkJSON.Failure {
            throw NostrFailure.json(failure)
        }
        guard let members = value.members else { throw NostrFailure.notAnObject }
        return members
    }
}

/// A signed Nostr event (NIP-01). A value of this type has the right member
/// shapes; `verify()` is what proves its id and signature.
public struct NostrEvent: Sendable, Equatable {
    public let id: String
    public let pubkey: String
    public let createdAt: Int64
    public let kind: Int
    public let tags: [[String]]
    public let content: String
    public let sig: String

    static let memberNames = ["id", "pubkey", "created_at", "kind", "tags", "content", "sig"]

    /// Byte-exact (see `LinkText`).
    public static func == (one: NostrEvent, other: NostrEvent) -> Bool {
        one.json == other.json
    }

    var body: EventBody {
        EventBody(pubkey: pubkey, createdAt: createdAt, kind: kind, tags: tags, content: content)
    }

    /// Builds and signs an event. The signature's auxiliary randomness comes
    /// from `entropy`.
    public static func signed(
        kind: Int, tags: [[String]], content: String, createdAt: Int64,
        secret: LinkSecretKey, entropy: inout some LinkEntropySource
    ) throws -> NostrEvent {
        let body = EventBody(pubkey: secret.publicKey.hex, createdAt: createdAt, kind: kind, tags: tags, content: content)
        try body.validateShape()
        let id = LinkDigest.sha256(body.idPreimage())
        let signature = try secret.signature(over: id, auxiliary: entropy.nextBytes(32))
        return NostrEvent(id: LinkHex.encode(id), body: body, sig: LinkHex.encode(signature))
    }

    init(id: String, body: EventBody, sig: String) {
        self.id = id
        self.pubkey = body.pubkey
        self.createdAt = body.createdAt
        self.kind = body.kind
        self.tags = body.tags
        self.content = body.content
        self.sig = sig
    }

    /// Strict: exactly the seven members of NIP-01, each of the right type.
    /// Says nothing about the id or the signature; see `verify()`.
    public init(json text: String, maximumBytes: Int) throws {
        try self.init(members: try LinkJSON.parseObject(text, maximumBytes: maximumBytes))
    }

    /// The same strict reading for an event that arrived inside a larger
    /// JSON text (a relay frame): `value` must be the event's object.
    init(value: LinkJSON) throws {
        guard let members = value.members else { throw NostrFailure.notAnObject }
        try self.init(members: members)
    }

    private init(members: [LinkJSON.Member]) throws {
        for member in members where !LinkText.list(NostrEvent.memberNames, has: member.name) {
            throw NostrFailure.unexpected(member.name)
        }
        let body = try EventBody(members: members)
        guard let id = members.first(where: { LinkText.same($0.name, "id") })?.value else { throw NostrFailure.missing("id") }
        guard let idText = id.stringValue, LinkHex.isLowerHex(idText, count: 64) else { throw NostrFailure.shape("id") }
        guard let sig = members.first(where: { LinkText.same($0.name, "sig") })?.value else { throw NostrFailure.missing("sig") }
        guard let sigText = sig.stringValue, LinkHex.isLowerHex(sigText, count: 128) else { throw NostrFailure.shape("sig") }
        self.init(id: idText, body: body, sig: sigText)
    }

    /// The id is the hash of the serialized event and the signature is a
    /// valid BIP-340 signature of that id by `pubkey`. Returns the signer.
    @discardableResult
    public func verify() throws -> LinkPublicKey {
        let body = self.body
        try body.validateShape()
        guard LinkHex.isLowerHex(id, count: 64), LinkHex.isLowerHex(sig, count: 128) else {
            throw NostrFailure.shape("id or sig")
        }
        guard LinkText.same(body.computedID(), id) else { throw NostrFailure.idMismatch }
        guard let signer = try? LinkPublicKey(hex: pubkey) else { throw NostrFailure.invalidPublicKey }
        guard let idBytes = LinkHex.decode(id), let signature = LinkHex.decode(sig),
              signer.verifies(signature: signature, message: idBytes) else { throw NostrFailure.invalidSignature }
        return signer
    }

    /// Parses and verifies in one step.
    public static func verified(json text: String, maximumBytes: Int) throws -> NostrEvent {
        let event = try NostrEvent(json: text, maximumBytes: maximumBytes)
        try event.verify()
        return event
    }

    public var json: LinkJSON {
        .object([
            .init("id", .string(id)), .init("pubkey", .string(pubkey)), .init("created_at", .integer(createdAt)),
            .init("kind", .integer(Int64(kind))), .init("tags", EventBody.json(tags: tags)),
            .init("content", .string(content)), .init("sig", .string(sig)),
        ])
    }

    /// The compact JSON text that goes on the wire and into a gift wrap.
    public func encoded() -> String { json.encoded() }

    /// The size the relay sees, in bytes.
    public var encodedByteCount: Int { json.encodedBytes().count }

    /// Values of every tag with this name (the second element).
    public func tagValues(_ name: String) -> [String] {
        LinkText.values(tags, named: name)
    }
}

/// An unsigned event (NIP-59 "rumor"): the five body members and the id, and
/// no signature, so a leaked rumor proves nothing about its author.
public struct NostrRumor: Sendable, Equatable {
    public let id: String
    public let pubkey: String
    public let createdAt: Int64
    public let kind: Int
    public let tags: [[String]]
    public let content: String

    static let memberNames = ["id", "pubkey", "created_at", "kind", "tags", "content"]

    /// Byte-exact (see `LinkText`).
    public static func == (one: NostrRumor, other: NostrRumor) -> Bool {
        one.json == other.json
    }

    var body: EventBody {
        EventBody(pubkey: pubkey, createdAt: createdAt, kind: kind, tags: tags, content: content)
    }

    /// A rumor by `author`, with its id computed.
    public init(kind: Int, tags: [[String]], content: String, createdAt: Int64, author: LinkPublicKey) throws {
        let body = EventBody(pubkey: author.hex, createdAt: createdAt, kind: kind, tags: tags, content: content)
        try body.validateShape()
        self.init(id: body.computedID(), body: body)
    }

    init(id: String, body: EventBody) {
        self.id = id
        self.pubkey = body.pubkey
        self.createdAt = body.createdAt
        self.kind = body.kind
        self.tags = body.tags
        self.content = body.content
    }

    /// Strict: exactly the six members; a `sig` member is refused, because
    /// the inner event of a seal must be unsigned (NIP-59). The id must be
    /// the hash of the other members.
    public init(json text: String, maximumBytes: Int) throws {
        let members = try LinkJSON.parseObject(text, maximumBytes: maximumBytes)
        for member in members where !LinkText.list(NostrRumor.memberNames, has: member.name) {
            throw NostrFailure.unexpected(member.name)
        }
        let body = try EventBody(members: members)
        guard let id = members.first(where: { LinkText.same($0.name, "id") })?.value else { throw NostrFailure.missing("id") }
        guard let idText = id.stringValue, LinkHex.isLowerHex(idText, count: 64) else { throw NostrFailure.shape("id") }
        guard LinkText.same(body.computedID(), idText) else { throw NostrFailure.idMismatch }
        self.init(id: idText, body: body)
    }

    public var json: LinkJSON {
        .object([
            .init("id", .string(id)), .init("pubkey", .string(pubkey)), .init("created_at", .integer(createdAt)),
            .init("kind", .integer(Int64(kind))), .init("tags", EventBody.json(tags: tags)),
            .init("content", .string(content)),
        ])
    }

    public func encoded() -> String { json.encoded() }

    public func tagValues(_ name: String) -> [String] {
        LinkText.values(tags, named: name)
    }
}
