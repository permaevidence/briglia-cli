import BrigliaLink
import Foundation

/// The authenticated computer is supplied independently of the request.
/// Used by the AI choice, on extras too, and by connecting an assistant.
/// Changes to the assistants themselves have AssistantLifecycle.Journal.
/// Different signers or pairing generations are different namespaces even
/// when the links belong to the same physical phone.
struct PhoneOperationGuard: Sendable {
    typealias Entry = PhoneOperationStore.Entry
    typealias Denied = PhonePrivateFile.Unknown
    let computer: LinkPublicKey
    let store: PhoneOperationStore

    struct Binding: Sendable {
        let slot: String
        let body: String
        let operation: AssistantOperation

        init(_ key: PhoneEnrollmentKey, computer: LinkPublicKey) throws {
            guard key.computer == computer, key.caller != computer,
                  (1...9_007_199_254_740_991).contains(key.pairing), key.contents.count <= 8192 else { throw Denied() }
            let op = try AssistantOperation(json: LinkJSON.parse(bytes: Array(key.contents), maximumBytes: 8192))
            guard op.computer == computer, op.operationID.utf8.elementsEqual(key.operationID.utf8),
                  key.contents.elementsEqual(op.json.encoded().utf8) else { throw Denied() }
            let fields: [LinkJSON] = [.string(key.caller.hex), .integer(key.pairing),
                                      .string(computer.hex), .string(op.operationID)]
            slot = RuntimeFS.sha256(Data(LinkJSON.array(fields).encoded().utf8))
            body = RuntimeFS.sha256(key.contents)
            operation = op
        }
    }

    /// Only the first admission may create a journal entry. For a retry
    /// require the owner's existing receipt under its normal serialization.
    /// A crash between these two writes can strand an ID. Missing, evicted
    /// or differently scoped receipts never authorize executing it again.
    enum Admission: Equatable, Sendable { case first, retry, conflict, uncertain }

    private func bind(_ operation: AssistantOperation, context: PhoneRequestContext,
                      journal: String, current: () -> Bool) throws -> Admission {
        let key = PhoneEnrollmentKey(caller: context.device, pairing: context.pairingGeneration,
                                     computer: operation.computer, operationID: operation.operationID,
                                     contents: Data(operation.json.encoded().utf8))
        let binding = try Binding(key, computer: computer)
        try store.activation?.require(key, context)
        func allowed() -> Bool {
            !Task.isCancelled && context.wipeGeneration >= 0 && context.validity.isValid && current()
        }
        let scope = RuntimeFS.sha256(Data(journal.utf8))
        guard allowed() else { throw PhoneRequestValidity.Revoked() }
        // Keep the handler's grant resolver outside the file transaction.
        // The live store separately rechecks its original request using
        // nonblocking admission. The binding confers no authority.
        let admission: Admission = try store.update(binding.slot, current: { !Task.isCancelled }) { saved in
            if let saved {
                guard saved.body == binding.body else { return (.conflict, nil) }
                guard saved.state == .journal, saved.scope == scope else { return (.uncertain, nil) }
                return (.retry, nil)
            }
            return (.first, Entry(slot: binding.slot, body: binding.body, scope: scope, state: .journal))
        }
        guard allowed() else { throw PhoneRequestValidity.Revoked() }
        return admission
    }

    func picker(_ op: AssistantOperation, access: PickerService.Access, service: PickerService) async throws -> Admission {
        guard case .pick = op.action, let context = access.phoneContext, access.scope.computer == computer,
              access.scope.matches(op), let id = PickerIntent(op, authority: access.authority).receiptID(for: op)
        else { throw Denied() }
        return try bind(op, context: context, journal: id) {
            (try? access.stillValid()) != nil && (try? service.checkGrant(access)) != nil
        }
    }

    static func pickerReplay(_ request: PreparedChange, in document: SettingsPendingStore.Document) -> SettingsCommitResult {
        let receipt = SettingsCallerRequests.lookup(request.id, in: document)
        guard let digest = receipt.digest, receipt.state != "unknown", receipt.state != "uncertain" else {
            return .pickerRefusal(.unavailable)
        }
        guard digest == request.requestDigest else { return .pickerRefusal(.conflict) }
        return SettingsCallerRequests.duplicateResult(receipt)
    }
}

/// Make one instance per authenticated enrollment request. Only an instance
/// that returned reserved may commit, once. Losing that in-memory right
/// leaves the durable started entry in place indefinitely.
final class DurablePhoneEnrollmentLedger: PhoneEnrollmentLedger, @unchecked Sendable {
    private typealias Binding = PhoneOperationGuard.Binding
    private typealias Entry = PhoneOperationStore.Entry
    private typealias Denied = PhonePrivateFile.Unknown
    private let operations: PhoneOperationGuard
    private let context: PhoneRequestContext
    private let begins: @Sendable () -> Void
    private let lock = NSLock()
    private var reservation: Entry?
    private var attempted = false

