import BrigliaLink
import Foundation

/// One service per settings owner. The directory supplies a fresh, read-only
/// identity resolver, independent of the client's current chat. It must not
/// reenter the settings writer or take the secrets lock.
struct PickerService: Sendable {
    typealias Store = [String: String]
    typealias Code = AssistantOperationResult.Code
    typealias Pin = OpenRouterProviderPin
    typealias Fetch = @Sendable (String, String) async -> PhoneStateSnapshot.ListingFetch?

    struct Scope: Equatable, Sendable {
        let computer: LinkPublicKey
        let target: AssistantIdentity

        func matches(_ op: AssistantOperation) -> Bool {
            guard let key = target.key else { return false }
            return computer == op.computer && target == op.target && op.routes(to: key)
        }
    }

    struct Access: Sendable {
        let scope: Scope
        let authority: UpgradeAuthority
        private(set) var phoneContext: PhoneRequestContext?
        var stillValid: @Sendable () throws -> Void

        init(scope: Scope, authority: UpgradeAuthority, stillValid: @escaping @Sendable () throws -> Void = {}) {
            self.scope = scope
            self.authority = authority
            self.stillValid = stillValid
        }

        /// Correlate the durable grant with the authenticated request.
        /// A staged operation retains only the grant, never this transport.
        static func phone(scope: Scope, authority: UpgradeAuthority, context: PhoneRequestContext) throws -> Self {
            guard case .phone(let device, _, let generation, let link, let wipe, _) = authority,
                  device == context.device.hex, generation == context.pairingGeneration,
                  link == scope.target.key?.hex, wipe == context.wipeGeneration,
                  context.validity.isValid else { throw Refusal(.revoked) }
            var access = Self(scope: scope, authority: authority, stillValid: { try context.validity.check() })
            access.phoneContext = context
            return access
        }
    }

    struct Refusal: Error {
        let code: Code
        init(_ code: Code) { self.code = code }
    }

    let current: @Sendable () -> Scope?
    // Supplement the link's own durable pairing check with the directory's
    // current membership check, including inherited rights.
    let authorized: @Sendable (Scope, UpgradeAuthority) -> Bool
    var fetch: Fetch = { await PhoneStateSnapshot.fetchListing(model: $0, apiKey: $1) }
    var pairingValid: @Sendable (UpgradeAuthority) -> Bool = { $0.validity() == .valid }
    // Whether a "no" from the three above is final. A phone's owner says
    // false while it only could not look (a lock held, a file being saved).
    var isFinal: @Sendable (Code) -> Bool = { _ in true }
    // Two scratch Link owners share one isolated selftest process.
    private(set) var isolatedProfile: String? = nil
    #if os(macOS) && SWIFT_PACKAGE
    // Set only on the task-scoped app service. Keyed services, including
    // every phone service, retain the public picker grammar.
    var localExtra: LocalExtraPicker? = nil
    #endif

    func matches(_ operation: AssistantOperation, scope: Scope) -> Bool {
        #if os(macOS) && SWIFT_PACKAGE
        if let localExtra {
            guard case .pick = operation.action else { return false }
            return scope == localExtra.scope && operation.target == scope.target && operation.computer == scope.computer
        }
        #endif
        return scope.matches(operation)
    }

    mutating func selectScratchOwner(_ owner: PhonePickerOwner) {
        guard owner.isolated, PhonePickerOwner.inWriterLab else { return }
        isolatedProfile = owner.access.scope.target.id
        fetch = { _, _ in nil }
    }

    func check(_ access: Access) throws {
        do { try Task.checkCancellation(); try access.stillValid() }
        catch let refusal as AssistantLifecycle.Refusal { throw Refusal(refusal.code) }
        catch { throw Refusal(.revoked) }
        guard access.scope.target.id == (isolatedProfile ?? AssistantProfile.selectedName) else { throw Refusal(.stale) }
        guard current() == access.scope else { throw refusal(.stale) }
        try checkGrant(access)
    }

    private func refusal(_ code: Code) -> Refusal { Refusal(isFinal(code) ? code : .busy) }

