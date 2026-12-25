import BrigliaLink
import Foundation

extension PickerService {
    /// Called with the writer's locked, resolved account view. This check
    /// does not load the settings store again. Login readers and selectors
    /// use the same projection as discovery.
    @MainActor
    func isCurrent(_ intent: PickerIntent, stored: Store, epoch: Int, projected: Store? = nil) -> Bool {
        guard let scope = current(), scope.target.id == AssistantProfile.selectedName else { return false }
        return Self.matchesProjection(intent, scope: scope, stored: stored, epoch: epoch, projected: projected, owner: self)
    }

    /// Also used inside a phone handoff. Its scope was just verified and
    /// its readers stay held. Only project the already locked store here.
    @MainActor
    static func matchesProjection(_ intent: PickerIntent, scope: Scope, stored: Store, epoch: Int,
                                  projected: Store? = nil, owner: PickerService? = nil) -> Bool {
        func projection(_ store: Store, _ change: PickerSnapshot.Change? = nil) throws -> Projection {
            if let owner { return try owner.ownerProjection(store, scope: scope, epoch: epoch, change: change) }
            return try Self.project(store, scope: scope, epoch: epoch, change: change)
        }
        guard let op = intent.operation, case .pick(let choice) = op.action,
              owner?.matches(op, scope: scope) ?? scope.matches(op),
              let state = try? projection(stored),
              state.snapshot.context.basis == choice.basis else { return false }
        guard let projected else { return true }
        // Check the actual normalized result, including the carrier mirror.
        // A selection cannot add an account or change its address or key.
        guard (try? ProviderAccounts.accountsChanged(state.stored, projected)) == false,
              let outcome = try? PickerSnapshot.Change(operationID: op.operationID, status: .applied, selection: choice.selection),
              let after = try? projection(projected, outcome).snapshot,
              after.active == choice.selection.provider,
              let row = after.providers.first(where: { $0.id == after.active }),
              row.model == choice.selection.model, row.effort == choice.selection.effort,
              let model = row.models.first(where: { $0.id == row.model }) else { return false }
        return model.host == choice.selection.host
    }
}

extension SettingsWriter {
    /// Application entry. Only the original isolated compatibility fixtures
    /// may still exercise the pre-authentication phone adapter.
    func applyPicker(_ operation: AssistantOperation, access: PickerService.Access,
                     phoneGuard: PhoneOperationGuard? = nil) async throws -> AssistantOperationResult {
        #if os(macOS) && SWIFT_PACKAGE
        if operation.target.key == nil {
            guard let local = pickerService?.localExtra, local.scope == access.scope,
                  access.authority == .app, phoneGuard == nil, SettingsCapture.current == nil,
                  host?.isDaemon == true, HostLocalPicker.submitting(to: self) != nil
            else { throw PickerService.Refusal(.revoked) }
            _ = try local.checkedSelection(operation, store: await PhoneEnrollmentSocket.io { try KeychainHelper.strictSnapshot() })
            let result = await submitCancellable(operation, access: access, phoneGuard: nil)
            let store = try await PhoneEnrollmentSocket.io { try KeychainHelper.strictSnapshot() }
            try access.stillValid()
            return try local.reply(to: operation, code: result.pickerCode, store: store)
        }
        #endif
        guard access.authority == .app || legacyPhoneFixture else {
            return try .init(for: operation, code: .revoked)
        }
        if SettingsCapture.current != nil {
            return try await SettingsCapture.$current.withValue(nil) {
                try await applyPicker(operation, access: access, phoneGuard: phoneGuard)
            }
        }
        let result = await submitCancellable(operation, access: access, phoneGuard: phoneGuard)
        return try AssistantOperationResult(for: operation, code: result.pickerCode)
    }

    private func submitCancellable(_ operation: AssistantOperation, access: PickerService.Access,
                                   phoneGuard: PhoneOperationGuard?) async -> SettingsCommitResult {
        let cancelled = PhoneRequestValidity()
        var checked = access
        checked.stillValid = {
            try cancelled.check()
            try access.stillValid()
        }
        return await withTaskCancellationHandler {
            await submitPicker(operation, access: checked, phoneGuard: phoneGuard)
        } onCancel: { cancelled.revoke() }
    }

