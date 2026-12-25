import BrigliaLink
import Foundation

/// One local submission at the running primary. The session bridge must
/// authenticate the installation and caller independently of the bytes,
/// capture their selected keyed primary and bind currentGrant to that exact
/// session. Supply the owner's prepared DirectoryObservations.lifecycle()
/// and its live writer. A socket request may supply its own scoped picker
/// when that writer has none. Never publish that fallback on the writer.
///
/// The bridge owns writer admission and exclusion through completion. Do
/// not hold a settings commit token across apply (first enrollment needs
/// an idle writer). Pin the owner, registration and picker for that lifetime,
/// account for the work through shutdown, and permanently revoke the grant
/// on disconnect, replacement, lost admission or shutdown. Serialize loss
/// of authority with publication. Reauthorize at actual delivery as well.
/// A lost reply can follow commit. Only an independently authorized replay
/// with the same caller, ID and body can reconcile it.
///
/// currentGrant and picker authorization run on workers under registry and
/// publication locks. They must be fresh, synchronous, nonblocking local
/// checks, without actor hops, settings reads or reentry into the directory,
/// identity or writer locks. They must work with a provisional roster.
@MainActor
struct HostAssistantCreation {
    typealias Failure = HostPickerRequest.Failure
    typealias CurrentGrant = @Sendable () throws -> HostPickerRead.Grant?
    nonisolated static let maximumBytes = 4_096

    private let owner: DirectoryObservations.Owner
    private let lifecycle: AssistantLifecycle
    private let writer: SettingsWriter
    private let attachment: SettingsWriter.PickerAttachment
    private let localPicker: PickerService?
    private let currentGrant: CurrentGrant

    init(owner: DirectoryObservations.Owner, lifecycle: AssistantLifecycle, writer: SettingsWriter,
         localPicker: PickerService? = nil,
         currentGrant: @escaping CurrentGrant) {
        self.owner = owner
        self.lifecycle = lifecycle
        self.writer = writer
        attachment = writer.pickerAttachment
        self.localPicker = localPicker
        self.currentGrant = currentGrant
    }

    // Shared wire checks only. The owner must repeat these checks before
    // admission, even for requests already checked by the local command.
    nonisolated static func request(_ input: Data, scope: PickerService.Scope) throws -> AssistantOperation {
        let op = try decode(input)
        guard AssistantProfile.isDefault, scope.target.isMain, scope.target.key == scope.computer,
              scope.matches(op) else { throw Failure.denied }
        return op
    }

    nonisolated static func decode(_ input: Data) throws -> AssistantOperation {
        guard input.count <= Self.maximumBytes, Self.compact(input),
              let json = try? LinkJSON.parse(bytes: Array(input), maximumBytes: Self.maximumBytes),
              let op = try? AssistantOperation(json: json), case .create(let name, _, _) = op.action,
              AssistantName.isExact(name), let revision = op.revision,
              // The next revision must also fit a Link integer.
              (1..<9_007_199_254_740_991).contains(revision) else { throw Failure.invalid }
        return op
    }

    nonisolated static func accepts(_ reply: AssistantOperationResult, for op: AssistantOperation) -> Bool {
        guard case .create = op.action, let revision = op.revision,
              reply.matches(op), reply.code != .revoked else { return false }
        // matches requires a new generation on success and the original
        // keyed primary on refusal. Only the owner can prove roster freshness.
        if reply.code != .applied { return reply.revision == nil }
        return reply.revision == revision + 1 && reply.target.key == nil &&
            AssistantProfile.isUsableExtraName(reply.target.id) &&
            MachineDirectory.validGeneration(reply.target.generation)
    }

    /// The displayed AI is a precondition supplied separately from the
    /// operation. Never substitute a new picker read for that choice.
    /// The transport owns caller admission, lifetime and settings exclusion.
    func handleBound(_ input: Data, captured: HostPickerRead.Binding,
                     draft: PickerService.CreationDraft) async -> Result<Data, Failure> {
        await submit(input, captured: captured, draft: draft)
    }

