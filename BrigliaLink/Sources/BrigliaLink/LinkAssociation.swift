/// The immutable binding of a phone's extra link to its authenticated main
/// link. The two pairing epochs are independent. Neither is a wipe counter.
public struct LinkAssociation: Sendable, Equatable {
    public let computer: LinkPublicKey
    public let mainPhone: LinkPublicKey
    public let mainPairing: Int64
    /// A resolved extra identity, including its assistant public key.
    public let target: AssistantIdentity
    public let device: LinkPublicKey

    public init(computer: LinkPublicKey, mainPhone: LinkPublicKey, mainPairing: Int64,
                target: AssistantIdentity, device: LinkPublicKey) throws {
        guard !target.isMain, let assistant = target.key, AssistantFields.positive(mainPairing),
              Set([computer, mainPhone, assistant, device]).count == 4 else {
            throw ControlFailure.rule("link association")
        }
        self.computer = computer
        self.mainPhone = mainPhone
        self.mainPairing = mainPairing
        self.target = target
        self.device = device
    }

    /// Supply the authenticated signer and its current record on main.
    /// The request alone cannot identify or authorize the requesting phone.
    public init(request: ControlMessage, result: AssistantOperationResult, main: LinkDevice) throws {
        let operation = try AssistantOperation(request: request, assistant: result.computer, pairing: main.pairingGeneration)
        guard main.association == nil, case .enroll(let device) = operation.action,
              result.matches(operation), result.code == .applied else { throw ControlFailure.rule("enrollment") }
        try self.init(computer: result.computer, mainPhone: main.key, mainPairing: main.pairingGeneration,
                      target: result.target, device: device)
    }

    private var json: LinkJSON {
        .object([.text("computer", computer.hex), .text("mainPhone", mainPhone.hex), .number("mainPairing", mainPairing),
                 .init("target", target.json), .text("device", device.hex)])
    }

    // Replace a required scalar (pairing or digest) with a closed record.
    // Losing an association field cannot make this a standalone pairing.
    func bound(_ value: LinkJSON) -> LinkJSON {
        .object([.init("value", value), .init("association", json)])
    }

    static func decodeField(_ record: LinkRecord, _ field: String) throws -> (LinkJSON, Self?) {
        guard let stored = record.maybe(field) else { throw LinkRecord.Failure() }
        guard stored.members != nil else { return (stored, nil) }
        var wrapper = try AssistantFields(stored)
        let value = try wrapper.require("value")
        var fields = try AssistantFields(wrapper.require("association"))
        let association = try Self(computer: fields.key("computer"), mainPhone: fields.key("mainPhone"),
                                   mainPairing: fields.number("mainPairing"), target: AssistantIdentity(json: fields.require("target")),
                                   device: fields.key("device"))
        try fields.finish()
        try wrapper.finish()
        return (value, association)
    }
}

/// Read-only projection of main's pairing file. The host must authenticate
/// the computer key and read that computer's file under the same lock.
/// Legacy files carry no computer key. No offer or secret hash is exported.
public struct MainMembership: Sendable {
    public struct Removal: Sendable {
        public let at: Int64
        public let erase: Bool
    }

    public let computer: LinkPublicKey
    public let wipe: Int64
    /// Active signer to immutable pairing epoch. Absence never grants access.
    public let active: [LinkPublicKey: Int64]
    /// Bounded retirement history, including phones that left themselves.
    public let retired: Set<LinkPublicKey>
    /// Recorded removals, subject to the existing retention and pruning rules.
    public let removed: [LinkPublicKey: Removal]

    public init(computer: LinkPublicKey, pairings bytes: [UInt8]) throws {
        let document = try PairingsDocument(bytes: bytes)
        guard document.pending?.association == nil, document.devices.allSatisfy({ $0.association == nil }) else {
            throw LinkRecord.Failure()
        }
        self.computer = computer
        wipe = document.wipe
        var active: [LinkPublicKey: Int64] = [:]
        for record in document.devices {
            let key = try LinkPublicKey(hex: record.key)
            guard key != computer else { throw LinkRecord.Failure() }
            active[key] = record.pairing
        }
        self.active = active
        retired = try Set(document.retired.map { try LinkPublicKey(hex: $0) })
        guard !retired.contains(computer), Int64(retired.count + active.count) <= document.pairings else {
            throw LinkRecord.Failure()
        }
        var removed: [LinkPublicKey: Removal] = [:]
        for record in document.removed {
            removed[try LinkPublicKey(hex: record.key)] = Removal(at: record.at, erase: record.erase)
        }
        self.removed = removed
    }
}

/// Supply a fresh view under cross-process coordination for every use.
/// Resolve the current extra independently of the stored association.
public struct DelegationAuthority: Sendable {
    public let main: MainMembership
    public let target: AssistantIdentity

    public init(main: MainMembership, target: AssistantIdentity) {
        self.main = main
        self.target = target
    }

    public func allows(_ association: LinkAssociation) -> Bool {
        main.computer == association.computer && target == association.target
            && main.active[association.mainPhone] == association.mainPairing
    }
}
