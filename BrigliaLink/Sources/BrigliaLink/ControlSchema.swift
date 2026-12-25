/// Why a control message was refused. No case carries text that came from
/// the sender: a field is named only by this module's own table, so a value
/// (a key, a sign-in address) can never end up in a failure.
public enum ControlFailure: Error, Equatable, Sendable {
    case tooLarge
    case json(LinkJSON.Failure)
    case notAnObject
    /// No `t` member, or it is not text.
    case missingType
    /// A type this build does not define.
    case unknownType
    /// A member the type does not define. Its name is the sender's text and
    /// is not reported.
    case unexpectedField
    /// A required field is absent.
    case missing(String)
    /// A field of the wrong type, size or alphabet.
    case shape(String)
    /// A rule across fields of the type, named by this module.
    case rule(String)
    /// This party may not transmit this type.
    case sender
}

/// One field of a control message's closed schema.
struct ControlField: Sendable {
    let name: String
    let rule: ControlRule
    let required: Bool
    /// The value must never be recorded or reported (a key, a pairing
    /// secret, a sign-in address).
    let secret: Bool

    static func required(_ name: String, _ rule: ControlRule) -> ControlField {
        ControlField(name: name, rule: rule, required: true, secret: false)
    }

    static func possible(_ name: String, _ rule: ControlRule) -> ControlField {
        ControlField(name: name, rule: rule, required: false, secret: false)
    }

    static func secret(_ name: String, _ rule: ControlRule, required: Bool) -> ControlField {
        ControlField(name: name, rule: rule, required: required, secret: true)
    }
}

/// What a field's value may be.
indirect enum ControlRule: Sendable {
    /// Text of 0...n bytes.
    case text(Int)
    /// 1...n bytes of printable ASCII without the space.
    case label(Int)
    /// 1...n bytes of `A-Z a-z 0-9 _ . -`.
    case token(Int)
    /// A whole number in the closed range.
    case integer(Int64, Int64)
    case flag
    /// One of these words, compared by bytes.
    case choice([String])
    /// Exactly n lower-case hex characters.
    case hex(Int)
    /// A list of at most n values of one rule.
    case list(ControlRule, Int)
    /// An object with exactly these fields.
    case record([ControlField])
    /// An object whose member names come from this closed list and whose
    /// values are objects. The bodies are defined by the stage that owns
    /// their source (plan §3.8: `state` is built in S8); here they are
    /// bounded by the message's size and JSON depth and nothing else.
    case keyed([String])
    /// An object defined by a later stage; bounded as above.
    case later

    func admits(_ value: LinkJSON) -> Bool {
        switch self {
        case .text(let maximum):
            guard let text = value.stringValue else { return false }
            return text.utf8.count <= maximum
        case .label(let maximum):
            guard let text = value.stringValue else { return false }
            return LinkText.isLabel(text, maximumBytes: maximum)
        case .token(let maximum):
            guard let text = value.stringValue else { return false }
            return LinkText.isToken(text, maximumBytes: maximum)
        case .integer(let low, let high):
            guard let number = value.integerValue else { return false }
            return number >= low && number <= high
        case .flag:
            if case .bool = value { return true }
            return false
        case .choice(let words):
            guard let text = value.stringValue else { return false }
            return LinkText.list(words, has: text)
        case .hex(let count):
            guard let text = value.stringValue else { return false }
            return LinkHex.isLowerHex(text, count: count)
        case .list(let rule, let maximum):
            guard let values = value.arrayValue, values.count <= maximum else { return false }
            return values.allSatisfy { rule.admits($0) }
        case .record(let fields):
            guard let members = value.members else { return false }
            return (try? ControlSchema.checked(members, fields)) != nil
        case .keyed(let names):
            guard let members = value.members else { return false }
            return members.allSatisfy { LinkText.list(names, has: $0.name) && $0.value.members != nil }
        case .later:
            return value.members != nil
        }
    }
}

enum ControlSchema {
    /// The members, in the table's order, after checking that every one is
    /// defined, well formed, and that no required one is missing.
    static func checked(_ members: [LinkJSON.Member], _ fields: [ControlField]) throws -> [LinkJSON.Member] {
        for member in members where !fields.contains(where: { LinkText.same($0.name, member.name) }) {
            throw ControlFailure.unexpectedField
        }
        var ordered: [LinkJSON.Member] = []
        for field in fields {
            guard let member = members.first(where: { LinkText.same($0.name, field.name) }) else {
                if field.required { throw ControlFailure.missing(field.name) }
                continue
            }
            guard field.rule.admits(member.value) else { throw ControlFailure.shape(field.name) }
            // A nested record is stored in its table's order too.
            if case .record(let inner) = field.rule, let nested = member.value.members {
                ordered.append(.init(field.name, .object(try checked(nested, inner))))
            } else {
                ordered.append(.init(field.name, member.value))
            }
        }
        return ordered
    }
}

