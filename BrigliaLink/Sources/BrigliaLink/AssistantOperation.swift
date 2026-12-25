/// A stable logical operation. The Link item id belongs to an individual
/// submission. Reconciliation may require a new item for the same operation.
public struct AssistantOperation: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case create, edit, delete, enroll, pick
        var version: Int64 { self == .pick ? 2 : 1 }
    }

    public struct Choice: Sendable, Equatable {
        public let basis: String
        public let selection: PickerSelection

        public init(basis: String, selection: PickerSelection) throws {
            guard LinkHex.isLowerHex(basis, count: 64) else { throw ControlFailure.shape("basis") }
            self.basis = basis
            self.selection = selection
        }

        public var json: LinkJSON { .object([.text("basis", basis), .init("selection", selection.json)]) }

        public init(json: LinkJSON) throws {
            var f = try AssistantFields(json)
            try self.init(basis: f.string("basis"), selection: PickerSelection(json: f.require("selection")))
            try f.finish()
        }
    }

    public enum Action: Sendable, Equatable {
        /// No explicit choice means inherit the main assistant's AI.
        case create(name: String, character: AssistantCharacter, choice: Choice?)
        case edit(name: String?, character: AssistantCharacter?)
        case delete(confirmedName: String)
        /// Public key the phone will use to redeem the offer on the extra.
        case enroll(device: LinkPublicKey)
        case pick(Choice)

        public var kind: Kind {
            switch self {
            case .create: return .create
            case .edit: return .edit
            case .delete: return .delete
            case .enroll: return .enroll
            case .pick: return .pick
            }
        }
    }

    public let operationID: String
    public let computer: LinkPublicKey
    public let target: AssistantIdentity
    public let revision: Int64?
    public let action: Action

    public init(operationID: String, computer: LinkPublicKey, target: AssistantIdentity, revision: Int64?, action: Action) throws {
        try target.check(computer: computer)
        guard LinkText.isToken(operationID, maximumBytes: 64),
              action.kind == .pick ? revision == nil : revision.map(AssistantFields.positive) == true else {
            throw ControlFailure.rule("operation precondition")
        }
        switch action {
        case .create(let name, _, _):
            guard target.isMain, AssistantFields.name(name) else { throw ControlFailure.rule("create") }
        case .edit(let name, let character):
            guard name != nil || character != nil, name.map(AssistantFields.name) != false else { throw ControlFailure.rule("edit") }
        case .delete(let name):
            guard !target.isMain, AssistantFields.name(name) else { throw ControlFailure.rule("delete") }
        case .enroll(let device):
            guard !target.isMain, device != computer, device != target.key else { throw ControlFailure.rule("enroll") }
        case .pick:
            guard target.key != nil else { throw ControlFailure.rule("picker target") }
        }
        self.operationID = operationID
        self.computer = computer
        self.target = target
        self.revision = revision
        self.action = action
    }

    public var json: LinkJSON {
        var fields: [LinkJSON.Member] = [
            .number("v", action.kind.version), .text("action", action.kind.rawValue), .text("op_id", operationID),
            .text("computer", computer.hex), .init("target", target.json),
        ]
        if let revision { fields.append(.number("revision", revision)) }
        switch action {
        case .create(let name, let character, let choice):
            fields.append(.text("name", name))
            fields.append(.text("character", character.rawValue))
            if let choice { fields.append(.init("choice", choice.json)) }
        case .edit(let name, let character):
            if let name { fields.append(.text("name", name)) }
            if let character { fields.append(.text("character", character.rawValue)) }
        case .delete(let name): fields.append(.text("confirmed_name", name))
        case .enroll(let device): fields.append(.text("device", device.hex))
        case .pick(let choice): fields.append(.init("choice", choice.json))
        }
        return .object(fields)
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        let kind: Kind = try f.word("action")
        guard try f.number("v") == kind.version else { throw ControlFailure.shape("v") }
        let revision: Int64? = kind == .pick ? nil : try f.number("revision")
        let action: Action
        switch kind {
        case .create:
            action = try .create(name: f.string("name"), character: f.word("character"),
                                 choice: f.take("choice").map(Choice.init(json:)))
        case .edit:
            let name = try f.optionalString("name")
            let character: AssistantCharacter? = json.member("character") == nil ? nil : try f.word("character", as: AssistantCharacter.self)
            action = .edit(name: name, character: character)
        case .delete: action = .delete(confirmedName: try f.string("confirmed_name"))
        case .enroll: action = .enroll(device: try f.key("device"))
        case .pick: action = .pick(try Choice(json: f.require("choice")))
        }
        try self.init(operationID: f.string("op_id"), computer: f.key("computer"), target: AssistantIdentity(json: f.require("target")),
                      revision: revision, action: action)
        try f.finish()
    }

    /// Check against the current complete directory before accepting a new
    /// operation. Replay lookup and live authorization belong to the host.
    public func matches(_ directory: ComputerDirectory) -> Bool {
        guard computer == directory.computer, revision == directory.revision,
              let entry = directory.entries.first(where: { $0.identity == target }) else { return false }
        func available(_ name: String?, _ character: AssistantCharacter?, excluding: AssistantIdentity?) -> Bool {
            !directory.entries.contains { row in
                row.identity != excluding && (row.name.lowercased() == name?.lowercased() || row.character == character)
            }
        }
        switch action {
        case .create(let name, let character, _): return directory.canCreate && available(name, character, excluding: nil)
        case .delete(let confirmed): return LinkText.same(entry.name, confirmed)
        case .edit(let name, let character): return available(name, character, excluding: target)
        case .enroll: return true
        case .pick: return false
        }
    }

    public func matches(_ snapshot: PickerSnapshot, listing: PickerHosts? = nil) -> Bool {
        let choice: Choice
        switch action {
        case .create(_, _, let explicit?): choice = explicit
        case .pick(let selected): choice = selected
        default: return false
        }
        return computer == snapshot.context.computer && target == snapshot.context.target
            && choice.basis == snapshot.context.basis && snapshot.accepts(choice.selection, listing: listing)
    }

    public func request(id: String, pairing: Int64) throws -> ControlMessage {
        try ControlMessage(.command, [.text("id", id), .number("pairing", pairing), .init("operation", json)])
    }

    /// Build against the captured chat link. A caller switching chats
    /// cannot silently retarget an outstanding operation.
    public func request(id: String, on phoneLink: PhoneLink) throws -> ControlMessage {
        guard let assistant = phoneLink.assistant, routes(to: assistant), let pairing = phoneLink.pairingGeneration else {
            throw ControlFailure.rule("operation binding")
        }
        return try request(id: id, pairing: pairing)
    }

    public init(request: ControlMessage) throws {
        guard request.type == .command, let value = request.value("operation") else { throw ControlFailure.rule("operation") }
        try self.init(json: value)
    }

    /// Server entry point. Supply the actual receiving assistant and the
    /// live pairing of the authenticated signer.
    public init(request: ControlMessage, assistant: LinkPublicKey, pairing: Int64) throws {
        try self.init(request: request)
        guard routes(to: assistant), request.number("pairing") == pairing else {
            throw ControlFailure.rule("operation binding")
        }
    }

    /// The authenticated link this request belongs to.
    public func routes(to assistant: LinkPublicKey) -> Bool {
        action.kind == .pick ? target.key == assistant : computer == assistant
    }
}

extension PhoneLink {
    /// The epoch assigned by pair_ok, distinct from the stream's wipe generation.
    public var pairingGeneration: Int64? {
        phase == .paired && document.pairing > 0 ? document.pairing : nil
    }
}
