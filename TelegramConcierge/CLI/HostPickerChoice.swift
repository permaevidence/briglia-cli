import BrigliaLink
import Foundation

/// One local app submission on the selected owner. The owner supplies its
/// live writer (including its own picker authorization and listing service)
/// and independently resolves the authenticated caller on every check.
/// The resolver can run under publication and settings locks. It must use
/// a read-only view, never reenter the writer or acquire those locks.
///
/// The caller grant covers submission and disclosure. App callers share
/// the writer's existing receipt namespace. Once staged, the writer retains
/// the .app intent and checks its installed service again at idle. It has
/// no durable per-caller grant. Losing the reply cannot undo admission,
/// staging or commit. Never resubmit here.
struct HostPickerChoice: Sendable {
    typealias Failure = HostPickerRequest.Failure
    static let maximumBytes = 4_096

    let currentGrant: @Sendable () throws -> HostPickerRead.Grant?
    let writer: SettingsWriter

    @MainActor
    func handle(_ input: Data, captured: HostPickerRead.Binding) async -> Result<Data, Failure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        // All pick field names and values are whitespace-free in BrigliaLink.
        // Keep legal escapes and arbitrary member order.
        guard input.count <= Self.maximumBytes, input.allSatisfy({ $0 > 0x20 }),
              let json = try? LinkJSON.parse(bytes: Array(input), maximumBytes: Self.maximumBytes),
              let operation = try? AssistantOperation(json: json), case .pick(let choice) = operation.action
        else { return .failure(.invalid) }
        guard captured.scope.matches(operation) else { return .failure(.denied) }

        let reader = HostPickerRead(currentGrant: currentGrant)
        let refusal = LocalRefusal()
        @Sendable func checkedScope() throws -> PickerService.Scope {
            if let reason = refusal.reason { throw reason }
            do { return try reader.checkedScope(captured) }
            catch { throw refusal.record(error) }
        }

        do {
            let scope = try checkedScope()
            guard let owner = writer.host, owner.isDaemon, writer.pickerService != nil,
                  try Self.safe(operation, selection: choice.selection) else { return .failure(.unavailable) }
            let access = PickerService.Access(scope: scope, authority: .app, stillValid: { _ = try checkedScope() })
            let reply = try await writer.applyPicker(operation, access: access)
            _ = try checkedScope()
            guard writer.host === owner, reply.matches(operation) else { return .failure(.denied) }
            let text = reply.json.encoded()
            guard text.utf8.count <= Self.maximumBytes,
                  try Self.safe(operation, selection: choice.selection, reply: text) else { return .failure(.unavailable) }
            let bytes = Data(text.utf8)
            _ = try checkedScope()
            return .success(bytes)
        } catch {
            if Task.isCancelled || error is CancellationError { return .failure(.cancelled) }
            return .failure(refusal.reason ?? .unavailable)
        }
    }

    // Admission and replay precede the writer's selection checks. Screen
    // decoded values before either can record an ID, and check again with
    // fresh settings after suspension. Keep storage reads out of stillValid.
    private static func safe(_ operation: AssistantOperation, selection: PickerSelection,
                             reply: String? = nil) throws -> Bool {
        let store = try KeychainHelper.strictSnapshot()
        _ = try ProviderAccounts.servers(store)
        var tokens = [operation.operationID, operation.target.id, operation.target.generation,
                      selection.provider, selection.effort.rawValue]
        if selection.provider.hasPrefix("server:") { tokens.append(String(selection.provider.dropFirst(7))) }
        if let host = selection.host { tokens.append(host.value) }
        guard !tokens.contains(where: { CredentialCatalog.looksLikeCredential($0, store: store) }),
              !CredentialCatalog.unsafeModelInput(selection.model, store: store),
              PickerService.safe(selection.model, store: store),
              PickerService.safe(operation.json.encoded(), store: store) else { return false }
        return reply.map { PickerService.safe($0, store: store) } ?? true
    }

    // The writer can turn a failed validity check into a typed result.
    // A later lookup must never restore disclosure for this submission.
    private final class LocalRefusal: @unchecked Sendable {
        private let lock = NSLock()
        private var first: Failure?
        var reason: Failure? { lock.withLock { first } }

        func record(_ error: Error) -> Failure {
            let reason: Failure
            if Task.isCancelled || error is CancellationError {
                reason = .cancelled
            } else if let failure = error as? HostPickerRead.Failure {
                switch failure {
                case .denied: reason = .denied
                case .unsupported: reason = .unsupported
                case .unavailable: reason = .unavailable
                case .cancelled: reason = .cancelled
                }
            } else if let refusal = error as? PickerService.Refusal, refusal.code == .revoked || refusal.code == .stale {
                reason = .denied
            } else {
                reason = .unavailable
            }
            return lock.withLock {
                if let first { return first }
                first = reason
                return reason
            }
        }
    }
}
