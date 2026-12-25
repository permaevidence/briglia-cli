/// NIP-01 messages between a client and a relay, in the closed profile
/// Briglia Link uses: `EVENT`, `REQ`, `CLOSE` and `AUTH` from the client;
/// `EVENT`, `OK`, `EOSE`, `CLOSED`, `NOTICE` and `AUTH` from the relay.
///
/// A frame is refused before it is parsed when its raw bytes exceed
/// `RelayWire.maximumFrameBytes`: `GiftWrap.unwrap` measures the canonical
/// serialization of an event that was already parsed, so the raw text (which
/// may carry whitespace and escapes) is bounded here. Labels, subscription
/// ids and event ids are compared by bytes.
public enum RelayWire {
    /// One text frame, raw. A gift wrap is at most 60,000 bytes serialized.
    public static let maximumFrameBytes = 65_536
    /// NIP-01: a subscription id is a non-empty string of at most 64 characters.
    public static let maximumSubscriptionBytes = 64
    /// Free text from a relay (`OK`, `CLOSED`, `NOTICE`). Never shown as it is.
    public static let maximumMessageBytes = 1_024
    public static let maximumFilters = 4
    public static let maximumFilterValues = 8
    public static let maximumLimit: Int64 = 5_000

    public enum Failure: Error, Equatable, Sendable {
        /// More raw bytes than a frame may have. Nothing was parsed.
        case tooLarge
        case json(LinkJSON.Failure)
        case notAnArray
        /// The first element is not a label this profile knows.
        case unknownLabel
        /// The wrong number of elements for the label.
        case arity
        /// An element of the wrong type or shape, named by this module.
        case shape(String)
        case event(NostrFailure)
    }

    /// The machine-readable prefix of an `OK` or `CLOSED` message (NIP-01).
    public enum Reason: Sendable, Equatable {
        case none, duplicate, proofOfWork, blocked, rateLimited, invalid, restricted, mute, error, authRequired, other

        static let prefixes: [(String, Reason)] = [
            ("duplicate:", .duplicate), ("pow:", .proofOfWork), ("blocked:", .blocked), ("rate-limited:", .rateLimited),
            ("invalid:", .invalid), ("restricted:", .restricted), ("mute:", .mute), ("error:", .error),
            ("auth-required:", .authRequired),
        ]

        public init(message: String) {
            let bytes = Array(message.utf8)
            if bytes.isEmpty { self = .none; return }
            for (prefix, reason) in Reason.prefixes where bytes.starts(with: Array(prefix.utf8)) {
                self = reason
                return
            }
            self = .other
        }
    }

    static func validSubscription(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maximumSubscriptionBytes
    }

    static func parsed(_ bytes: [UInt8]) throws -> [LinkJSON] {
        guard bytes.count <= maximumFrameBytes else { throw Failure.tooLarge }
        let value: LinkJSON
        do {
            value = try LinkJSON.parse(bytes: bytes, maximumBytes: maximumFrameBytes)
        } catch let failure as LinkJSON.Failure {
            throw Failure.json(failure)
        }
        guard let elements = value.arrayValue, let label = elements.first, label.stringValue != nil else {
            throw Failure.notAnArray
        }
        return elements
    }

    static func event(_ value: LinkJSON) throws -> NostrEvent {
        do {
            return try NostrEvent(value: value)
        } catch let failure as NostrFailure {
            throw Failure.event(failure)
        }
    }

    static func subscription(_ value: LinkJSON) throws -> String {
        guard let text = value.stringValue, validSubscription(text) else { throw Failure.shape("subscription") }
        return text
    }

    static func message(_ value: LinkJSON) throws -> String {
        guard let text = value.stringValue, text.utf8.count <= maximumMessageBytes else { throw Failure.shape("message") }
        return text
    }
}

/// The one filter shape this profile sends in `REQ`: kinds, the `#p` tag,
/// `since` and `limit`. Any other member is refused when one is read.
public struct RelayFilter: Sendable, Equatable {
    public var kinds: [Int]
    /// Values of the `#p` tag: 64 lower-case hex characters each.
    public var recipients: [String]
    public var since: Int64?
    public var limit: Int64?

    public static func == (one: RelayFilter, other: RelayFilter) -> Bool {
        one.json == other.json
    }

    public init(kinds: [Int], recipients: [String], since: Int64? = nil, limit: Int64? = nil) {
        self.kinds = kinds
        self.recipients = recipients
        self.since = since
        self.limit = limit
    }

