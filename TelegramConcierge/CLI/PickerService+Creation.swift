import BrigliaLink
import Foundation

extension PickerService {
    /// Ephemeral evidence from the authenticated display session. The
    /// effective route can differ from a provider's saved model or effort.
    struct CreationDraft: Sendable {
        let context: PickerBasis
        let main: PickerSelection

        func matches(_ snapshot: PickerSnapshot) -> Bool {
            context == snapshot.context && Self.isActive(main, in: snapshot)
        }

        static func isActive(_ selection: PickerSelection, in snapshot: PickerSnapshot) -> Bool {
            guard let active = snapshot.active, LinkText.same(active, selection.provider),
                  let row = snapshot.providers.first(where: { LinkText.same($0.id, selection.provider) }),
                  LinkText.same(row.model, selection.model), row.effort == selection.effort,
                  let model = row.models.first(where: { LinkText.same($0.id, selection.model) })
            else { return false }
            return model.host == selection.host
        }
    }

    /// Install on one authenticated lifecycle request. For a phone, build
    /// access with Access.phone and the same request context. The app grant
    /// has no caller ID of its own, so bind the starter here as well.
    ///
    /// As for AssistantLifecycle.Access, authorized, pairingValid and
    /// stillValid must be fresh local checks safe under publication and
    /// registry locks. They cannot call the directory or settings writer.
    /// Only preparation calls current. A provisional roster is incomplete.
    func creationChoice(access: Access, for owner: AssistantLifecycle.Access,
                        draft: CreationDraft? = nil) -> AssistantLifecycle.Choose {
        { op, caller in
            do {
                guard case .create(_, _, let choice) = op.action, choice != nil || draft != nil
                else { throw Refusal(.invalid) }
                guard SettingsCapture.current == nil, AssistantProfile.isDefault else { throw Refusal(.unavailable) }
                guard op.target.isMain, access.scope.matches(op), op.computer == owner.computer,
                      caller.computer == owner.computer else { throw Refusal(.stale) }
                switch (owner.caller, caller.caller, access.authority) {
                case let (.local(installation, id), .local(other, name), .app):
                    guard installation.utf8.elementsEqual(other.utf8), id.utf8.elementsEqual(name.utf8)
                    else { throw Refusal(.revoked) }
                case let (.phone(expected), .phone(actual), .phone(_, pairing, _, _, _, _)):
                    guard draft == nil, !pairing.isEmpty, let context = access.phoneContext,
                          context == expected, context == actual, context.validity === expected.validity,
                          context.validity === actual.validity else { throw Refusal(.revoked) }
                default: throw Refusal(.revoked)
                }
                var bound = access
                bound.stillValid = {
                    try owner.check()
                    try caller.check()
                    try access.stillValid()
                }
                try check(bound)
                let plan = try await creationPlan(op, access: bound, draft: draft)
                try check(bound)
                return plan
            } catch let error as Refusal { throw AssistantLifecycle.Refusal(error.code) }
            catch { throw AssistantLifecycle.Refusal(AssistantLifecycle.code(error)) }
        }
    }

    @MainActor
    private func creationPlan(_ op: AssistantOperation, access: Access,
                              draft: CreationDraft?) async throws -> AssistantLifecycle.Selection {
        try check(access)
        guard case .create(_, _, let choice) = op.action else { throw Refusal(.invalid) }
        let captured: Capture
        let selection: PickerSelection
        let inputs = CaptureInputs(tables: .init())
        if let choice {
            // Refuse conflicting evidence before fetching any listing.
            if let draft {
                guard choice.basis == draft.context.basis, try draft.matches(self.snapshot(access))
                else { throw Refusal(.stale) }
            }
            captured = try await capture(op, access: access, inputs: inputs)
            selection = choice.selection
        } else {
            // Inheritance is a read, never a pick. In particular it must
            // preserve saved pins without a listing or a route activation.
            guard let draft else { throw Refusal(.invalid) }
            let epoch = try ReplacementEpoch.read()
            let base = try KeychainHelper.strictSnapshot()
            let state = try Self.project(base, scope: access.scope, epoch: epoch)
            captured = Capture(box: SettingsCaptureBox(base: base, readOnly: true), epoch: epoch,
                               state: state, listing: nil)
            selection = draft.main
        }
        return try creationPlan(captured, access: access, selection: selection, explicit: choice != nil,
                                draft: draft, inputs: inputs, multi: ProviderAccounts.enabled)
    }

