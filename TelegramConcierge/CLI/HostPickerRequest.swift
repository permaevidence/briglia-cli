import BrigliaLink
import Foundation

/// The request names a row only. The local owner captures the binding and
/// must independently refresh the authenticated grant on every lookup.
struct HostPickerRequest: Sendable {
    static let maximumBytes = 1_024

    enum Failure: Error, Equatable {
        case invalid, denied, unsupported, unavailable, cancelled
    }

    let currentGrant: @Sendable () throws -> HostPickerRead.Grant?

    @MainActor
    func handle(_ input: Data, captured: HostPickerRead.Binding) -> Result<Data, Failure> {
        // No field name or value in this grammar can contain whitespace.
        // Allow JSON escapes without requiring a particular member order.
        guard input.count <= Self.maximumBytes, input.allSatisfy({ $0 > 0x20 }),
              let json = try? LinkJSON.parse(bytes: Array(input), maximumBytes: Self.maximumBytes),
              json.members?.count == 3, json.member("v")?.integerValue == 2,
              let hex = json.member("computer")?.stringValue, let computer = try? LinkPublicKey(hex: hex),
              let row = json.member("target"), let target = try? AssistantIdentity(json: row),
              let key = target.key else { return .failure(.invalid) }

        guard computer == captured.scope.computer, target == captured.scope.target,
              target.isMain == (key == computer) else { return .failure(.denied) }

        return HostPickerRead(currentGrant: currentGrant).read(captured).mapError { failure in
            switch failure {
            case .denied: return .denied
            case .unsupported: return .unsupported
            case .unavailable: return .unavailable
            case .cancelled: return .cancelled
            }
        }
    }
}