    init(operations: PhoneOperationGuard, context: PhoneRequestContext, begins: @escaping @Sendable () -> Void = {}) {
        self.operations = operations
        self.context = context
        self.begins = begins
    }

    private func validated(_ key: PhoneEnrollmentKey) throws -> Binding {
        let binding = try Binding(key, computer: operations.computer)
        try operations.store.activation?.require(key, context)
        guard key.caller == context.device, key.pairing == context.pairingGeneration,
              context.wipeGeneration >= 0, context.validity.isValid,
              case .enroll(let device) = binding.operation.action,
              device != key.caller, binding.operation.target.key != key.caller else { throw Denied() }
        return binding
    }

    // Replacement does not free the logical ID. Fence an in-flight commit
    // across import/wipe even if the public pairing is unchanged.
    private func scope(_ binding: Binding) throws -> String {
        let url = operations.store.root.appendingPathComponent(ReplacementEpoch.fileName)
        let bytes = try PhonePrivateFile.read(url, limit: 32)
        let epoch: Int
        if let bytes {
            guard let value = Int(String(decoding: bytes.dropLast(), as: UTF8.self)), value > 0,
                  bytes.elementsEqual("\(value)\n".utf8) else { throw Denied() }
            epoch = value
        } else { epoch = 0 }
        return RuntimeFS.sha256(Data("\(binding.slot)/\(binding.body)/\(context.wipeGeneration)/\(epoch)".utf8))
    }

    /// Reconstruct the entire public reply from the verified operation.
    /// The coordinator never advances revision on enrollment and can only
    /// commit these three decisions. A collision is not a commit.
    private func outcome(_ binding: Binding, _ entry: Entry) throws -> AssistantOperationResult {
        let op = binding.operation
        switch entry.state {
        case .unavailable: return try .init(for: op, code: .unavailable)
        case .stale: return try .init(for: op, code: .stale)
        case .applied:
            guard let hex = entry.resolved, case .enroll(let device) = op.action else { throw Denied() }
            let target = try AssistantIdentity(id: op.target.id, generation: op.target.generation, key: LinkPublicKey(hex: hex))
            _ = try LinkAssociation(computer: op.computer, mainPhone: context.device,
                                    mainPairing: context.pairingGeneration, target: target, device: device)
            return try .init(for: op, code: .applied, resolved: target, revision: op.revision)
        case .started, .journal: throw Denied()
        }
    }

    func claim(_ key: PhoneEnrollmentKey, current: () -> Bool) throws -> PhoneEnrollmentClaim {
        guard current(), lock.try() else { throw Denied() }
        defer { lock.unlock() }
        let binding = try validated(key)
        var proposed: Entry?
        let answer: PhoneEnrollmentClaim = try operations.store.update(binding.slot, current: {
            self.context.validity.isValid && current()
        }) { saved in
            // Not before: a store in use can be asked for again.
            let first = !attempted
            attempted = true
            begins()
            if let saved {
                guard saved.body == binding.body else { return (.conflict, nil) }
                guard saved.state != .started else { return (.uncertain, nil) }
                return (.replay(try outcome(binding, saved)), nil)
            }
            guard first else { throw Denied() }
            proposed = try Entry(slot: binding.slot, body: binding.body, scope: scope(binding), state: .started)
            return (.reserved, proposed)
        }
        if let proposed { reservation = proposed }
        return answer
    }

    func commit(_ key: PhoneEnrollmentKey, result: AssistantOperationResult, current: () -> Bool) throws {
        guard lock.try() else { throw Denied() }
        defer { lock.unlock() }
        guard let held = reservation else { throw Denied() }
        let binding = try validated(key)
        guard held.slot == binding.slot, held.body == binding.body, result.matches(binding.operation),
              let state = Entry.State(rawValue: result.code.rawValue) else { throw Denied() }
        let final = Entry(slot: held.slot, body: held.body, scope: held.scope, state: state,
                          resolved: state == .applied ? result.target.key?.hex : nil)
        guard try outcome(binding, final).json == result.json else { throw Denied() }
        try operations.store.update(binding.slot, current: {
            self.context.validity.isValid && current()
        }) { saved -> (Void, Entry?) in
            // As in the claim.
            reservation = nil
            guard let saved, saved.json == held.json, try scope(binding) == held.scope else { throw Denied() }
            return ((), final)
        }
    }
}
