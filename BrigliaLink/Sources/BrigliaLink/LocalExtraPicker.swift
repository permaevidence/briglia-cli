#if os(macOS) && SWIFT_PACKAGE
import Foundation

// Only the Mac CLI can supply these local values. The public decoders and
// control constructors still require a keyed picker target.
private extension AssistantIdentity {
    func checkLocalExtra(computer: LinkPublicKey) throws {
        try check(computer: computer)
        guard !isMain, key == nil, generation.utf8.count == 36,
              UUID(uuidString: generation)?.uuidString.lowercased() == generation
        else { throw ControlFailure.rule("local picker target") }
    }
}

extension PickerBasis {
    package init(localExtraComputer computer: LinkPublicKey, target: AssistantIdentity, basis: String) throws {
        try target.checkLocalExtra(computer: computer)
        guard LinkHex.isLowerHex(basis, count: 64) else { throw ControlFailure.rule("picker basis") }
        self.computer = computer
        self.target = target
        self.basis = basis
    }
}

extension AssistantOperation {
    package init(localExtraComputer computer: LinkPublicKey, target: AssistantIdentity,
                 operationID: String, choice: Choice) throws {
        try target.checkLocalExtra(computer: computer)
        guard LinkText.isToken(operationID, maximumBytes: 64) else { throw ControlFailure.shape("op_id") }
        self.operationID = operationID
        self.computer = computer
        self.target = target
        self.revision = nil
        self.action = .pick(choice)
    }
}

extension AssistantOperationResult {
    package init(localExtraComputer computer: LinkPublicKey, target: AssistantIdentity,
                 for operation: AssistantOperation, code: Code) throws {
        try target.checkLocalExtra(computer: computer)
        guard case .pick = operation.action, operation.revision == nil,
              operation.computer == computer, operation.target == target
        else { throw ControlFailure.rule("local picker result") }
        self.operationID = operation.operationID
        self.kind = .pick
        self.computer = computer
        self.target = target
        self.revision = nil
        self.code = code
        guard matches(operation) else { throw ControlFailure.rule("result correlation") }
    }
}
#endif
