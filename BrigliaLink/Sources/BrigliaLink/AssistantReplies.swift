/// A secret-free outcome, suitable for a numbered reply and for replay.
public struct AssistantOperationResult: Sendable, Equatable {
    public enum Code: String, Sendable {
        case applied, pending, stale, conflict, unavailable, invalid, busy, revoked, failed, expired
        case nameTaken = "name_taken"
        case characterTaken = "character_taken"
        case stopFailed = "stop_failed"
        case updateHost = "update_host"
        /// The assistant still runs the version from before an update.
        case restartFirst = "restart_first"
        case full
        public var ok: Bool { self == .applied || self == .pending }
    }

    public let operationID: String
    public let kind: AssistantOperation.Kind
    public let computer: LinkPublicKey
    public let target: AssistantIdentity
    public let revision: Int64?
    public let code: Code

    private init(operationID: String, kind: AssistantOperation.Kind, computer: LinkPublicKey,
                 target: AssistantIdentity, revision: Int64?, code: Code) throws {
        try target.check(computer: computer)
        guard LinkText.isToken(operationID, maximumBytes: 64),
              code != .pending || kind == .pick,
              (kind == .pick || !code.ok) ? revision == nil : revision.map(AssistantFields.positive) == true else {
            throw ControlFailure.rule("operation result")
        }
        switch kind {
        case .create where code.ok == target.isMain,
             .delete where target.isMain,
             .enroll where target.isMain || (code.ok && target.key == nil),
             .pick where target.key == nil:
            throw ControlFailure.rule("result target")
        default: break
        }
        self.operationID = operationID
        self.kind = kind
        self.computer = computer
        self.target = target
        self.revision = revision
        self.code = code
    }

    /// Creation returns the new identity. Enrollment may resolve an
    /// unknown public key. All other outcomes echo the original target.
    public init(for operation: AssistantOperation, code: Code, resolved: AssistantIdentity? = nil,
                revision: Int64? = nil) throws {
        try self.init(operationID: operation.operationID, kind: operation.action.kind, computer: operation.computer,
                      target: resolved ?? operation.target, revision: revision, code: code)
        guard matches(operation) else { throw ControlFailure.rule("result correlation") }
    }

    public func matches(_ operation: AssistantOperation) -> Bool {
        guard operationID == operation.operationID, kind == operation.action.kind, computer == operation.computer else { return false }
        if let revision, let previous = operation.revision {
            guard kind == .enroll ? revision >= previous : revision > previous else { return false }
        }
        if code.ok && kind == .create { return target.generation != operation.target.generation }
        if code.ok && kind == .enroll && operation.target.key == nil {
            return target.id == operation.target.id && target.generation == operation.target.generation
        }
        return target == operation.target
    }

    public var json: LinkJSON {
        var fields: [LinkJSON.Member] = [
            .number("v", kind.version), .text("action", kind.rawValue), .text("op_id", operationID),
            .text("computer", computer.hex), .init("target", target.json), .text("code", code.rawValue),
        ]
        if let revision { fields.append(.number("revision", revision)) }
        return .object(fields)
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        let kind: AssistantOperation.Kind = try f.word("action")
        guard try f.number("v") == kind.version else { throw ControlFailure.shape("v") }
        let revision: Int64? = json.member("revision") == nil ? nil : try f.number("revision")
        try self.init(operationID: f.string("op_id"), kind: kind, computer: f.key("computer"),
                      target: AssistantIdentity(json: f.require("target")), revision: revision, code: f.word("code"))
        try f.finish()
    }

    public func reply(to request: ControlMessage) throws -> ControlMessage {
        guard let id = request.requestID, let pairing = request.number("pairing"),
              try matches(AssistantOperation(request: request)) else { throw ControlFailure.rule("result correlation") }
        return try ControlMessage(.providerResult, [
            .text("id", id), .flag("ok", code.ok), .text("code", code.rawValue),
            .number("pairing", pairing), .init("operation", json),
        ])
    }

    init(message: ControlMessage) throws {
        guard message.type == .providerResult, let value = message.value("operation") else { throw ControlFailure.rule("operation result") }
        try self.init(json: value)
        guard message.flag("ok") == code.ok, LinkText.same(message.text("code"), code.rawValue) else {
            throw ControlFailure.rule("result code")
        }
    }

    public init(reply: ControlMessage, for request: ControlMessage, assistant: LinkPublicKey, pairing: Int64) throws {
        try self.init(message: reply)
        let operation = try AssistantOperation(request: request, assistant: assistant, pairing: pairing)
        guard request.requestID == reply.requestID, reply.number("pairing") == pairing,
              matches(operation) else { throw ControlFailure.rule("result correlation") }
    }
}

/// A short-lived offer for one enrollment. Only transmit the resulting
/// secret control via AssistantLink.unnumbered to the original requester.
public enum AssistantEnrollment {
    public static func grant(for request: ControlMessage, result: AssistantOperationResult,
                             offer: PairingOffer, now: LinkTime) throws -> ControlMessage {
        let operation = try AssistantOperation(request: request)
        guard let id = request.requestID, let pairing = request.number("pairing"), case .enroll(let device) = operation.action,
              result.matches(operation), result.code == .applied, offer.assistant == result.target.key,
              validTime(offer, now) else { throw ControlFailure.rule("grant binding") }
        let grant = LinkJSON.object([
            .init("result", result.json), .number("pairing", pairing), .text("device", device.hex),
            .text("offer", try offer.payload()),
        ])
        return try ControlMessage(.state, [.text("id", id), .number("v", 1), .init("sections", .object([])), .init("grant", grant)])
    }

    private static func validTime(_ offer: PairingOffer, _ now: LinkTime) -> Bool {
        offer.expiresAt > now.seconds && offer.expiresAt <= now.seconds + PairingOffer.lifetimeSeconds
    }

    static func parse(_ message: ControlMessage) throws -> (AssistantOperationResult, Int64, LinkPublicKey, PairingOffer) {
        guard message.type == .state, message.number("v") == 1, message.value("sections")?.members?.isEmpty == true,
              let value = message.value("grant") else { throw ControlFailure.rule("grant") }
        var f = try AssistantFields(value)
        let result = try AssistantOperationResult(json: f.require("result"))
        let pairing = try f.number("pairing")
        let device = try f.key("device")
        let payload = try f.string("offer")
        try f.finish()
        guard result.kind == .enroll, result.code == .applied, AssistantFields.positive(pairing),
              payload.utf8.count <= PairingOffer.maximumPayloadBytes, let offer = try? PairingOffer(payload: payload),
              offer.assistant == result.target.key, device != result.computer, device != offer.assistant else {
            throw ControlFailure.rule("grant")
        }
        return (result, pairing, device, offer)
    }

    /// The caller supplies the live channel context and consumes the
    /// outstanding id once. A replay cannot be detected by a stateless codec.
    public static func offer(in message: ControlMessage, for request: ControlMessage, result: AssistantOperationResult,
                             main: LinkPublicKey, pairing: Int64, now: LinkTime) throws -> PairingOffer {
        let (receipt, epoch, device, offer) = try parse(message)
        let operation = try AssistantOperation(request: request, assistant: main, pairing: pairing)
        guard case .enroll(let expected) = operation.action, device == expected,
              request.requestID == message.requestID, epoch == pairing,
              receipt == result, result.matches(operation), validTime(offer, now) else { throw ControlFailure.rule("grant binding") }
        return offer
    }
}