    /// Creation also checks this grant under registry.lock, where the
    /// lifecycle verifies the identity directly from its locked document.
    func checkGrant(_ access: Access) throws {
        #if os(macOS) && SWIFT_PACKAGE
        if let localExtra {
            guard access.authority == .app, access.phoneContext == nil, access.scope == localExtra.scope
            else { throw Refusal(.revoked) }
        }
        #endif
        switch access.authority {
        case .app: break
        case .phone(_, _, let generation, let link, _, _):
            guard generation > 0, link == access.scope.target.key?.hex else { throw Refusal(.revoked) }
            guard pairingValid(access.authority) else { throw refusal(.revoked) }
        default: throw Refusal(.revoked)
        }
        guard authorized(access.scope, access.authority) else { throw refusal(.revoked) }
    }

    /// Keep a pairing write/reset out from the last check through staging
    /// or the single store mutation. Always take publication before secrets.
    func withAuthority<T>(_ intent: PickerIntent, _ body: () throws -> T) throws -> T {
        guard let op = intent.operation else { throw Refusal(.invalid) }
        UpgradeAuthority.publication.lock()
        defer { UpgradeAuthority.publication.unlock() }
        try check(.init(scope: .init(computer: op.computer, target: op.target), authority: intent.authority))
        return try body()
    }

    @MainActor
    func snapshot(_ access: Access) throws -> PickerSnapshot {
        try check(access)
        let snapshot: PickerSnapshot
        do {
            let epoch = try ReplacementEpoch.read()
            let store = try KeychainHelper.strictSnapshot()
            let doc = try SettingsPendingStore.read()
            let change = try status(doc, scope: access.scope, store: store)
            snapshot = try ownerProjection(store, scope: access.scope, epoch: epoch, change: change).snapshot
        } catch { throw Refusal(.unavailable) }
        try check(access)
        return snapshot
    }

    struct Projection {
        let stored: Store
        let routes: RoutePicker.Snapshot
        let snapshot: PickerSnapshot
    }

    @MainActor
    func ownerProjection(_ store: Store, scope: Scope, epoch: Int,
                         change: PickerSnapshot.Change? = nil) throws -> Projection {
        try ownerProjection(store, scope: scope, epoch: epoch, change: change, tables: .init())
    }

    func ownerProjection(_ store: Store, scope: Scope, epoch: Int, change: PickerSnapshot.Change? = nil,
                         tables: RoutePicker.Levels) throws -> Projection {
        #if os(macOS) && SWIFT_PACKAGE
        if let localExtra {
            guard localExtra.scope == scope else { throw Refusal(.stale) }
            return try localExtra.ownerProjection(store, epoch: epoch, change: change, tables: tables)
        }
        #endif
        return try Self.project(store, scope: scope, epoch: epoch, change: change, tables: tables)
    }

    @MainActor private func status(_ doc: SettingsPendingStore.Document, scope: Scope, store: Store) throws -> PickerSnapshot.Change? {
        guard let receipt = doc.picker else { return nil }
        // The assistant's key, or the computer's, changed after the choice.
        // One that still waits is shown. A finished one is no longer needed.
        if let made = receipt.scope, made != scope {
            guard made.target.id == scope.target.id, made.target.generation == scope.target.generation,
                  let change = doc.slots["ai"]?.staged?.change, change.id == receipt.id,
                  let intent = change.pickerIntent, intent.authority == .app,
                  let op = intent.operation, case .pick(let choice) = op.action else { return nil }
            return try .init(operationID: op.operationID, status: .pending, selection: choice.selection)
        }
        #if os(macOS) && SWIFT_PACKAGE
        if let localExtra {
            let operation = try localExtra.decode(Data(receipt.body.utf8))
            let intent = PickerIntent(operation, authority: .app)
            guard receipt.body.utf8.elementsEqual(intent.body.utf8), receipt.id == intent.receiptID(for: operation),
                  let records = doc.callerRequests?.filter({ $0.id == receipt.id }), records.count == 1,
                  let record = records.first, record.digest == intent.digest, record.phonePicker == nil,
                  record.pickerAttempt == nil else { throw Refusal(.unavailable) }
            if receipt.code == "pending" {
                guard let stage = doc.slots["ai"]?.staged, HostLocalPicker.matches(stage, in: doc, scope: scope)
                else { throw Refusal(.unavailable) }
            }
            return try .init(operationID: operation.operationID, status: .init(rawValue: receipt.code) ?? .failed,
                             selection: localExtra.checkedSelection(operation, store: store))
        }
        #endif
        return try receipt.change(for: scope)
    }