/// Which side of a pairing transmits something.
public enum LinkParty: Sendable, Equatable {
    case assistant
    case phone

    var other: LinkParty { self == .assistant ? .phone : .assistant }
}

/// How a control message travels (plan §4.2, §4.7).
public enum ControlTransport: Sendable, Equatable {
    /// In the sender's numbered stream: kept and resent until acknowledged.
    case numbered
    /// A stored gift wrap outside the numbered stream: a lost one never
    /// leaves a gap.
    case durable
    /// A gift wrap relays do not store (kind 21059).
    case ephemeral
}

/// What kind of request a control message is (plan §3.9).
public enum RequestClass: Sendable, Equatable {
    /// Asking twice is harmless: no record is kept.
    case inquiry
    /// A mutation without a secret: numbered, replay-protected by its receipt.
    case mutation
    /// A mutation that carries a secret: unnumbered, replay-protected by a
    /// request record that never holds the secret.
    case secretMutation
    /// A check that carries a secret and changes nothing: no record.
    case secretInquiry
}

/// One control message: the content of a rumor of kind
/// `LinkEnvelope.controlKind`, a JSON object `{"t": <type>, …}` with a closed
/// schema per type. A value of this type has passed its schema.
public struct ControlMessage: Sendable, Equatable {
    /// A control message is never split: it must fit one gift wrap, which
    /// is checked on the wrap that is built. This is only the reader's cap
    /// (the plaintext limit of an encryption layer).
    public static let maximumBytes = LinkLimits.layerPlaintextBytes

    public let type: ControlType
    /// The fields in the table's order, without `t`.
    let fields: [LinkJSON.Member]

    public static func == (one: ControlMessage, other: ControlMessage) -> Bool {
        LinkText.same(one.encoded(), other.encoded())
    }

    /// Builds a message; the same rules as for one that is received.
    public init(_ type: ControlType, _ fields: [LinkJSON.Member] = []) throws {
        self.type = type
        self.fields = try type.checkedFields(fields)
        try type.checkRules(self)
        guard encoded().utf8.count <= ControlMessage.maximumBytes else { throw ControlFailure.tooLarge }
    }

    /// Reads the content of a control rumor.
    public init(content: String) throws {
        guard content.utf8.count <= ControlMessage.maximumBytes else { throw ControlFailure.tooLarge }
        let value: LinkJSON
        do {
            value = try LinkJSON.parse(content, maximumBytes: ControlMessage.maximumBytes)
        } catch let failure as LinkJSON.Failure {
            throw ControlFailure.json(failure)
        }
        guard let members = value.members else { throw ControlFailure.notAnObject }
        guard let name = members.first(where: { LinkText.same($0.name, "t") })?.value.stringValue else {
            throw ControlFailure.missingType
        }
        guard let type = ControlType.named(name) else { throw ControlFailure.unknownType }
        self.type = type
        self.fields = try type.checkedFields(members.filter { !LinkText.same($0.name, "t") })
        try type.checkRules(self)
    }

    public var json: LinkJSON {
        .object([.init("t", .string(type.rawValue))] + fields)
    }

    public func encoded() -> String { json.encoded() }

    // MARK: Reading fields

    public func value(_ name: String) -> LinkJSON? {
        fields.first { LinkText.same($0.name, name) }?.value
    }

    public func text(_ name: String) -> String? { value(name)?.stringValue }

    public func number(_ name: String) -> Int64? { value(name)?.integerValue }

    public func flag(_ name: String) -> Bool? {
        if case .bool(let flag)? = value(name) { return flag }
        return nil
    }

    public func has(_ name: String) -> Bool { value(name) != nil }

    /// The request id, for the types that are requests or answer one.
    public var requestID: String? { text("id") }

    /// True when a field marked secret is present.
    public var carriesSecret: Bool {
        type.fields.contains { $0.secret && has($0.name) }
    }

    /// A description for logs and failures: the type and the names of the
    /// fields present. Never a value.
    public var summary: String {
        type.rawValue + "{" + fields.map { $0.name }.joined(separator: ",") + "}"
    }
}

// Never interpolate the contents of a secret control (including grants).
extension ControlMessage: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { summary }
    public var debugDescription: String { summary }
}

// Convenience for building fields.
extension LinkJSON.Member {
    static func text(_ name: String, _ value: String) -> LinkJSON.Member { .init(name, .string(value)) }
    static func number(_ name: String, _ value: Int64) -> LinkJSON.Member { .init(name, .integer(value)) }
    static func flag(_ name: String, _ value: Bool) -> LinkJSON.Member { .init(name, .bool(value)) }
}
