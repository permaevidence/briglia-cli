import BrigliaLink
import Foundation

/// One inner host query. The owner supplies both the authenticated caller's
/// live grant resolver and the fetch implementation independently of the input.
struct HostPickerListing: Sendable {
    typealias Failure = HostPickerRequest.Failure
    static let maximumBytes = 2_048

    let currentGrant: @Sendable () throws -> HostPickerRead.Grant?
    let fetch: PickerService.Fetch

    @MainActor
    func handle(_ input: Data, captured: HostPickerRead.Binding) async -> Result<Data, Failure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        // The typed decoder requires integer v2, a keyed target and exactly
        // the query members. None of their names or values admit whitespace.
        guard input.count <= Self.maximumBytes, input.allSatisfy({ $0 > 0x20 }),
              let json = try? LinkJSON.parse(bytes: Array(input), maximumBytes: Self.maximumBytes),
              let query = try? PickerHostQuery(json: json) else { return .failure(.invalid) }
        guard query.context.computer == captured.scope.computer,
              query.context.target == captured.scope.target else { return .failure(.denied) }

        let reader = HostPickerRead(currentGrant: currentGrant)
        let refusal = LocalRefusal()
        @Sendable func resolve() -> PickerService.Scope? {
            do { return try reader.checkedScope(captured) }
            catch {
                refusal.record(error)
                return nil
            }
        }

        guard let scope = resolve() else { return .failure(refusal.reason ?? .unavailable) }
        let service = PickerService(current: resolve, authorized: { candidate, authority in
            authority == .app && candidate == scope && resolve() == candidate
        }, fetch: fetch, pairingValid: { _ in false })
        let access = PickerService.Access(scope: scope, authority: .app)
        let hosts = await service.hosts(query, access: access)
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if let reason = refusal.reason { return .failure(reason) }
        guard let hosts, hosts.query == query else { return .failure(.unavailable) }
        let bytes = Data(hosts.json.encoded().utf8)
        guard bytes.count <= 20_000 else { return .failure(.unavailable) }
        guard resolve() == scope else { return .failure(refusal.reason ?? .denied) }
        return .success(bytes)
    }

    // The service can translate a lost scope into a public stale-basis
    // reply. Keep the local failure even if the grant returns before delivery.
    private final class LocalRefusal: @unchecked Sendable {
        private let lock = NSLock()
        private var first: Failure?
        var reason: Failure? { lock.withLock { first } }

        func record(_ error: Error) {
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
            lock.withLock { if first == nil { first = reason } }
        }
    }
}
