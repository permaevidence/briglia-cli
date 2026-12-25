import BrigliaLink
import Foundation

/// One authenticated local session on the selected daemon's existing writer.
/// The caller must retire this endpoint when that owner or session ends,
/// supply the binding independently of request bytes and authorize each
/// delivery again. The synchronous resolver must be fresh and read-only
/// under publication and settings locks. Neither callback should retain
/// the daemon. Only listings use fetch. Choices use the installed service.
/// After submission a choice can settle even if the reply is lost. Never
/// retry here or infer the outcome from a missing reply.
@MainActor
final class HostPickerOwner {
    typealias Failure = HostPickerRequest.Failure
    typealias CurrentGrant = @Sendable () throws -> HostPickerRead.Grant?

    enum Operation: Sendable {
        case read, list, choose

        var maximumBytes: Int {
            switch self {
            case .read: return HostPickerRequest.maximumBytes
            case .list: return HostPickerListing.maximumBytes
            case .choose: return HostPickerChoice.maximumBytes
            }
        }
    }

    private let writer: SettingsWriter
    private weak var host: SettingsOwnerHost?
    private let captured: HostPickerRead.Binding
    private let currentGrant: CurrentGrant
    private let fetch: PickerService.Fetch

    init(writer: SettingsWriter, captured: HostPickerRead.Binding,
         currentGrant: @escaping CurrentGrant, fetch: @escaping PickerService.Fetch) {
        self.writer = writer
        host = writer.host
        self.captured = captured
        self.currentGrant = currentGrant
        self.fetch = fetch
    }

    private func checkOwner() throws {
        try Task.checkCancellation()
        guard let host, writer.host === host, host.isDaemon, let service = writer.pickerService,
              writer.gate.admissionClosedReason == nil, host.admissionRefusal() == nil,
              host.switchRefusal() == nil else { throw Failure.unavailable }
        try service.check(.init(scope: captured.scope, authority: .app))
    }

    // Pin one submission through final delivery. The writer also calls
    // this resolver synchronously on the main actor under its locks.
    // Inspect the attachment without reentering the service.
    private func choiceGrant() -> CurrentGrant {
        let attachment = writer.pickerAttachment
        return { [self, currentGrant] in
            guard let grant = try currentGrant() else { return nil }
            return try MainActor.assumeIsolated {
                guard self.host != nil, self.writer.host === self.host else { return nil }
                // Preserve the missing-service error even when detected
                // before the final owner check.
                guard self.writer.pickerService != nil else { throw HostPickerRead.Failure.unavailable }
                return self.writer.pickerAttachment === attachment ? grant : nil
            }
        }
    }

    func handle(_ operation: Operation, _ input: Data) async -> Result<Data, Failure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard input.count <= operation.maximumBytes else { return .failure(.invalid) }
        do {
            let resolve = operation == .choose ? choiceGrant() : currentGrant
            try checkOwner()
            let reply: Result<Data, Failure>
            switch operation {
            case .read:
                reply = HostPickerRequest(currentGrant: currentGrant).handle(input, captured: captured)
            case .list:
                // Even a detach followed by reattachment invalidates this lookup.
                let ticket = writer.renameAdmission.ticket()
                let listing = HostPickerListing(currentGrant: currentGrant, fetch: fetch)
                reply = await listing.handle(input, captured: captured)
                try Task.checkCancellation()
                guard ticket.current else { return .failure(.unavailable) }
            case .choose:
                let choice = HostPickerChoice(currentGrant: resolve, writer: writer)
                reply = await choice.handle(input, captured: captured)
            }
            try Task.checkCancellation()
            guard case .success = reply else { return reply }
            try checkOwner()
            _ = try HostPickerRead(currentGrant: resolve).checkedScope(captured)
            return reply
        } catch {
            if Task.isCancelled || error is CancellationError { return .failure(.cancelled) }
            if let failure = error as? Failure { return .failure(failure) }
            if let failure = error as? HostPickerRead.Failure {
                switch failure {
                case .denied: return .failure(.denied)
                case .unsupported: return .failure(.unsupported)
                case .unavailable: return .failure(.unavailable)
                case .cancelled: return .failure(.cancelled)
                }
            }
            if let refusal = error as? PickerService.Refusal, refusal.code == .stale || refusal.code == .revoked {
                return .failure(.denied)
            }
            return .failure(.unavailable)
        }
    }
}