    // Compatibility for the original injected fixtures only.
    func handle(_ input: Data, captured: HostPickerRead.Binding) async -> Result<Data, Failure> {
        await submit(input, captured: captured, draft: nil)
    }

    private func submit(_ input: Data, captured: HostPickerRead.Binding,
                        draft: PickerService.CreationDraft?) async -> Result<Data, Failure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let scope = captured.scope
        let attempt = Attempt(owner: owner, captured: captured, currentGrant: currentGrant)
        do {
            let op = try Self.request(input, scope: scope)
            if let draft {
                guard draft.context.computer == scope.computer, draft.context.target == scope.target
                else { throw Failure.denied }
            }
            let picker = try attempt.bind(installedPicker())
            let app = PickerService.Access(scope: scope, authority: .app, stillValid: { try attempt.check() })
            let caller = AssistantLifecycle.Caller.local(installation: captured.installationID, caller: captured.callerID)
            let access = AssistantLifecycle.Access(computer: scope.computer, caller: caller) { candidate, computer in
                guard case .local(let installation, let id) = candidate, computer == scope.computer,
                      LinkText.same(installation, captured.installationID), LinkText.same(id, captured.callerID)
                else { return attempt.deny() }
                do {
                    try attempt.check()
                    try picker.checkGrant(app)
                    return true
                } catch { return attempt.deny() }
            }

            var service = lifecycle
            let choose = picker.creationChoice(access: app, for: access, draft: draft)
            service.choose = { operation, caller in
                let selection = try await choose(operation, caller)
                // Preparation may have suspended for a listing. Check the
                // attachment again before provisioning takes any locks.
                try await MainActor.run {
                    do { _ = try self.installedPicker() }
                    catch { throw attempt.record(.unavailable) }
                }
                return selection
            }
            try picker.check(app)
            try Self.screen(op)
            try service.authorize(access)
            let reply = try await service.settled(op, access: access, hostDraft: draft)
            try attempt.check()
            _ = try installedPicker()
            try picker.check(app)
            guard Self.accepts(reply, for: op) else { throw Failure.denied }
            let text = reply.json.encoded()
            guard text.utf8.count <= Self.maximumBytes else { throw Failure.unavailable }
            try Self.screen(op, reply: (reply.target, text))
            let bytes = Data(text.utf8)
            try service.authorize(access)
            try attempt.check()
            return .success(bytes)
        } catch {
            if Task.isCancelled || error is CancellationError { return .failure(.cancelled) }
            return .failure(attempt.reason ?? (error as? Failure) ?? .unavailable)
        }
    }

    // Enrollment can itself change the upgrade monitor. Pin the actual
    // writer attachment, including a detach followed by reattachment.
    private func installedPicker() throws -> PickerService {
        let manager = try owner.runningMain()
        guard manager.settingsWriterStorage === writer, writer.pickerAttachment === attachment,
              !writer.gate.isHeld, writer.gate.queued == 0, !manager.enrollmentPending, !manager.upgradeShutdown.exiting,
              manager.mainIdentityRequest == nil, let picker = writer.pickerService ?? localPicker,
              picker.isolatedProfile == nil else { throw Failure.unavailable }
        return picker
    }

    // LinkJSON validates the grammar, escapes and duplicates. Exclude only
    // structural whitespace here so quoted spaces and Unicode survive.
    nonisolated private static func compact(_ input: Data) -> Bool {
        var quoted = false
        var escaped = false
        for byte in input {
            if escaped { escaped = false }
            else if quoted && byte == 0x5c { escaped = true }
            else if byte == 0x22 { quoted.toggle() }
            else if !quoted && byte <= 0x20 { return false }
        }
        return !quoted
    }

    // Check decoded fields as well as serialized text. A stored value can
    // contain a quote or backslash. Never read settings from a grant check.
    private static func screen(_ op: AssistantOperation, reply: (target: AssistantIdentity, text: String)? = nil) throws {
        try screen(op, store: KeychainHelper.strictSnapshot(), reply: reply)
    }

    nonisolated static func screen(_ op: AssistantOperation, store: PickerService.Store,
                                   reply: (target: AssistantIdentity, text: String)? = nil) throws {
        _ = try ProviderAccounts.servers(store)
        let name: String
        var choice: AssistantOperation.Choice?
        switch op.action {
        case .create(let new, _, let ai): (name, choice) = (new, ai)
        case .edit(let new, _): name = new ?? ""
        default: throw Failure.unavailable
        }
        guard name.isEmpty || AssistantName.isExact(name),
              PickerService.safe(name, store: store), PickerService.safe(op.json.encoded(), store: store)
        else { throw Failure.unavailable }
        var tokens = [op.operationID, op.target.id, op.target.generation, op.computer.hex, name]
        tokens += name.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if let choice {
            let selection = choice.selection
            tokens += [choice.basis, selection.provider, selection.effort.rawValue]
            if selection.provider.hasPrefix("server:") { tokens.append(String(selection.provider.dropFirst(7))) }
            if let host = selection.host { tokens.append(host.value) }
            guard !CredentialCatalog.unsafeModelInput(selection.model, store: store),
                  PickerService.safe(selection.model, store: store) else { throw Failure.unavailable }
        }
        if let reply {
            tokens += [reply.target.id, reply.target.generation]
            guard PickerService.safe(reply.text, store: store) else { throw Failure.unavailable }
        }
        guard !tokens.contains(where: { CredentialCatalog.looksLikeCredential($0, store: store) })
        else { throw Failure.unavailable }
    }

    // apply and creationChoice can translate a failed check into a typed
    // outcome. Keep the first refusal even if a later lookup would succeed.
    // Only Owner.check runs off actor. Never hold the latch over callbacks.
    private final class Attempt: @unchecked Sendable {
        private let owner: DirectoryObservations.Owner
        private let captured: HostPickerRead.Binding
        private let reader: HostPickerRead
        private let lock = NSLock()
        private var first: Failure?
        var reason: Failure? { lock.withLock { first } }

        init(owner: DirectoryObservations.Owner, captured: HostPickerRead.Binding, currentGrant: @escaping CurrentGrant) {
            self.owner = owner
            self.captured = captured
            reader = HostPickerRead(currentGrant: currentGrant)
        }

        // Keep picker scope loss distinct from an ordinary stale AI basis.
        // Only preparation and the outer checks can resolve current. Under
        // publication, creationChoice uses the grant alone.
        func bind(_ installed: PickerService) -> PickerService {
            PickerService(current: { [self] in
                guard installed.current() == captured.scope else {
                    _ = deny()
                    return nil
                }
                return captured.scope
            }, authorized: { [self] scope, authority in
                guard scope == captured.scope, authority == .app,
                      installed.authorized(scope, authority) else { return deny() }
                return true
            }, fetch: installed.fetch, pairingValid: installed.pairingValid)
        }

        func check() throws {
            if let reason { throw reason }
            do {
                try owner.check()
                _ = try reader.checkedScope(captured)
                try owner.check()
            } catch {
                if Task.isCancelled || error is CancellationError { throw record(.cancelled) }
                switch error as? HostPickerRead.Failure {
                case .denied: throw record(.denied)
                case .unsupported: throw record(.unsupported)
                case .cancelled: throw record(.cancelled)
                case .unavailable, nil: throw record(.unavailable)
                }
            }
        }

        func deny() -> Bool {
            _ = record(.denied)
            return false
        }

        func record(_ failure: Failure) -> Failure {
            lock.withLock {
                if let first { return first }
                first = failure
                return failure
            }
        }
    }
}
