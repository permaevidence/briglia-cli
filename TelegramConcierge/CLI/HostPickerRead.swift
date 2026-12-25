import BrigliaLink
import Foundation

/// Read the selected profile after local caller authentication. The captured
/// binding is a precondition only. The owner must independently return a fresh
/// grant for the authenticated caller and the registered, selected assistant
/// on every lookup, or nil if either is no longer admitted.
struct HostPickerRead: Sendable {
    struct Binding: Sendable {
        let installationID: String
        let callerID: String
        let scope: PickerService.Scope
    }

    struct Grant: Sendable {
        let binding: Binding
        let features: Set<String>
    }

    enum Failure: Error, Equatable {
        case denied, unsupported, unavailable, cancelled
    }

    let currentGrant: @Sendable () throws -> Grant?

    func checkedScope(_ captured: Binding) throws -> PickerService.Scope {
        try Task.checkCancellation()
        guard let grant = try currentGrant() else { throw Failure.denied }
        guard grant.features.contains(AssistantDiscovery.computer),
              grant.features.contains(AssistantDiscovery.picker) else { throw Failure.unsupported }
        let local = grant.binding
        let scope = local.scope
        guard !local.installationID.isEmpty, !local.callerID.isEmpty,
              LinkText.same(local.installationID, captured.installationID),
              LinkText.same(local.callerID, captured.callerID),
              scope == captured.scope, let key = scope.target.key,
              scope.target.isMain == (key == scope.computer),
              LinkText.same(scope.target.id, AssistantProfile.selectedName),
              StoragePaths.configRoot == AssistantProfile.selectedConfigRoot(),
              StoragePaths.dataRoot == AssistantProfile.selectedDataRoot() else { throw Failure.denied }
        try Task.checkCancellation()
        return scope
    }

    @MainActor
    func read(_ captured: Binding) -> Result<Data, Failure> {
        do {
            let scope = try checkedScope(captured)
            let service = PickerService(current: { try? checkedScope(captured) }, authorized: { candidate, authority in
                authority == .app && candidate == scope && (try? checkedScope(captured)) == candidate
            }, fetch: { _, _ in nil }, pairingValid: { _ in false })
            let access = PickerService.Access(scope: scope, authority: .app, stillValid: { try Task.checkCancellation() })
            let snapshot = try service.snapshot(access)
            guard snapshot.context.computer == captured.scope.computer,
                  snapshot.context.target == captured.scope.target else { throw Failure.denied }
            // PickerSnapshot enforces the compact 20,000-byte limit. Recheck
            // the local binding after encoding, immediately before handoff.
            let bytes = Data(snapshot.json.encoded().utf8)
            _ = try checkedScope(captured)
            return .success(bytes)
        } catch {
            if Task.isCancelled || error is CancellationError { return .failure(.cancelled) }
            if let failure = error as? Failure { return .failure(failure) }
            if let refusal = error as? PickerService.Refusal, refusal.code == .stale || refusal.code == .revoked {
                return .failure(.denied)
            }
            return .failure(.unavailable)
        }
    }
}
