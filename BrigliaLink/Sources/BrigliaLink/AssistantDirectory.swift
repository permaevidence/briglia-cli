import Foundation

/// A consuming reader for the closed extension records. Even a hand-built
/// LinkJSON object cannot hide a duplicate member. No errors echo input.
struct AssistantFields {
    private var fields: [LinkJSON.Member]

    init(_ json: LinkJSON) throws {
        guard let fields = json.members, fields.count <= 16 else { throw ControlFailure.notAnObject }
        self.fields = fields
    }

    mutating func take(_ name: String) -> LinkJSON? {
        guard let index = fields.firstIndex(where: { LinkText.same($0.name, name) }) else { return nil }
        return fields.remove(at: index).value
    }

    mutating func require(_ name: String) throws -> LinkJSON {
        guard let value = take(name) else { throw ControlFailure.missing(name) }
        return value
    }

    mutating func string(_ name: String) throws -> String {
        guard let value = try require(name).stringValue else { throw ControlFailure.shape(name) }
        return value
    }

    mutating func optionalString(_ name: String) throws -> String? {
        guard let value = take(name) else { return nil }
        guard let text = value.stringValue else { throw ControlFailure.shape(name) }
        return text
    }

    mutating func number(_ name: String) throws -> Int64 {
        guard let value = try require(name).integerValue else { throw ControlFailure.shape(name) }
        return value
    }

    mutating func flag(_ name: String) throws -> Bool {
        guard case .bool(let value) = try require(name) else { throw ControlFailure.shape(name) }
        return value
    }

    mutating func list(_ name: String, max: Int) throws -> [LinkJSON] {
        guard let values = try require(name).arrayValue, values.count <= max else { throw ControlFailure.shape(name) }
        return values
    }

    mutating func word<T: RawRepresentable>(_ name: String, as: T.Type = T.self) throws -> T where T.RawValue == String {
        let text = try string(name)
        guard let value = T(rawValue: text), LinkText.same(value.rawValue, text) else { throw ControlFailure.shape(name) }
        return value
    }

    mutating func key(_ name: String) throws -> LinkPublicKey {
        try Self.publicKey(string(name))
    }

    static func publicKey(_ text: String) throws -> LinkPublicKey {
        guard LinkHex.isLowerHex(text, count: 64), let key = try? LinkPublicKey(hex: text) else {
            throw ControlFailure.rule("public key")
        }
        return key
    }

    static func display(_ text: String, max: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= max
            && LinkText.same(text.trimmingCharacters(in: .whitespacesAndNewlines), text)
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    static func name(_ text: String) -> Bool {
        display(text, max: 1024) && text.count <= 40 && text.lowercased() != "confirm"
    }

    static func positive(_ value: Int64) -> Bool { (1...LinkNumber.maximum).contains(value) }

    func finish() throws {
        guard fields.isEmpty else { throw ControlFailure.unexpectedField }
    }
}

public struct AssistantCharacter: RawRepresentable, CaseIterable, Hashable, Sendable {
    public let rawValue: String
    private init(_ word: String) { rawValue = word }

    public static let bree = Self("bree"), ginger = Self("ginger"), tofu = Self("tofu"), domino = Self("domino")
    public static let rigatoni = Self("rigatoni"), hugo = Self("hugo"), mango = Self("mango"), verdi = Self("verdi")
    public static let allCases = [bree, ginger, tofu, domino, rigatoni, hugo, mango, verdi]

    /// Only the characters of this version. No other can be chosen.
    public init?(rawValue: String) {
        guard let known = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = known
    }

    /// A newer computer's list keeps a character this version does not know.
    init(reading f: inout AssistantFields) throws {
        let word = try f.string("character")
        guard LinkText.isToken(word, maximumBytes: 64) else { throw ControlFailure.shape("character") }
        self.init(word)
    }
}

/// Always scoped to the paired main key. A missing key is meaningful
/// before enrollment and must never be treated as a wildcard on a write.
public struct AssistantIdentity: Sendable, Equatable {
    public let id: String
    public let generation: String
    public let key: LinkPublicKey?
    public var isMain: Bool { id == "default" }

