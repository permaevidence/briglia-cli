import BrigliaLink
import Foundation

extension PickerService {
    struct CaptureInputs: Sendable {
        let tables: RoutePicker.Levels
        var epoch: @Sendable () throws -> Int = { try ReplacementEpoch.read() }
        var store: @Sendable () throws -> Store = { try KeychainHelper.strictSnapshot() }
    }

    private struct Listing {
        let hosts: PickerHosts
        let endpoints: [Pin.Endpoint]
    }

    /// No reply on revocation or a suspected credential in the echoed ID.
    /// No legacy prices, unbounded errors or data from another model.
    @MainActor func hosts(_ query: PickerHostQuery, access: Access) async -> PickerHosts? {
        guard !CredentialCatalog.unsafeModelInput(query.model, store: [:]) else { return nil }
        do {
            try check(access)
            let epoch = try ReplacementEpoch.read()
            let base = try KeychainHelper.strictSnapshot()
            guard !CredentialCatalog.unsafeModelInput(query.model, store: base),
                  Self.safe(query.model, store: base) else { return nil }
            let state = try ownerProjection(base, scope: access.scope, epoch: epoch)
            return try await listing(query, access: access, state: state, inputs: .init(tables: .init())).hosts
        } catch let error as Refusal {
            switch error.code {
            case .revoked: return nil
            case .stale: return PickerHosts(query: query, failure: .stale)
            case .invalid: return PickerHosts(query: query, failure: .invalid)
            default: return PickerHosts(query: query, failure: .unavailable)
            }
        } catch is Timeout {
            return PickerHosts(query: query, failure: .timeout)
        } catch { return PickerHosts(query: query, failure: .unavailable) }
    }

    private struct Timeout: Error {}

    private func listing(_ query: PickerHostQuery, access: Access, state: Projection, inputs: CaptureInputs,
                         isolation: isolated (any Actor)? = #isolation) async throws -> Listing {
        guard query.context == state.snapshot.context else { throw Refusal(.stale) }
        guard state.snapshot.providers.contains(where: { $0.id == "openrouter" }),
              let key = HostStoredState.nonEmpty(state.stored, KeychainHelper.openRouterApiKeyKey)
        else { throw Refusal(.unavailable) }
        guard Self.validPath(query.model), !CredentialCatalog.unsafeModelInput(query.model, store: state.stored),
              Self.safe(query.model, store: state.stored) else { throw Refusal(.invalid) }
        try check(access)
        let answer = await fetch(query.model, key)
        try check(access)
        let epoch = try inputs.epoch()
        let current = try ownerProjection(inputs.store(), scope: access.scope, epoch: epoch, tables: inputs.tables)
        guard query.context == current.snapshot.context else { throw Refusal(.stale) }
        if case .timeout? = answer { throw Timeout() }
        guard case .ok(let endpoints)? = answer, !endpoints.isEmpty,
              endpoints.count <= Pin.HostListing.maxEndpoints else { throw Refusal(.unavailable) }
        let offered = try Self.offer(query.model, endpoints, store: current.stored, tables: inputs.tables)
        let hosts = try PickerHosts(query: query, model: offered.model, rows: offered.rows)
        guard Self.safe(hosts.json.encoded(), store: current.stored) else { throw Refusal(.unavailable) }
        try check(access)
        return Listing(hosts: hosts, endpoints: endpoints)
    }

    /// The companies that run one model, without prices. No list at all when
    /// one of them has no usable name or repeats a saved credential.
    static func offer(_ id: String, _ endpoints: [Pin.Endpoint], store: Store,
                      tables: RoutePicker.Levels) throws -> (model: PickerModel, rows: [PickerHosts.Row]) {
        let model = try routerModel(id, store, tables: tables)
        let pins = OpenRouterPinMap.effectivePin(store, model: id) ?? []
        let offered = OpenRouterHostRows.rows(endpoints, pinned: pins, presetSlug: model.preset)
        guard offered.total == offered.rows.count else { throw Refusal(.unavailable) }
        let rows = try offered.rows.map { row -> PickerHosts.Row in
            guard !CredentialCatalog.looksLikeCredential(row.slug, store: store),
                  !CredentialCatalog.looksLikeCredential(row.name, store: store) else { throw Refusal(.unavailable) }
            return try PickerHosts.Row(slug: row.slug, name: row.name, degraded: row.degraded)
        }
        return (model, rows)
    }

    /// Also used on settlement. A pending choice never supplies a delta
    /// or cached listing to this path, even after an owner restart.
    @MainActor func prepare(_ intent: PickerIntent, access: Access) async throws -> PreparedChange {
        try check(access)
        guard let op = intent.operation, case .pick = op.action,
              access.authority == intent.authority, matches(op, scope: access.scope),
              let id = intent.receiptID(for: op) else { throw Refusal(.invalid) }
        let captured = try await capture(op, access: access, inputs: .init(tables: .init()))
        var change = try captured.box.makeChange(origin: "picker_v2", label: "AI selection", epoch: captured.epoch,
                                                acceptPending: true, reply: nil)
        change.id = id
        change.requestDigest = intent.digest
        change.pickerIntent = intent
        change.version = intent.phone == nil ? .pickerV2 : .phonePicker
        // Explicitly guard rotations even in an effort-only activation.
        change.storeDigest = change.storeState(captured.box.base)
        guard change.validFormat else { throw Refusal(.invalid) }
        return change
    }

    /// Ephemeral only. A pick turns the overlay into a writer request.
    /// Creation consumes it here in the owner and exports no account data.
    struct Capture {
        let box: SettingsCaptureBox
        let epoch: Int
        let state: Projection
        let listing: PickerHosts?
    }