    private func creationPlan(_ captured: Capture, access: Access, selection: PickerSelection, explicit: Bool,
                              draft: CreationDraft?, inputs: CaptureInputs, multi: Bool) throws -> AssistantLifecycle.Selection {
        try check(access)
        let epoch = captured.epoch
        let base = captured.box.base
        let snapshot = captured.state.snapshot
        let readEpoch = inputs.epoch
        guard draft?.matches(snapshot) ?? true, try readEpoch() == epoch,
              SettingsDigest.of(pairs: try inputs.store()) == SettingsDigest.of(pairs: base),
              try Self.project(base, scope: access.scope, epoch: epoch, tables: inputs.tables).snapshot.context == snapshot.context
        else { throw Refusal(.stale) }

        // The first provisional registry switches strictSnapshot to the
        // shared account view. Compare against exactly that view, including
        // inferred carriers and the computer's legacy backend preference.
        let main = try multi ? base : ProviderAccounts.mainSettings(base)
        let selected: Store
        if !explicit {
            selected = main
        } else {
            // A no-op on the active model can leave the overlay unnormalized.
            // Only compare account changes within the same view. For example,
            // the solo store may still omit a preference-only web backend.
            let overlay = captured.box.snapshot()
            selected = overlay == base ? captured.state.stored : overlay
            guard try !ProviderAccounts.accountsChanged(captured.state.stored, selected) else { throw Refusal(.invalid) }
        }
        let choices = ProfileProvisioning.copyableSecrets(from: selected)
        let child = try ProviderAccounts.compact(choices, main: main, inherit: true)
        // Retain only the bindings and settings that provisioning would
        // write. Legacy ChatGPT mirrors a generation in the runtime slot.
        for (key, value) in child where CredentialCatalog.treatment(forKey: key) != .notSecret {
            guard key == KeychainHelper.openAICompatibleApiKeyKey, selection.provider == "chatgpt",
                  value == captured.state.routes.legacy?.generation else { throw Refusal(.invalid) }
        }
        // A server's public label can fall back to its ID. Its private
        // binding must not carry a credential pasted into the saved name.
        guard let bindings = child[ProviderAccounts.bindingKey], Self.safe(bindings, store: main)
        else { throw Refusal(.invalid) }
        let resolved = try ProviderAccounts.extra(child, main: main).store
        guard try !ProviderAccounts.accountsChanged(main, resolved) else { throw Refusal(.invalid) }
        let after = try Self.project(resolved, scope: access.scope, epoch: epoch, tables: inputs.tables).snapshot
        guard CreationDraft.isActive(selection, in: after) else { throw Refusal(.unavailable) }
        if !explicit, selection.provider == "openrouter" {
            // A remembered policy can stand for several ordered hosts.
            let basePins = OpenRouterPinMap.effectivePin(base, model: selection.model) ?? []
            let resolvedPins = OpenRouterPinMap.effectivePin(resolved, model: selection.model) ?? []
            guard basePins.elementsEqual(resolvedPins, by: { LinkText.same($0, $1) })
            else { throw Refusal(.unavailable) }
        }

        let digest = SettingsDigest.of(pairs: main)
        let login = LoginBasis(captured.state)
        let stillCurrent: @Sendable () throws -> Void = {
            guard SettingsCapture.current == nil else { throw AssistantLifecycle.Refusal(.unavailable) }
            do {
                try Task.checkCancellation()
                try access.stillValid()
                try checkGrant(access)
            } catch let refusal as AssistantLifecycle.Refusal { throw refusal }
            catch { throw AssistantLifecycle.Refusal(.revoked) }
            guard try readEpoch() == epoch, login.matches() else { throw AssistantLifecycle.Refusal(.stale) }
        }
        try stillCurrent()
        // Inherit directly from provisioning's independent read. Retain
        // only its expected digests, never the main store or capture.
        let childOverride = explicit ? child : nil
        return AssistantLifecycle.Selection(snapshot: snapshot, listing: captured.listing, project: { supplied in
            try stillCurrent()
            guard SettingsDigest.of(pairs: supplied) == digest else { throw AssistantLifecycle.Refusal(.stale) }
            guard let childOverride else { return supplied }
            return try ProviderAccounts.extra(childOverride, main: supplied).store
        }, stillCurrent: stillCurrent, mainDigest: digest, childDigest: SettingsDigest.of(pairs: child))
    }

    /// These picker inputs live outside the main settings file. Keep only
    /// selection metadata, never a login record, runtime slot or capture.
    private enum LoginBasis: Sendable {
        case none
        case legacy(Store, multi: Bool, SettingsSubscriptionExpectation?)
        case official(Store, SIWCSettingsOp?)

        init(_ state: Projection) {
            if SIWCSelection.selectsSIWC(state.stored) {
                let binding = state.stored.filter { SIWCSelection.selectionKeys.contains($0.key) }
                self = .official(binding, state.routes.official)
            } else if state.stored[ChatGPTRoute.routeKey] == nil,
                      HostStoredState.nonEmpty(state.stored, ProviderProfiles.subscriptionModelKey) != nil {
                let binding = state.stored.filter { SIWCSelection.legacySelectionKeys.contains($0.key) }
                self = .legacy(binding, multi: CoordinationMode.multi, state.routes.legacy)
            } else {
                self = .none
            }
        }

        func matches() -> Bool {
            switch self {
            case .none: return true
            case .official(let binding, let expected):
                return SIWCSettingsOp.reactivation(stored: binding) == expected
            case .legacy(let binding, let multi, let expected):
                return RoutePicker.legacyLogin(binding, multi: multi) == expected
            }
        }
    }
}