    /// Use the same write-free carrier migration, login checks and wire
    /// effort tables as route_picker. Never rebuild a missing named server
    /// from a stale runtime carrier. No partial/truncated projections.
    @MainActor
    static func project(_ base: Store, scope: Scope, epoch: Int,
                        change: PickerSnapshot.Change? = nil) throws -> Projection {
        try project(base, scope: scope, epoch: epoch, change: change, tables: .init())
    }

    static func project(_ base: Store, scope: Scope, epoch: Int, change: PickerSnapshot.Change? = nil,
                        tables: RoutePicker.Levels) throws -> Projection {
        try projection(base, scope: scope, epoch: epoch, change: change, tables: tables, domain: "picker_v2") { basis in
            try PickerBasis(computer: scope.computer, target: scope.target, basis: basis)
        }
    }

    fileprivate static func projection(_ base: Store, scope: Scope, epoch: Int, change: PickerSnapshot.Change?,
                                       tables: RoutePicker.Levels, domain: String,
                                       contextFor: (String) throws -> PickerBasis) throws -> Projection {
        let original = try ProviderAccounts.servers(base)
        for profile in [ProviderProfiles.Profile.custom, .local] {
            guard let id = base[ProviderServers.bindingKey(profile)],
                  let carrier = ProviderServers.carrierState(profile, base) else { continue }
            guard let saved = original.first(where: { $0.id == id }),
                  ProviderAccounts.sameAccount(saved, carrier) else { throw Refusal(.unavailable) }
        }
        let (stored, routes) = RoutePicker.selection(RoutePicker.projectedStore(base), from: base, tables: tables)
        let servers = try ProviderAccounts.servers(stored)
        let providers = try routes.rows.map { row -> PickerProvider in
            let router = row.id == "openrouter"
            let label: String
            if let profile = ProviderProfiles.Profile(rawValue: row.id) {
                label = profile.displayName
            } else if let server = servers.first(where: { "server:" + $0.id == row.id }) {
                guard !CredentialCatalog.looksLikeCredential(server.id, store: stored) else { throw Refusal(.invalid) }
                label = server.name.contains("://") || server.name.contains(server.baseURL)
                    || CredentialCatalog.looksLikeCredential(server.name, store: stored) ? row.id : server.name
            } else { throw Refusal(.unavailable) }
            guard let effort = PickerEffort(rawValue: row.effort) else { throw Refusal(.unavailable) }
            var models = try row.models.map { entry -> PickerModel in
                if router { return try routerModel(entry.id, stored, tables: tables) }
                guard !CredentialCatalog.unsafeModelInput(entry.id, store: stored) else { throw Refusal(.invalid) }
                let levels = entry.efforts.compactMap(PickerEffort.init(rawValue:))
                guard levels.count == entry.efforts.count, let preferred = PickerEffort(rawValue: entry.defaultEffort)
                else { throw Refusal(.unavailable) }
                return try PickerModel(id: entry.id, label: entry.label, efforts: levels, defaultEffort: preferred)
            }
            if router, let map = OpenRouterPinMap.state(stored).map {
                for id in map.models.keys.sorted() where !models.contains(where: { $0.id == id }) {
                    models.append(try routerModel(id, stored, tables: tables))
                }
            }
            return try PickerProvider(id: row.id, label: label, model: row.model, effort: effort, models: models)
        }
        // v1 deliberately ignores a key-only rotation. Include the resolved
        // accounts and original server bindings in v2's opaque digest only.
        let keys = ProviderAccounts.fixed + [KeychainHelper.openAICompatibleApiKeyKey,
            ProviderProfiles.customApiKeyKey, ProviderServers.listKey, OpenRouterPinMap.storageKey,
            OpenRouterPinMap.legacyKey, SettingsWriter.attemptMarkerKey("ai")]
        let revision = SettingsDigest.of(pairs: base.filter { keys.contains($0.key) })
        let rows = LinkJSON.array(providers.map(\.json))
        let inputs = LinkJSON.array([.string(domain), .string(scope.computer.hex), scope.target.json,
                                     .integer(Int64(epoch)), .string(routes.basis), .string(revision), rows])
        let context = try contextFor(OpenRouterPinMap.sha256(inputs.encoded()))
        let snapshot = try PickerSnapshot(context: context, providers: providers, active: routes.active, change: change)
        guard safe(snapshot.json.encoded(), store: stored) else { throw Refusal(.unavailable) }
        return Projection(stored: stored, routes: routes, snapshot: snapshot)
    }