    func capture(_ op: AssistantOperation, access: Access, inputs: CaptureInputs,
                 isolation: isolated (any Actor)? = #isolation) async throws -> Capture {
        try check(access)
        let choice: AssistantOperation.Choice
        switch op.action {
        case .pick(let value), .create(_, _, let value?): choice = value
        default: throw Refusal(.invalid)
        }
        guard matches(op, scope: access.scope) else { throw Refusal(.stale) }
        let epoch = try inputs.epoch()
        let base = try inputs.store()
        let state = try ownerProjection(base, scope: access.scope, epoch: epoch, tables: inputs.tables)
        guard choice.basis == state.snapshot.context.basis else { throw Refusal(.stale) }
        let selection = choice.selection
        #if os(macOS) && SWIFT_PACKAGE
        if let localExtra { _ = try localExtra.checkedSelection(op, store: base) }
        #endif
        guard let row = state.routes.rows.first(where: { $0.id == selection.provider }) else {
            throw Refusal(.unavailable)
        }
        guard !CredentialCatalog.looksLikeCredential(op.operationID, store: state.stored),
              Self.safe(op.json.encoded(), store: state.stored) else { throw Refusal(.invalid) }
        var live: Listing?
        if selection.provider == "openrouter" {
            let model = try Self.routerModel(selection.model, state.stored, tables: inputs.tables)
            guard model.efforts.contains(selection.effort) else { throw Refusal(.invalid) }
            let query = try PickerHostQuery(context: state.snapshot.context, model: selection.model)
            do { live = try await listing(query, access: access, state: state, inputs: inputs, isolation: isolation) }
            catch is Timeout { throw Refusal(.unavailable) }
        }
        guard op.matches(state.snapshot, listing: live?.hosts) else { throw Refusal(.invalid) }
        // Do not admit a choice that would make its pending status too
        // large to disclose as part of the complete snapshot.
        if case .pick = op.action {
            _ = try PickerSnapshot(context: state.snapshot.context, providers: state.snapshot.providers,
                active: state.snapshot.active, change: .init(operationID: op.operationID, status: .pending, selection: selection))
        }
        try check(access)
        let box = SettingsCaptureBox(base: base)
        try await SettingsCapture.$current.withValue(box) {
            _ = box.snapshot()
            if let live, let model = live.hosts.model {
                box.recordRoutePicker(row.id)
                if base != state.stored { try KeychainHelper.transaction { $0 = state.stored } }
                try Self.captureRouter(selection, model: model, rows: live.hosts.rows, endpoints: live.endpoints,
                                       stored: state.stored, tables: inputs.tables)
            } else {
                _ = try await RoutePicker.captureRoute(row, model: selection.model, effort: selection.effort.rawValue,
                    current: state.routes, base: base, stored: state.stored, capture: box, isolation: isolation)
            }
        }
        try check(access)
        return Capture(box: box, epoch: epoch, state: state, listing: live?.hosts)
    }

    static func captureRouter(_ selection: PickerSelection, model: PickerModel, rows: [PickerHosts.Row],
                              endpoints: [Pin.Endpoint], stored: Store, tables: RoutePicker.Levels) throws {
        guard let host = selection.host else { throw Refusal(.invalid) }
        let destination = selection.model
        let choice: Pin.HostChoice?
        let required: [String]
        switch host {
        case .company(let slug):
            guard rows.contains(where: { $0.slug == slug }) else { throw Refusal(.unavailable) }
            required = [slug]
            choice = .pin(required)
        case .automatic:
            required = []
            choice = .automatic
        case .preset:
            guard let preset = model.preset else { throw Refusal(.invalid) }
            required = [preset]
            choice = .reset
        case .remembered:
            guard let pins = OpenRouterPinMap.effectivePin(stored, model: destination),
                  OpenRouterPinMap.isValidHostList(pins), !pins.isEmpty else { throw Refusal(.invalid) }
            required = pins
            choice = nil
        }
        for pin in required {
            guard case .served = Pin.validate(pin: pin, endpoints: endpoints) else { throw Refusal(.unavailable) }
        }
        // Never allow the legacy "unserved → release" or automatic preset
        // decisions to substitute a host. Migrate the source first, then
        // apply exactly the requested policy in this same private overlay.
        if destination != OpenRouterPinMap.effectiveORModel(stored) {
            let textOnly = model.preset == nil && ProviderProfiles.textOnly(.openrouter) == true
            _ = try Pin.saveOpenRouterProfile(apiKey: stored[KeychainHelper.openRouterApiKeyKey],
                model: destination, effort: selection.effort.rawValue, textOnly: textOnly,
                listing: nil, presetHostPin: false, activate: true, expected: .of(stored))
        } else {
            try KeychainHelper.save(key: KeychainHelper.openRouterReasoningEffortKey, value: selection.effort.rawValue)
            if ProviderProfiles.activeProfile() != .openrouter { try ProviderProfiles.activate(.openrouter) }
        }
        if let choice {
            let verified = Pin.HostListing(model: destination, result: .success(endpoints))
            _ = try Pin.commitHostChoice(model: destination, choice: choice, listing: verified,
                                         expected: .of(KeychainHelper.loadSnapshot()))
        }
        let after = KeychainHelper.loadSnapshot()
        guard (OpenRouterPinMap.effectivePin(after, model: destination) ?? []) == required,
              try routerModel(destination, after, tables: tables).host == host else { throw Refusal(.unavailable) }
    }
}