    private func submitPicker(_ operation: AssistantOperation, access: PickerService.Access,
                              phoneGuard: PhoneOperationGuard?) async -> SettingsCommitResult {
        guard case .pick = operation.action else { return .pickerRefusal(.invalid) }
        guard let service = pickerService else { return .pickerRefusal(.unavailable) }
        guard service.matches(operation, scope: access.scope) else { return .pickerRefusal(.stale) }
        let intent = PickerIntent(operation, authority: access.authority)
        guard let id = intent.receiptID(for: operation) else { return .pickerRefusal(.revoked) }
        guard let held = await acquireOrReuse() else { return .pickerRefusal(.busy) }
        defer {
            if !held.reused {
                gate.release(held.token)
                afterRelease()
            }
        }
        // Check the durable caller receipt *before* projecting mutable
        // routes, asking for endpoints, or looking at competing slots.
        var request = PreparedChange(id: id, origin: "picker_v2", label: "AI selection", epoch: 0)
        request.requestDigest = intent.digest
        do {
            let admission: PhoneOperationGuard.Admission?
            if let phoneGuard {
                guard let host, host.admissionRefusal() == nil, host.switchRefusal() == nil else { return .pickerRefusal(.busy) }
                admission = try await phoneGuard.picker(operation, access: access, service: service)
                guard self.host === host, gate.admissionClosedReason == nil,
                      host.admissionRefusal() == nil, host.switchRefusal() == nil else { return .pickerRefusal(.busy) }
            } else { admission = nil }
            let replay: SettingsCommitResult? = try service.withAuthority(intent) {
                try access.stillValid()
                if admission == .conflict { return SettingsCommitResult.pickerRefusal(.conflict) }
                if admission == .uncertain { return SettingsCommitResult.pickerRefusal(.unavailable) }
                if admission == .retry {
                    let document = try SettingsPendingStore.serializedRead()
                    try access.stillValid()
                    return PhoneOperationGuard.pickerReplay(request, in: document)
                }
                return SettingsCallerRequests.admit(request)
            }
            if let replay { return replay }
        } catch let error as PickerService.Refusal { return .pickerRefusal(error.code) }
        catch is PhoneRequestValidity.Revoked { return .pickerRefusal(.revoked) }
        catch { return .pickerRefusal(phoneGuard == nil ? .revoked : .unavailable) }
        let result: SettingsCommitResult
        if (try? SettingsPendingStore.read().slots.values.allSatisfy(\.isEmpty)) != true {
            result = .pickerRefusal(.busy)
        } else if let prepared = await preparePicker(service, token: held.token, intent: intent, access: access) {
            switch prepared {
            case .success(let change):
                result = await commitHolding(held.token, change, policy: .classify, stillValid: access.stillValid)
            case .failure(let refusal): result = .pickerRefusal(refusal.code)
            }
        } else {
            result = .pickerRefusal(.revoked)
        }
        // Keep only the public code in the caller record. No upstream
        // message or server-supplied error belongs in a picker receipt.
        var receipt = SettingsCommitResult(state: result.state, ticket: result.ticket)
        receipt.code = result.pickerCode.rawValue
        SettingsCallerRequests.record(request, receipt)
        return result
    }

    func preparePicker(_ service: PickerService, token: SettingsCommitGate.Token,
                       intent: PickerIntent, access: PickerService.Access, cancelled: PhoneRequestValidity? = nil) async
        -> Result<PreparedChange, PickerService.Refusal>? {
        await cancellable(token, cancelled: cancelled) {
            do { return .success(try await service.prepare(intent, access: access)) }
            catch let error as PickerService.Refusal { return .failure(error) }
            catch is ProviderAccounts.Busy { return .failure(.init(.busy)) }
            catch { return .failure(.init(.unavailable)) }
        }
    }
}
