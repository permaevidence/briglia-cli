import BrigliaLink
import Foundation

/// A separate, monotonic cancellation signal for the handler's lifetime.
/// It carries no authority and cannot call back into membership under locks.
final class PhonePickerLifetime: Sendable {
    private let validity = PhoneRequestValidity()
    func revoke() { validity.revoke() }
    fileprivate var isValid: Bool { validity.isValid }
    fileprivate func check() throws { try validity.check() }
}

extension PhonePickerOwner {
    static var inWriterLab: Bool {
        let process = ProcessInfo.processInfo
        return adaCLIVersion.hasSuffix("-dev") && process.processName.hasPrefix(PhoneChannelSelftest.linkName)
            && StoragePaths.configRoot.path.contains(PhoneChannelSelftest.rootPrefix)
            && StoragePaths.dataRoot.path.contains(PhoneChannelSelftest.rootPrefix)
    }
}

extension SettingsWriter {
    var isolatedPhoneWriter: Bool { host is PhonePickerWriterLab && PhonePickerOwner.inWriterLab }

    var legacyPhoneFixture: Bool {
        guard adaCLIVersion.hasSuffix("-dev"), host is FakeSettingsOwner,
              let home = ProcessInfo.processInfo.environment["HOME"] else { return false }
        let env = ProcessInfo.processInfo.environment
        return home.hasPrefix("/tmp/bhc-") && env["XDG_CONFIG_HOME"] == home + "/c" &&
            env["XDG_DATA_HOME"] == home + "/d" &&
            StoragePaths.configRoot.resolvingSymlinksInPath().path.hasPrefix(
                URL(fileURLWithPath: home).resolvingSymlinksInPath().path + "/")
    }

    /// Called only within the numbered callback, after reopening the
    /// operation guard for this request. Lifetime is the dispatcher's
    /// independent, memory-only cancellation token. Throwing means the
    /// transport has no proven answer and must retain uncertainty.
    func applyPhonePicker(_ request: PhoneOperationRequest, operations: PhoneOperationGuard,
                          owner: PhonePickerOwner, lifetime: PhonePickerLifetime) async throws -> PhoneOperationReceipt {
        let cancelled = PhoneRequestValidity()
        return try await withTaskCancellationHandler {
            guard SettingsCapture.current == nil, !SettingsSupersede.maintenanceWrite,
                  lifetime.isValid, !Task.isCancelled,
                  case .pick = request.operation.action, let proof = owner.proof,
                  let ticket = operations.store.activation, operations.store.root == owner.machineRoot,
                  owner.isolated || !ticket.source.mayPrepare,
                  ticket.source.root == owner.machineRoot,
                  ticket.source.configuration.path == owner.machineConfiguration.path,
                  ticket.source.main == request.operation.target.isMain,
                  ticket.source.computer == request.operation.computer,
                  gate.tokenHeldByCurrentTask == nil
            else { throw PhoneRequestValidity.Revoked() }
            let acquired: SettingsCommitGate.Token?
            if owner.isolated {
                acquired = await gate.acquire()
            } else {
                try PhonePickerDispatch.require(request, operations, self, lifetime)
                acquired = gate.acquireIfIdle()
            }
            guard let token = acquired else { throw PhoneRequestValidity.Revoked() }
            defer { gate.release(token); afterRelease() }
            gate.setCancelHandler(token) { cancelled.revoke() }
            try owner.require(request, writer: self)
            let binding = PhonePickerBinding(proof: proof, installation: RuntimeFS.sha256(ticket.seal))
            let intent = PickerIntent(request.operation, authority: owner.access.authority, phone: binding)
            let journal = try PhonePickerReservation(intent)
            let write = PhonePickerWrite(owner: owner, reservation: journal, cancelled: cancelled, lifetime: lifetime)
            try write.check(self)
            try write.service.check(write.access)
            let code: AssistantOperationResult.Code
            do {
                code = try await decide(write.reserve(operations, for: request), write, token)
            } catch {
                // What failed may have come after the decision. The settings
                // are still reserved for this choice, so its own record says
                // how it ended. Only an attempt that was cut off leaves that
                // open, until the next start.
                guard request.start.begun, let known = try? journal.ended() else { throw error }
                // Files in use were in its way all the time, and nothing was
                // decided: the phone can ask again.
                code = known == .expired && error is PhonePickerWrite.NotBegun ? .busy : known
            }
            return try request.receipt(AssistantOperationResult(for: request.operation, code: code))
        } onCancel: { cancelled.revoke() }
    }