    func validate() throws {
        guard kinds.count <= RelayWire.maximumFilterValues, kinds.allSatisfy({ $0 >= 0 && $0 <= EventBody.maximumKind }) else {
            throw RelayWire.Failure.shape("kinds")
        }
        guard recipients.count <= RelayWire.maximumFilterValues,
              recipients.allSatisfy({ LinkHex.isLowerHex($0, count: 64) }) else { throw RelayWire.Failure.shape("#p") }
        if let since, since < 0 || since > EventBody.maximumTimestamp { throw RelayWire.Failure.shape("since") }
        if let limit, limit < 1 || limit > RelayWire.maximumLimit { throw RelayWire.Failure.shape("limit") }
    }

    var json: LinkJSON {
        var members: [LinkJSON.Member] = []
        if !kinds.isEmpty { members.append(.init("kinds", .array(kinds.map { .integer(Int64($0)) }))) }
        if !recipients.isEmpty { members.append(.init("#p", .array(recipients.map { .string($0) }))) }
        if let since { members.append(.init("since", .integer(since))) }
        if let limit { members.append(.init("limit", .integer(limit))) }
        return .object(members)
    }

    init(value: LinkJSON) throws {
        guard let members = value.members else { throw RelayWire.Failure.shape("filter") }
        var kinds: [Int] = []
        var recipients: [String] = []
        var since: Int64?
        var limit: Int64?
        for member in members {
            if LinkText.same(member.name, "kinds") {
                guard let values = member.value.arrayValue else { throw RelayWire.Failure.shape("kinds") }
                for value in values {
                    guard let kind = value.integerValue, kind >= 0, kind <= Int64(EventBody.maximumKind) else {
                        throw RelayWire.Failure.shape("kinds")
                    }
                    kinds.append(Int(kind))
                }
            } else if LinkText.same(member.name, "#p") {
                guard let values = member.value.arrayValue else { throw RelayWire.Failure.shape("#p") }
                for value in values {
                    guard let text = value.stringValue else { throw RelayWire.Failure.shape("#p") }
                    recipients.append(text)
                }
            } else if LinkText.same(member.name, "since") {
                guard let value = member.value.integerValue else { throw RelayWire.Failure.shape("since") }
                since = value
            } else if LinkText.same(member.name, "limit") {
                guard let value = member.value.integerValue else { throw RelayWire.Failure.shape("limit") }
                limit = value
            } else {
                throw RelayWire.Failure.shape("filter")
            }
        }
        self.init(kinds: kinds, recipients: recipients, since: since, limit: limit)
        try validate()
    }

    /// What a relay does with the filter (used by the fake relay).
    public func matches(_ event: NostrEvent) -> Bool {
        if !kinds.isEmpty, !kinds.contains(event.kind) { return false }
        if !recipients.isEmpty {
            let named = LinkText.values(event.tags, named: "p")
            guard named.contains(where: { LinkText.list(recipients, has: $0) }) else { return false }
        }
        if let since, event.createdAt < since { return false }
        return true
    }
}

/// What a client transmits to a relay.
public enum ClientFrame: Sendable, Equatable {
    /// `["EVENT", <event>]`: publish.
    case publish(NostrEvent)
    /// `["REQ", <subscription>, <filter>…]`.
    case request(subscription: String, filters: [RelayFilter])
    /// `["CLOSE", <subscription>]`.
    case finish(subscription: String)
    /// `["AUTH", <signed kind 22242 event>]` (NIP-42).
    case authenticate(NostrEvent)

    public static func == (one: ClientFrame, other: ClientFrame) -> Bool {
        LinkText.same(one.encoded(), other.encoded())
    }

    public func encoded() -> String {
        switch self {
        case .publish(let event):
            return LinkJSON.array([.string("EVENT"), event.json]).encoded()
        case .request(let subscription, let filters):
            return LinkJSON.array([.string("REQ"), .string(subscription)] + filters.map { $0.json }).encoded()
        case .finish(let subscription):
            return LinkJSON.array([.string("CLOSE"), .string(subscription)]).encoded()
        case .authenticate(let event):
            return LinkJSON.array([.string("AUTH"), event.json]).encoded()
        }
    }

    /// Reads a frame a client sent (the fake relay's side). Says nothing
    /// about an event's id or signature: the relay verifies it.
    public init(frame bytes: [UInt8]) throws {
        let elements = try RelayWire.parsed(bytes)
        let label = elements[0].stringValue ?? ""
        if LinkText.same(label, "EVENT") {
            guard elements.count == 2 else { throw RelayWire.Failure.arity }
            self = .publish(try RelayWire.event(elements[1]))
        } else if LinkText.same(label, "REQ") {
            guard elements.count >= 3, elements.count <= 2 + RelayWire.maximumFilters else { throw RelayWire.Failure.arity }
            self = .request(
                subscription: try RelayWire.subscription(elements[1]),
                filters: try elements.dropFirst(2).map { try RelayFilter(value: $0) })
        } else if LinkText.same(label, "CLOSE") {
            guard elements.count == 2 else { throw RelayWire.Failure.arity }
            self = .finish(subscription: try RelayWire.subscription(elements[1]))
        } else if LinkText.same(label, "AUTH") {
            guard elements.count == 2 else { throw RelayWire.Failure.arity }
            self = .authenticate(try RelayWire.event(elements[1]))
        } else {
            throw RelayWire.Failure.unknownLabel
        }
    }
}

