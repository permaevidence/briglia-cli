#if os(macOS)
import BrigliaLink
import Foundation

/// A checked v1 delete or edit body. The caller and primary come only from
/// the admitted socket. The target is a precondition for new work inside apply.
struct HostLocalChange {
    let operation: AssistantOperation
    var computer: LinkPublicKey { operation.computer }
    private typealias Denied = MachineDirectory.Failure

    var editing: Bool { operation.action.kind == .edit }

    init?(_ bytes: Data, editing: Bool) {
        let limit = HostAssistantCreation.maximumBytes
        guard bytes.count <= limit, let json = try? LinkJSON.parse(bytes: Array(bytes), maximumBytes: limit),
              let op = try? AssistantOperation(json: json), op.action.kind == (editing ? .edit : .delete),
              AssistantProfile.isUsableExtraName(op.target.id) || (editing && op.target.isMain),
              Self.name(op).map(AssistantName.isExact) != false,
              let revision = op.revision, (1..<9_007_199_254_740_991).contains(revision) else { return nil }
        // LinkJSON already validated escapes. Reject structural whitespace
        // without changing even one byte of the name.
        var quoted = false
        var escaped = false
        for byte in bytes {
            if escaped { escaped = false }
            else if quoted && byte == 0x5c { escaped = true }
            else if byte == 0x22 { quoted.toggle() }
            else if !quoted && byte <= 0x20 { return nil }
        }
        operation = op
    }

    private static func name(_ op: AssistantOperation) -> String? {
        switch op.action {
        case .delete(let name): return name
        case .edit(let name, _): return name
        default: return nil
        }
    }

    private static func screen(_ name: String, _ target: AssistantIdentity, store: PickerService.Store) throws {
        var tokens = [name, target.id, target.generation]
        if let key = target.key { tokens.append(key.hex) }
        tokens += name.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard PickerService.safe(name, store: store),
              !tokens.contains(where: { CredentialCatalog.looksLikeCredential($0, store: store) })
        else { throw Denied.unavailable }
    }

    static func screen(_ view: ComputerDirectory, store: PickerService.Store) throws {
        _ = try ProviderAccounts.servers(store)
        for entry in view.entries { try screen(entry.name, entry.identity, store: store) }
    }

    private func screen(reply: String? = nil) throws {
        let store = try KeychainHelper.strictSnapshot()
        _ = try ProviderAccounts.servers(store)
        guard !CredentialCatalog.looksLikeCredential(operation.operationID, store: store),
              !CredentialCatalog.looksLikeCredential(computer.hex, store: store),
              PickerService.safe(operation.json.encoded(), store: store),
              reply.map({ PickerService.safe($0, store: store) }) ?? true else { throw Denied.unavailable }
        try Self.screen(Self.name(operation) ?? "", operation.target, store: store)
    }

    // Stay on the generic executor through stop, publication and recovery.
    // Only the nonblocking grant runs inside lifecycle transactions.
    func submit(_ service: AssistantLifecycle, _ source: DirectoryObservations, owner: DirectoryObservations.Owner,
                binding: HostPickerRead.Binding, live: @escaping @Sendable () -> Bool) async throws -> Data {
        let scope = binding.scope
        guard computer == source.computer, scope.computer == computer, scope.target.isMain,
              scope.target.key == computer, let revision = operation.revision else { throw Denied.stale }
        let caller = AssistantLifecycle.Caller.local(installation: binding.installationID, caller: binding.callerID)
        let revoked = AppChatSocketServer.AcceptToken()
        let access = AssistantLifecycle.Access(computer: computer, caller: caller) { candidate, key in
            guard !revoked.stopped, case .local(let installation, let id) = candidate,
                  LinkText.same(installation, binding.installationID), LinkText.same(id, binding.callerID),
                  key == scope.computer, AssistantProfile.isDefault,
                  StoragePaths.configRoot == AssistantProfile.selectedConfigRoot(),
                  StoragePaths.dataRoot == AssistantProfile.selectedDataRoot(),
                  (try? owner.check()) != nil, live() else {
                revoked.stop()
                return false
            }
            return true
        }
        try screen()
        guard try source.creationPrimary() == scope.target else { throw Denied.stale }
        try service.authorize(access)
        // No target lookup here. A committed receipt must still be readable
        // after removal, even when another generation now has the same id.
        let result = try await service.settled(operation, access: access)
        guard result.matches(operation), result.code != .revoked,
              result.revision == (result.code == .applied ? revision + 1 : nil) else { throw Denied.unavailable }
        let text = result.json.encoded()
        guard text.utf8.count <= HostAssistantCreation.maximumBytes else { throw Denied.unavailable }
        try screen(reply: text)
        try service.authorize(access)
        return Data(text.utf8)
    }
}
#endif