    private func decide(_ admission: PhoneOperationGuard.Admission, _ write: PhonePickerWrite,
                        _ token: SettingsCommitGate.Token) async throws -> AssistantOperationResult.Code {
        let journal = write.reservation
        switch admission {
        case .conflict: return .conflict
        // Asked before the phone app was switched off and on again, for
        // example. That request is over: from now on nothing is applied
        // for it, and the phone shows what is chosen.
        case .uncertain: return .expired
        case .retry: return try journal.ended()
        case .first: break
        }
        do {
            try await write.patiently { (began: inout Bool) throws -> Void in
                try write.withLocks(self, nil) { _, check in
                    try journal.admit {
                        try check()
                        began = true
                    }
                }
            }
        } catch is PhonePickerWrite.NotBegun { return .busy }
        let result = await commitPhonePicker(token, write)
        return result.state == .refused ? try journal.refuse(write.code(result)) : try journal.ended()
    }
}

/// One invocation. Never installed on a writer, stored in the pending
/// document or passed into a generic settings commit.
@MainActor final class PhonePickerWrite {
    let owner: PhonePickerOwner
    let reservation: PhonePickerReservation
    let cancelled: PhoneRequestValidity
    private let lifetime: PhonePickerLifetime?
    private(set) var wrote = false
    /// This invocation has put the choice into the store of all requests,
    /// or was about to.
    var noted = false

    fileprivate init(owner: PhonePickerOwner, reservation: PhonePickerReservation,
                     cancelled: PhoneRequestValidity, lifetime: PhonePickerLifetime?) {
        self.owner = owner
        self.reservation = reservation
        self.cancelled = cancelled
        self.lifetime = lifetime
    }

    var service: PickerService {
        var service = owner.service
        if owner.isolated { service.selectScratchOwner(owner) }
        return service
    }

    var access: PickerService.Access {
        let original = owner.access
        var checked = original
        checked.stillValid = { [cancelled, lifetime] in
            try cancelled.check()
            try lifetime?.check()
            try original.stillValid()
        }
        return checked
    }

    /// The phone keeps the code it is told: "revoked" only when it is.
    func code(_ result: SettingsCommitResult) -> AssistantOperationResult.Code { code(result.pickerCode) }

    private func code(_ code: AssistantOperationResult.Code) -> AssistantOperationResult.Code {
        guard code == .revoked, !owner.isFinal(code) else { return code }
        return .busy
    }

    /// Preparing writes nothing. Only a file in use is no answer to it.
    func prepared(_ prepare: @MainActor () async -> Result<PreparedChange, PickerService.Refusal>?) async
        -> Result<PreparedChange, PickerService.Refusal>? {
        await Self.again(prepare) { result in
            guard case .failure(let refusal)? = result, !owner.isolated, code(refusal.code) == .busy else { return false }
            return cancelled.isValid && lifetime?.isValid != false && owner.access.phoneContext?.validity.isDenied != true
        }
    }

    /// Does a step that writes nothing again while something is only in its
    /// way, for up to two seconds after the first time.
    static func again<T>(seconds: Double = 2, _ step: @MainActor () async -> T, while busy: @MainActor (T) -> Bool) async -> T {
        var result = await step()
        let deadline = DispatchTime.now() + seconds
        while busy(result), DispatchTime.now() < deadline, (try? await Task.sleep(nanoseconds: 100_000_000)) != nil {
            result = await step()
        }
        return result
    }

    static func settlement(writer: SettingsWriter, stage: SettingsPendingStore.Staged,
                           cancelled: PhoneRequestValidity) throws -> PhonePickerWrite {
        guard let intent = stage.change.pickerIntent, let binding = intent.phone,
              stage.change.validFormat, writer.gate.tokenHeldByCurrentTask != nil else { throw PhonePrivateFile.Unknown() }
        let reservation = try PhonePickerReservation(intent)
        try reservation.requireWaiting(in: SettingsPendingStore.serializedRead(), ticket: stage.ticket, attempt: nil)
        let owner: PhonePickerOwner
        if writer.isolatedPhoneWriter, let lab = writer.host as? PhonePickerWriterLab {
            owner = try lab.resolve(.settlement(intent, binding.proof))
            guard owner.isolated else { throw PhonePrivateFile.Unknown() }
        } else {
            owner = try .settlement(writer: writer, intent: intent, proof: binding.proof)
        }
        guard owner.proof == binding.proof, owner.access.phoneContext == nil else { throw PhonePrivateFile.Unknown() }
        let write = PhonePickerWrite(owner: owner, reservation: reservation, cancelled: cancelled, lifetime: nil)
        try write.withLocks(writer, stage.change) { _, check in try check() }
        return write
    }