    public init(id: String, generation: String, key: LinkPublicKey?) throws {
        guard (1...24).contains(id.utf8.count), id.first != "-",
              id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              !["all", "shared", "profiles"].contains(id),
              LinkText.isToken(generation, maximumBytes: 64), id != "default" || key != nil else {
            throw ControlFailure.rule("assistant identity")
        }
        self.id = id
        self.generation = generation
        self.key = key
    }

    func check(computer: LinkPublicKey) throws {
        guard isMain == (key == computer) else { throw ControlFailure.rule("main key") }
    }

    var members: [LinkJSON.Member] {
        var result: [LinkJSON.Member] = [.text("id", id), .text("generation", generation)]
        if let key { result.append(.text("key", key.hex)) }
        return result
    }

    public var json: LinkJSON { .object(members) }

    init(reading f: inout AssistantFields) throws {
        let id = try f.string("id")
        let generation = try f.string("generation")
        try self.init(id: id, generation: generation, key: f.optionalString("key").map(AssistantFields.publicKey))
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        try self.init(reading: &f)
        try f.finish()
    }
}

public struct ComputerDirectory: Sendable, Equatable {
    /// failed: its computer tried to start it and it did not stay on.
    public enum State: String, Sendable { case working, free, off, failed, unknown }
    public enum Block: String, Sendable {
        case full, unavailable, busy
        case updateHost = "update_host"
    }

    public struct Entry: Sendable, Equatable {
        public let identity: AssistantIdentity
        public let character: AssistantCharacter
        public let name: String
        public let state: State

        public init(identity: AssistantIdentity, character: AssistantCharacter, name: String, state: State) throws {
            guard AssistantFields.name(name) else { throw ControlFailure.shape("name") }
            self.identity = identity
            self.character = character
            self.name = name
            self.state = state
        }

        public var json: LinkJSON {
            .object(identity.members + [.text("character", character.rawValue), .text("name", name), .text("state", state.rawValue)])
        }

        public init(json: LinkJSON) throws {
            var f = try AssistantFields(json)
            let identity = try AssistantIdentity(reading: &f)
            // A state this version does not know is shown like off.
            try self.init(identity: identity, character: .init(reading: &f), name: f.string("name"),
                          state: State(rawValue: f.string("state")) ?? .off)
            try f.finish()
        }
    }

    public let computer: LinkPublicKey
    public let revision: Int64
    public let name: String
    public let reason: Block?
    public var canCreate: Bool { reason == nil }
    public let entries: [Entry]

    public init(computer: LinkPublicKey, revision: Int64, name: String, reason: Block?, entries: [Entry]) throws {
        guard AssistantFields.positive(revision), AssistantFields.display(name, max: 256),
              (1...8).contains(entries.count), entries.first?.identity.isMain == true,
              (entries.count == 8) == (reason == .full),
              Set(entries.map { $0.identity.id }).count == entries.count,
              Set(entries.map { $0.identity.generation }).count == entries.count,
              Set(entries.map { $0.name.lowercased() }).count == entries.count,
              Set(entries.map(\.character)).count == entries.count else { throw ControlFailure.rule("roster") }
        var keys = Set<LinkPublicKey>()
        for entry in entries {
            try entry.identity.check(computer: computer)
            if let key = entry.identity.key, !keys.insert(key).inserted { throw ControlFailure.rule("duplicate key") }
        }
        self.computer = computer
        self.revision = revision
        self.name = name
        self.reason = reason
        self.entries = entries
    }

    public var json: LinkJSON {
        var fields: [LinkJSON.Member] = [
            .number("v", 1), .flag("complete", true), .text("key", computer.hex), .number("revision", revision),
            .text("name", name), .flag("can_create", canCreate),
        ]
        if let reason { fields.append(.text("reason", reason.rawValue)) }
        fields.append(.init("entries", .array(entries.map(\.json))))
        return .object(fields)
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        guard try f.number("v") == 1 else { throw ControlFailure.shape("v") }
        guard try f.flag("complete") else { throw ControlFailure.rule("incomplete directory") }
        let canCreate = try f.flag("can_create")
        let reason: Block? = canCreate ? nil : try f.word("reason", as: Block.self)
        try self.init(computer: f.key("key"), revision: f.number("revision"), name: f.string("name"),
                      reason: reason, entries: f.list("entries", max: 8).map(Entry.init(json:)))
        try f.finish()
    }
}