    // Labels and custom model IDs are user input. Do not echo an endpoint
    // or a credential copied into one, including a listing's provider name.
    static func safe(_ text: String, store: Store) -> Bool {
        let servers = ProviderServers.decode(store) ?? []
        let secrets = store.compactMap { key, value -> String? in
            guard key != ProviderServers.listKey, let role = CredentialCatalog.treatment(forKey: key),
                  role != .notSecret else { return nil }
            return value
        }
        let privateValues = secrets + servers.compactMap(\.apiKey) + servers.map(\.baseURL)
        return !text.contains("://") && !privateValues.contains { $0.utf8.count >= 6 && text.contains($0) }
    }

    @MainActor
    static func routerModel(_ id: String, _ store: Store) throws -> PickerModel {
        try routerModel(id, store, tables: .init())
    }

    static func routerModel(_ id: String, _ store: Store, tables: RoutePicker.Levels) throws -> PickerModel {
        guard validPath(id), !CredentialCatalog.unsafeModelInput(id, store: store),
              OpenRouterPinMap.state(store).isReadable else { throw Refusal(.invalid) }
        let preset = OpenRouterPresets.preset(forModel: id)
        let status = OpenRouterPresets.hostStatus(model: id, store: store)
        let host: PickerHost
        switch status.state {
        case .autoWillPin: host = .preset
        case .autoPinned where status.hosts.count == 1 && status.hosts.first == preset?.autoHost: host = .preset
        case .autoPinned, .userHost, .pendingLegacy:
            if status.hosts.count == 1, let slug = status.hosts.first, OpenRouterHostRows.isOfferable(slug),
               !CredentialCatalog.looksLikeCredential(slug, store: store),
               (try? PickerHost(value: slug)) == .company(slug) { host = .company(slug) }
            else { host = .remembered }
        default: host = .automatic
        }
        return try PickerModel(id: id, label: preset?.label ?? id,
            efforts: tables.router.compactMap(PickerEffort.init(rawValue:)),
            defaultEffort: .high, host: host, preset: preset?.autoHost)
    }

    static func validPath(_ model: String) -> Bool {
        OpenRouterPinMap.isValidModelID(model)
            && model.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                        || "-_.:~".utf8.contains($0)
                }
            }
    }
}

#if os(macOS) && SWIFT_PACKAGE
extension LocalExtraPicker {
    @MainActor
    func project(_ store: PickerService.Store, epoch: Int,
                 change: (operation: AssistantOperation, status: PickerSnapshot.Change.Status)? = nil) throws -> PickerSnapshot {
        // RoutePicker verifies configured ChatGPT models against external
        // login files. A dictionary alone cannot establish that state.
        guard epoch >= 0, ProviderProfiles.configuredModel(.chatgpt, value: { HostStoredState.nonEmpty(store, $0) }) == nil
        else { throw PickerService.Refusal(.unavailable) }
        let display = try change.map { item in
            try PickerSnapshot.Change(operationID: item.operation.operationID, status: item.status,
                                      selection: checkedSelection(item.operation, store: store))
        }
        return try ownerProjection(store, epoch: epoch, change: display).snapshot
    }

    // The live owner goes through RoutePicker's normal login checks.
    @MainActor
    func ownerProjection(_ store: PickerService.Store, epoch: Int,
                         change: PickerSnapshot.Change?) throws -> PickerService.Projection {
        try ownerProjection(store, epoch: epoch, change: change, tables: .init())
    }

    func ownerProjection(_ store: PickerService.Store, epoch: Int, change: PickerSnapshot.Change?,
                         tables: RoutePicker.Levels) throws -> PickerService.Projection {
        try PickerService.projection(store, scope: scope, epoch: epoch, change: change, tables: tables,
                                     domain: "local_extra_picker_v2") { basis in
            try PickerBasis(localExtraComputer: scope.computer, target: scope.target, basis: basis)
        }
    }
}
#endif