    func check(_ writer: SettingsWriter, barrier: Bool = false) throws {
        try cancelled.check()
        try lifetime?.check()
        try owner.requireWriter(writer, barrier: barrier)
    }

    /// Puts the choice into the store of all requests. That looks at many
    /// files, one after the other, and each can be in use or be replaced
    /// just then. So it is done again, for up to two seconds, unless there
    /// is a real no. It allows nothing yet: the settings stay reserved for
    /// this choice, and all of it is looked at again under the locks.
    fileprivate func reserve(_ operations: PhoneOperationGuard, for request: PhoneOperationRequest) async throws
        -> PhoneOperationGuard.Admission {
        let context = request.context
        let wanted: () -> Bool = { [cancelled, lifetime] in
            !Task.isCancelled && cancelled.isValid && lifetime?.isValid != false && !context.validity.isDenied
        }
        let deadline = DispatchTime.now() + 2
        while true {
            do {
                return try reservation.reserve(operations, for: self, context: context, begins: request.start.begins, current: wanted)
            } catch {
                guard !owner.isolated || (error as? PhonePrivateFile.Unknown)?.busy == true, wanted() else { throw error }
                guard DispatchTime.now() < deadline else { throw NotBegun() }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The step had not begun when the wait for a file in use was over.
    struct NotBegun: Error {}

    /// Makes a step again while a file that somebody uses for a moment is
    /// in its way, and never once it has begun. The settings stay reserved
    /// for this choice meanwhile.
    func patiently<T>(_ step: (inout Bool) throws -> T) async throws -> T {
        let deadline = DispatchTime.now() + 2
        while true {
            var began = false
            do { return try step(&began) }
            catch {
                guard !began, !owner.isolated else { throw error }
                guard cancelled.isValid, lifetime?.isValid != false, DispatchTime.now() < deadline else { throw NotBegun() }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    func withLocks<T>(_ writer: SettingsWriter, _ change: PreparedChange?, barrier: Bool = false,
                      _ body: (KeychainHelper.StoreLockHolding, () throws -> Void) throws -> T) throws -> T {
        try check(writer, barrier: barrier)
        try owner.requireSession(barrier: barrier)
        try access.stillValid()
        if let change {
            guard change.validFormat, change.id == reservation.id,
                  change.pickerIntent?.phone == reservation.binding, reservation.intent.matches(change)
            else { throw PhonePrivateFile.Unknown() }
        }
        return try reservation.withReservation(root: owner.machineRoot, configuration: owner.machineConfiguration) { verifier in
            guard UpgradeAuthority.publication.try() else { throw PhonePrivateFile.Unknown() }
            defer { UpgradeAuthority.publication.unlock() }
            return try KeychainHelper.withStoreLock { holding in
                try owner.withHandoff(self, barrier: barrier) {
                    try check(writer, barrier: barrier)
                    return try body(holding) {
                        try verifier.check()
                        try self.check(writer, barrier: barrier)
                    }
                }
            }
        }
    }

    /// Close the attempt, ticket, projection and caller before any actor
    /// hop (including a reentrant reconciliation save). A failed close
    /// leaves the journal for recovery and yields no success receipt.
    func finish(_ decision: SettingsWriter.SectionOutcome, attempt: String, ticket: String?,
                wrote: Bool) -> SettingsWriter.SectionOutcome {
        self.wrote = wrote
        let state: String
        switch decision {
        case .done: state = "applied"
        case .failed: state = "failed"
        default: return decision
        }
        do {
            try SettingsPendingStore.update { doc in
                guard let journal = doc.attempts[attempt], journal.clientRequestId == reservation.id,
                      journal.phonePicker == reservation.binding, journal.ticket == ticket,
                      doc.matchesPhoneAttempt(attempt, journal) else { throw PhonePrivateFile.Unknown() }
                if ticket != nil, var slot = doc.slots["ai"] {
                    slot.active = nil
                    doc.slots["ai"] = slot.isEmpty ? nil : slot
                }
                doc.attempts.removeValue(forKey: attempt)
                doc.appendResult(.init(ticket: ticket, clientRequestId: reservation.id, category: "ai",
                                       label: "AI selection", state: state, message: nil, at: Date()),
                                 confirmedAttempt: attempt)
            }
            return decision
        } catch { return .uncertain("The selection could not be confirmed.") }
    }
}