/// What a relay transmits to a client.
public enum RelayFrame: Sendable, Equatable {
    /// `["EVENT", <subscription>, <event>]`. Not verified here.
    case event(subscription: String, event: NostrEvent)
    /// `["OK", <event id>, <true|false>, <message>]`.
    case ok(eventID: String, accepted: Bool, message: String)
    /// `["EOSE", <subscription>]`: the stored events have all been given.
    case endOfStored(subscription: String)
    /// `["CLOSED", <subscription>, <message>]`.
    case closed(subscription: String, message: String)
    /// `["NOTICE", <message>]`.
    case notice(String)
    /// `["AUTH", <challenge>]` (NIP-42).
    case challenge(String)

    public static func == (one: RelayFrame, other: RelayFrame) -> Bool {
        LinkText.same(one.encoded(), other.encoded())
    }

    public func encoded() -> String {
        switch self {
        case .event(let subscription, let event):
            return LinkJSON.array([.string("EVENT"), .string(subscription), event.json]).encoded()
        case .ok(let eventID, let accepted, let message):
            return LinkJSON.array([.string("OK"), .string(eventID), .bool(accepted), .string(message)]).encoded()
        case .endOfStored(let subscription):
            return LinkJSON.array([.string("EOSE"), .string(subscription)]).encoded()
        case .closed(let subscription, let message):
            return LinkJSON.array([.string("CLOSED"), .string(subscription), .string(message)]).encoded()
        case .notice(let message):
            return LinkJSON.array([.string("NOTICE"), .string(message)]).encoded()
        case .challenge(let challenge):
            return LinkJSON.array([.string("AUTH"), .string(challenge)]).encoded()
        }
    }

    /// Reads a frame a relay sent. The raw size is checked first.
    ///
    /// A relay may add optional elements at the end of three replies: a value
    /// after the message of `OK` and `CLOSED` (NIP-01, such as the wait after
    /// `rate-limited`), and an array of hints on `EOSE` (NIP-67). They are
    /// read past, not used: the frame still says what it said without them,
    /// and refusing it would leave a publish or a subscription unanswered.
    public init(frame bytes: [UInt8]) throws {
        let elements = try RelayWire.parsed(bytes)
        let label = elements[0].stringValue ?? ""
        if LinkText.same(label, "EVENT") {
            guard elements.count == 3 else { throw RelayWire.Failure.arity }
            self = .event(subscription: try RelayWire.subscription(elements[1]), event: try RelayWire.event(elements[2]))
        } else if LinkText.same(label, "OK") {
            guard elements.count >= 4 else { throw RelayWire.Failure.arity }
            guard let eventID = elements[1].stringValue, LinkHex.isLowerHex(eventID, count: 64) else {
                throw RelayWire.Failure.shape("event id")
            }
            guard case .bool(let accepted) = elements[2] else { throw RelayWire.Failure.shape("accepted") }
            self = .ok(eventID: eventID, accepted: accepted, message: try RelayWire.message(elements[3]))
        } else if LinkText.same(label, "EOSE") {
            guard elements.count == 2 || (elements.count > 2 && elements[2].arrayValue != nil) else { throw RelayWire.Failure.arity }
            self = .endOfStored(subscription: try RelayWire.subscription(elements[1]))
        } else if LinkText.same(label, "CLOSED") {
            guard elements.count >= 3 else { throw RelayWire.Failure.arity }
            self = .closed(subscription: try RelayWire.subscription(elements[1]), message: try RelayWire.message(elements[2]))
        } else if LinkText.same(label, "NOTICE") {
            guard elements.count == 2 else { throw RelayWire.Failure.arity }
            self = .notice(try RelayWire.message(elements[1]))
        } else if LinkText.same(label, "AUTH") {
            guard elements.count == 2 else { throw RelayWire.Failure.arity }
            guard let challenge = elements[1].stringValue, !challenge.isEmpty,
                  challenge.utf8.count <= RelayAuth.maximumChallengeBytes else { throw RelayWire.Failure.shape("challenge") }
            self = .challenge(challenge)
        } else {
            throw RelayWire.Failure.unknownLabel
        }
    }
}
