import BrigliaLink
import Foundation

/// The host's quick picker only selects existing routes. Both status and
/// apply use this projection, including the inactive profiles' own slots.
enum RoutePicker {
    typealias Profile = ProviderProfiles.Profile
    typealias Object = [String: Any]

    struct Model {
        let id: String
        let label: String
        let efforts: [String]
        let defaultEffort: String

        var json: Object {
            ["id": id, "label": label, "efforts": efforts, "default_effort": defaultEffort]
        }
    }

    struct Row {
        let id: String
        let model: String
        let effort: String
        let models: [Model]
        let profileModel: String
        let profileEffort: String?

        var json: Object {
            var out: Object = ["id": id, "model": model, "effort": effort, "models": models.map(\.json)]
            if !profileModel.utf8.elementsEqual(model.utf8) { out["profile_model"] = profileModel }
            if let profileEffort, profileEffort != effort { out["profile_effort"] = profileEffort }
            return out
        }
    }

    struct Snapshot {
        var rows: [Row] = []
        var active: String?
        var basis = OpenRouterPinMap.sha256("route_picker_v1:unavailable")
        /// Who runs each OpenRouter model, as saved. The basis covers it.
        var hosts: [String: PickerModel] = [:]
        var official: SIWCSettingsOp?
        var legacy: SettingsSubscriptionExpectation?
        /// The shared ChatGPT account, for an additional assistant that has
        /// not chosen it yet. Only choosing it writes these keys.
        fileprivate var offer: [String: String?]?
        // Private commit precondition only. Never part of json or basis.
        fileprivate var backingKey: String?

        var json: Object {
            var out: Object = ["providers": rows.map(\.json), "basis": basis]
            if let active { out["active"] = active }
            if !hosts.isEmpty { out["hosts"] = hosts.mapValues(RoutePicker.hostFields) }
            return out
        }
    }

    static func hostFields(_ model: PickerModel) -> Object {
        var out: Object = ["host": (model.host ?? .automatic).value]
        if let preset = model.preset { out["preset"] = preset }
        return out
    }

    /// The caller-id handler checks the id itself. Reject duplicate JSON
    /// members before Foundation's dictionary can hide one from validation.
    nonisolated static func validEnvelope(_ object: Object, data: Data) -> Bool {
        guard Set(object.keys) == ["request_id", "accept_pending", "route_picker"],
              let flag = object["accept_pending"], BashTools.isJSONBoolean(flag), flag as? Bool == true,
              (try? LinkJSON.parse(bytes: Array(data), maximumBytes: data.count)) != nil else { return false }
        return true
    }

    nonisolated static func validID(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !value.contains("://")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    // Match scheme and host case-insensitively, but keep the port and
    // path (including escapes and case) distinct. Host affinity alone
    // does not establish that a key belongs to the fixed Go endpoint.
    private static func sameEndpoint(_ lhs: String?, _ rhs: String?) -> Bool {
        func parts(_ raw: String?) -> URLComponents? {
            guard let raw, let base = ProviderServers.normalizeBase(raw) else { return nil }
            return URLComponents(string: base)
        }
        guard let a = parts(lhs), let b = parts(rhs), let host = a.percentEncodedHost else { return false }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && host.lowercased() == b.percentEncodedHost?.lowercased()
            && a.port == b.port && a.percentEncodedPath.utf8.elementsEqual(b.percentEncodedPath.utf8)
    }

    /// Where the outgoing slot survives a replacement. A native route
    /// can still have a dormant compatible slot left by an earlier hop.
    /// Compare the actual bytes, never a mask, digest or trimmed secret.
    private static func backingKey(_ base: [String: String], in stored: [String: String]) -> String? {
        guard let slot = base[KeychainHelper.openAICompatibleApiKeyKey], !slot.isEmpty else { return nil }
        let endpoint = base[KeychainHelper.openAICompatibleBaseURLKey]
        let active = ProviderServers.activeProfileRaw(base).flatMap(Profile.init(rawValue:))
        func matches(_ value: String?) -> Bool { value?.utf8.elementsEqual(slot.utf8) == true }
        func belongs(to profile: Profile) -> Bool {
            active == nil || active == .local || active == .openrouter || active == profile
        }
        if belongs(to: .opencode), sameEndpoint(endpoint, OpenCodeGo.baseURL),
           matches(stored[ProviderProfiles.opencodeApiKeyKey]) { return ProviderProfiles.opencodeApiKeyKey }
        if belongs(to: .openai), sameEndpoint(endpoint, "https://api.openai.com/v1"),
           matches(stored[ProviderProfiles.openaiApiKeyKey]) { return ProviderProfiles.openaiApiKeyKey }
        // The legacy login mirrors a generation, not an API key.
        if belongs(to: .chatgpt), stored[ChatGPTRoute.routeKey] == nil,
           sameEndpoint(endpoint, SubscriptionEndpoint.inference),
           matches(stored[ProviderProfiles.subscriptionGenerationKey]) { return ProviderProfiles.subscriptionGenerationKey }
        guard belongs(to: .custom) else { return nil }
        if sameEndpoint(endpoint, stored[ProviderProfiles.customBaseURLKey]),
           matches(stored[ProviderProfiles.customApiKeyKey]) { return ProviderProfiles.customApiKeyKey }
        if ProviderServers.decode(stored)?.contains(where: {
            matches($0.apiKey) && sameEndpoint(endpoint, $0.baseURL)
        }) == true { return ProviderServers.listKey }
        return nil
    }

    /// The old ChatGPT login puts its generation into the slot, never a key.
    /// It stays there when another provider takes over, and after a sign-out
    /// or a new sign-in no saved copy matches it. Nothing is lost with it.
    private static func holdsOldLogin(_ base: [String: String]) -> Bool {
        guard sameEndpoint(base[KeychainHelper.openAICompatibleBaseURLKey], SubscriptionEndpoint.inference) else { return false }
        switch ProviderServers.activeProfileRaw(base).flatMap(Profile.init(rawValue:)) {
        case nil, .openrouter, .local, .chatgpt: return true
        case .opencode, .openai, .custom: return false
        }
    }

    /// Run legacy inference in a disposable overlay. Pre-bind only the
    /// carriers that reconcile would otherwise give a random ID. Reserve
    /// both bindings (including dangling ones) and every existing list ID.
    nonisolated static func projectedStore(_ base: [String: String]) -> [String: String] {
        let box = SettingsCaptureBox(base: base)
        SettingsCapture.$current.withValue(box) { ProviderProfiles.migrateActiveProfile() }
        var store = box.snapshot()
        if store != base, store[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue {
            // Never infer a different endpoint over an existing carrier,
            // or transfer a key from a different Go URL to the fixed one.
            if store[ProviderProfiles.activeProfileKey] == Profile.custom.rawValue {
                if let old = HostStoredState.nonEmpty(base, ProviderProfiles.customBaseURLKey),
                   old != store[ProviderProfiles.customBaseURLKey] {
                    store = base
                } else if ProviderServers.carrierState(.custom, base) != nil {
                    store = base
                    store[ProviderProfiles.activeProfileKey] = Profile.custom.rawValue
                } else {
                    store[ProviderProfiles.customProtocolKey] = base[ProviderProfiles.runtimeProtocolKey]
                    store[ProviderProfiles.customNativeMediaKey] = base[ProviderProfiles.runtimeNativeMediaKey]
                }
            } else if ProviderServers.normalizeBase(base[KeychainHelper.openAICompatibleBaseURLKey] ?? "") != OpenCodeGo.baseURL {
                store = base
            } else if ProviderProfiles.keysConfigured(.opencode, value: { HostStoredState.nonEmpty(base, $0) }) {
                store = base
                store[ProviderProfiles.activeProfileKey] = Profile.opencode.rawValue
            }
        }
        return projectedServers(store)
    }

    nonisolated static func projectedServers(_ input: [String: String]) -> [String: String] {
        var store = input
        guard let list = ProviderServers.decode(store) else { return store }
        let carriers: [Profile] = [.local, .custom]
        var reserved = Set(list.map(\.id))
        reserved.formUnion(carriers.compactMap { HostStoredState.nonEmpty(store, ProviderServers.bindingKey($0)) })
        var seen = Set<String>()
        for carrier in carriers {
            let key = ProviderServers.bindingKey(carrier)
            if let bound = HostStoredState.nonEmpty(store, key), seen.insert(bound).inserted { continue }
            guard let server = ProviderServers.carrierState(carrier, store) else { continue }
            let address = ProviderServers.normalizeBase(server.baseURL) ?? ""
            var salt = 0
            while true {
                let digest = OpenRouterPinMap.sha256("route_picker_v1:\(carrier.rawValue):\(salt):\(address)")
                let id = ProviderServers.idPrefix + String(digest.prefix(8))
                if reserved.insert(id).inserted { store[key] = id; break }
                salt += 1
            }
        }
        try? ProviderServers.reconcile(&store)
        return store
    }

    nonisolated static func profileEffort(_ profile: Profile) -> String? {
        if profile == .chatgpt, KeychainHelper.load(key: ChatGPTRoute.routeKey) == "siwc" {
            return HostStoredState.nonEmpty(KeychainHelper.loadSnapshot(), ChatGPTRoute.siwcEffortKey)
        }
        return ProviderProfiles.configuredEffort(profile)
    }

    private static func choices(_ profile: Profile, saved: String) -> [(id: String, label: String)] {
        var items: [(id: String, label: String)]
        switch profile {
        case .chatgpt: items = ResponsesAdapter.subscriptionPickerChoices(saved: saved)
        case .openrouter: items = OpenRouterPresets.choices(saved: saved).map { ($0.id, $0.label) }
        case .opencode: items = OpenCodeGo.choices.map { ($0.id, $0.label) }
        case .openai, .local, .custom: items = []
        }
        if !items.contains(where: { $0.id == saved }) {
            items.append((saved, HostStoredState.modelLabel(profile, saved)))
        }
        return items
    }

    /// Resolve exactly what the request builder sends. In particular Go's
    /// chat transport folds the value *after* its cross-protocol adaptation.
    private static func effectiveEffort(_ raw: String?, profile: Profile, model: String, responses: Bool) -> String {
        if profile == .local { return "default" }
        if profile == .openrouter { return raw ?? "high" }
        if responses {
            return (profile == .opencode ? OpenCodeGo.compatibleEffort(raw, for: model) : raw) ?? "default"
        }
        return OpenRouterService.openAICompatibleChatReasoning(effort: raw, model: model,
            onOpenCodeRuntime: profile == .opencode).reasoningEffort ?? "default"
    }

    /// The effort saved with the provider in use. A local server has none.
    private static func runtimeEffort(_ profile: Profile, _ stored: [String: String]) -> String? {
        switch profile {
        case .local: return nil
        case .openrouter: return HostStoredState.nonEmpty(stored, KeychainHelper.openRouterReasoningEffortKey)
        default: return stored[KeychainHelper.openAICompatibleReasoningEffortKey]
        }
    }

    /// The AI an assistant uses, decided from one snapshot of its own
    /// settings alone, so any assistant's will do. For display only. nil
    /// when they name no complete provider and model.
    static func running(_ stored: [String: String]) -> HostDisplayRoster.AI? {
        guard let profile = HostStoredState.nonEmpty(stored, ProviderProfiles.activeProfileKey).flatMap(Profile.init(rawValue:)),
              let model = HostStoredState.effectiveModel(profile, stored) else { return nil }
        let responses = ProviderProfiles.runtimeProtocolValue(stored: stored, model: nil) == ProviderWireProtocol.responses.rawValue
        return .init(label: HostStoredState.modelLabel(profile, model),
                     effort: effectiveEffort(runtimeEffort(profile, stored), profile: profile, model: model, responses: responses))
    }

    // Take only the effort tables from the actor. A creation worker can
    // then project routes and check external login stores on its own task.
    struct Levels: Sendable {
        let router: [String]
        let compatible: [String]

        @MainActor init() {
            router = ConversationManager.effortLevels(for: .openRouter)
            compatible = ConversationManager.effortLevels(for: .openAICompatible)
        }
    }

    private static func efforts(_ profile: Profile, model: String, responses: Bool, tables: Levels) -> [String] {
        if profile == .local { return ["default"] }
        if profile == .openrouter { return tables.router }
        if responses {
            let levels = ResponsesAdapter.allowedEfforts(model: model)
            return ["default"] + levels.filter { effectiveEffort($0, profile: profile, model: model, responses: true) == $0 }
        }
        var result = ["default"]
        for level in tables.compatible {
            let sent = effectiveEffort(level, profile: profile, model: model, responses: false)
            if !result.contains(sent) { result.append(sent) }
        }
        return result
    }

    private static func row(_ profile: Profile, server: ProviderServers.Server? = nil,
                            model savedModel: String, saved: String?, stored: [String: String], active: String?,
                            tables: Levels) -> Row? {
        let id = server.map { "server:" + $0.id } ?? profile.rawValue
        guard validID(savedModel), saved.map(validID) ?? true,
              profile != .openrouter || OpenRouterPinMap.isValidModelID(savedModel) else { return nil }
        var model = savedModel
        var raw = saved
        if id == active {
            // A displayable native profile on an old install may still
            // lack the runtime selection required for an effort-only edit.
            guard ProviderReadiness.isReady(stored),
                  let running = HostStoredState.effectiveModel(profile, stored, server: server) else { return nil }
            model = running
            if profile != .local { raw = runtimeEffort(profile, stored) }
        }
        guard validID(model), raw != "default" else { return nil }
        let responses = server?.responses ?? (ProviderProfiles.wireProtocol(profile, model: model) == .responses)
        let current = effectiveEffort(raw, profile: profile, model: model, responses: responses)
        var items = choices(profile, saved: savedModel)
        if !items.contains(where: { $0.id == model }) {
            items.append((model, HostStoredState.modelLabel(profile, model)))
        }
        let models = items.map { item -> Model in
            let wire = server?.responses ?? (ProviderProfiles.wireProtocol(profile, model: item.id) == .responses)
            var levels = efforts(profile, model: item.id, responses: wire, tables: tables)
            // A saved max on a pass-through chat endpoint remains selectable.
            if item.id == model, !wire, current == "max", !levels.contains(current) { levels.append(current) }
            let preferred = profile == .openai || server != nil ? "default" : "high"
            return Model(id: item.id, label: item.label, efforts: levels,
                         defaultEffort: levels.contains(preferred) ? preferred : levels[0])
        }
        guard models.contains(where: { $0.id.utf8.elementsEqual(model.utf8) && $0.efforts.contains(current) }) else { return nil }
        return Row(id: id, model: model, effort: current, models: models, profileModel: savedModel, profileEffort: saved)
    }

    /// Keep ordinary provider status unchanged. Only the picker can commit
    /// this overlay. Never seed over a partial profile, materialize a
    /// different key, or duplicate an already backed key into a new profile.
    @MainActor static func selection(_ projected: [String: String], from base: [String: String])
        -> (store: [String: String], snapshot: Snapshot) {
        selection(projected, from: base, tables: Levels())
    }

    static func selection(_ projected: [String: String], from base: [String: String], tables: Levels)
        -> (store: [String: String], snapshot: Snapshot) {
        var stored = projected
        for key in [ProviderProfiles.opencodeApiKeyKey, ProviderProfiles.customApiKeyKey] {
            guard let inferred = projected[key] else { continue }
            if base[key]?.utf8.elementsEqual(inferred.utf8) == true {
                if key == ProviderProfiles.customApiKeyKey,
                   base[ProviderProfiles.customBaseURLKey] != projected[ProviderProfiles.customBaseURLKey] {
                    stored = projectedServers(base)
                }
                continue
            }
            if base[key]?.isEmpty == false || backingKey(base, in: base) != nil || backingKey(base, in: projected) != key {
                stored = projectedServers(base)
                break
            }
        }
        // Reconcile treats a bound carrier as authoritative. Never commit
        // that merge if it would replace a different saved server key.
        let servers = ProviderServers.decode(stored) ?? []
        if base[ProviderServers.listKey] != stored[ProviderServers.listKey], let previous = ProviderServers.decode(base) {
            for old in previous where old.keyed {
                let retained = servers.contains {
                    $0.id == old.id && $0.baseURL.utf8.elementsEqual(old.baseURL.utf8)
                        && $0.apiKey?.utf8.elementsEqual((old.apiKey ?? "").utf8) == true
                }
                if !retained { return (base, choicesSnapshot(base, original: base, servers: [], tables: tables)) }
            }
        }
        return (stored, choicesSnapshot(stored, original: base, servers: servers, tables: tables))
    }

    @MainActor static func snapshot(_ projected: [String: String], migratingFrom base: [String: String]? = nil) -> Snapshot {
        selection(projected, from: base ?? projected).snapshot
    }

    /// Also used by creation with the captured selection fields and mode.
    /// No settings or directory lookup when the caller supplies the mode.
    nonisolated static func legacyLogin(_ stored: [String: String], multi: Bool? = nil) -> SettingsSubscriptionExpectation? {
        let directory = SubscriptionSharing.storeDirectory(stored: stored)
        guard stored[ChatGPTRoute.routeKey] == nil,
              let state = try? SubscriptionAuthStore(directory: directory).read(),
              let credential = state.credential, state.pendingLogin == nil,
              ProviderProfiles.chatgptLoginConfigured(state, value: { HostStoredState.nonEmpty(stored, $0) },
                                                      stored: stored, multi: multi)
        else { return nil }
        let account = SubscriptionSharing.fingerprint(credential.account)
        // Explicit /provider may choose a new shared account.
        // A model picker can only follow the same account.
        let bound = stored[SubscriptionSharing.accountFingerprintKey]
        guard bound == nil || bound == account,
              stored[ProviderProfiles.subscriptionGenerationKey] == state.generation || bound == account
        else { return nil }
        var login = SettingsSubscriptionExpectation(store: directory.path, generation: state.generation,
                                                    requireUsable: true, requireNoPending: true)
        login.accountFingerprint = account
        return login
    }

    private static func choicesSnapshot(_ settings: [String: String], original: [String: String],
                                        servers: [ProviderServers.Server], tables: Levels) -> Snapshot {
        let offer = SIWCSelection.sharedOffer(settings)
        var stored = settings
        for (key, value) in offer ?? [:] { stored[key] = value }
        return SettingsCapture.evaluate(store: stored) {
            var result = Snapshot()
            result.offer = offer
            var routing: Object = [:]
            let active = ProviderServers.activeServerID(stored).map { "server:" + $0 } ?? ProviderServers.activeProfileRaw(stored)
            for profile in [Profile.openrouter, .chatgpt, .opencode, .openai] {
                guard let model = ProviderProfiles.configuredModel(profile) else { continue }
                let official = profile == .chatgpt && SIWCSelection.selectsSIWC(stored)
                let effort = profileEffort(profile)
                let textOnly = official ? stored[ChatGPTRoute.siwcTextOnlyKey] == "true" : ProviderProfiles.textOnly(profile)
                if profile == .chatgpt {
                    if official {
                        // Capture writes only net additions/changes. Inferred
                        // credentials cannot be carried by a SIWC operation.
                        // Deletions also need the outgoing-slot check below.
                        if stored.contains(where: { key, value in
                            original[key] != value && SettingsKeyRoles.role(key) == .credential
                        }) { continue }
                        guard let op = SIWCSettingsOp.reactivation(stored: stored) else { continue }
                        result.official = op
                        routing["official"] = [op.registrationFingerprint, op.identityFingerprint, op.projectedGeneration]
                    } else {
                        guard let login = legacyLogin(stored), let account = login.accountFingerprint else { continue }
                        result.legacy = login
                        routing["legacy"] = [login.generation, account]
                    }
                    routing["scope"] = SubscriptionSharing.scope(stored: stored).rawValue
                } else if !ProviderProfiles.isConfigured(profile) { continue }
                guard let row = row(profile, model: model, saved: effort, stored: stored, active: active,
                                    tables: tables) else { continue }
                result.rows.append(row)
                if let textOnly { routing[row.id] = textOnly }
            }

            // Only project endpoint identity and capabilities into the hash.
            // Neither the serialized server list nor masked keys belong here.
            // A keyed server takes over the custom slots. A partial
            // carrier may have no corresponding list entry to retain it.
            let carrierKey = stored[ProviderProfiles.customApiKeyKey] ?? ""
            let canReplaceCarrier = carrierKey.isEmpty || servers.contains {
                $0.apiKey?.utf8.elementsEqual(carrierKey.utf8) == true
                    && sameEndpoint($0.baseURL, stored[ProviderProfiles.customBaseURLKey])
            }
            for server in servers {
                guard validID(server.id), servers.filter({ $0.id == server.id }).count == 1,
                      canReplaceCarrier || (!server.keyed && server.id != stored[ProviderServers.customBindingKey]),
                      ProviderServers.normalizeBase(server.baseURL) != nil,
                      // Saving checks the address. One that is saved can be used, so it is in the list too.
                      !server.keyed || !OpenRouterPinMap.trimmed(server.apiKey).isEmpty,
                      server.wireProtocol == nil || server.responses || server.wireProtocol == ProviderWireProtocol.chatCompletions.rawValue,
                      !server.responses || (try? ResponsesAdapter.endpoint(server.baseURL)) != nil,
                      let row = row(server.carrier, server: server, model: server.model, saved: server.effort,
                                    stored: stored, active: active, tables: tables)
                else { continue }
                result.rows.append(row)
                routing[row.id] = ["endpoint": server.baseURL, "keyed": server.keyed, "responses": server.responses,
                                   "native": server.nativeToolMedia ?? true, "text_only": server.textOnly] as Object
            }
            if result.rows.contains(where: { $0.id == active }) { result.active = active }
            for key in [ProviderProfiles.activeProfileKey, KeychainHelper.llmProviderKey, ProviderProfiles.runtimeProtocolKey,
                        ProviderProfiles.runtimeNativeMediaKey, KeychainHelper.textOnlyModelEnabledKey,
                        KeychainHelper.openRouterModelKey, KeychainHelper.openRouterReasoningEffortKey,
                        ProviderProfiles.opencodeModelKey, ProviderProfiles.opencodeReasoningEffortKey,
                        ProviderProfiles.openaiModelKey, ProviderProfiles.openaiEffortKey,
                        ProviderProfiles.subscriptionModelKey, ProviderProfiles.subscriptionEffortKey,
                        ChatGPTRoute.routeKey, ChatGPTRoute.siwcModelKey, ChatGPTRoute.siwcEffortKey,
                        ChatGPTRoute.siwcGenerationKey, ProviderProfiles.subscriptionGenerationKey,
                        SubscriptionSharing.accountFingerprintKey,
                        ProviderServers.customBindingKey, ProviderServers.localBindingKey] {
                routing[key] = stored[key]
            }
            if stored[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue {
                routing["runtime_model"] = stored[KeychainHelper.openAICompatibleModelKey]
                routing["runtime_effort"] = stored[KeychainHelper.openAICompatibleReasoningEffortKey]
                if let base = stored[KeychainHelper.openAICompatibleBaseURLKey] {
                    routing["runtime_endpoint"] = ProviderServers.normalizeBase(base)
                }
            }
            if result.rows.contains(where: { $0.id == Profile.openrouter.rawValue }) {
                routing["legacy_hosts"] = OpenRouterPinMap.legacySlugs(stored)
                routing["pin_revision"] = OpenRouterPinMap.revisionKey(stored)
                if let map = OpenRouterPinMap.state(stored).map {
                    routing["hosts"] = map.models.mapValues { [$0.by.rawValue] + $0.hosts }
                    routing["upgrade_model"] = map.upgrade?.model
                }
            }
            // Sorted JSON gives a stable, unambiguous digest across processes.
            let projection: Object = ["route_picker_v1": result.rows.map(\.json), "routing": routing]
            guard let digest = SettingsCallerRequests.digest(of: projection) else { return Snapshot() }
            result.basis = digest
            // Apply the same restrictions to status and forced submissions.
            // Keep credential equality out of the public change detector:
            // rotating a key alone cannot change the basis (RP4).
            result.backingKey = backingKey(original, in: stored)
            if let slot = original[KeychainHelper.openAICompatibleApiKeyKey], !slot.isEmpty,
               result.backingKey == nil, !holdsOldLogin(original) {
                let local = Set(servers.filter { !$0.keyed }.map { "server:" + $0.id })
                result.rows = result.rows.compactMap { row in
                    if row.id == Profile.openrouter.rawValue || local.contains(row.id) { return row }
                    // The running model's effort-only path never activates
                    // its profile. A model change would reload the saved key.
                    guard row.id == active, row.id != Profile.chatgpt.rawValue,
                          stored[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue else { return nil }
                    return Row(id: row.id, model: row.model, effort: row.effort,
                               models: row.models.filter { $0.id.utf8.elementsEqual(row.model.utf8) },
                               profileModel: row.profileModel, profileEffort: row.profileEffort)
                }
                result.official = nil
                result.legacy = nil
                if !result.rows.contains(where: { $0.id == active }) { result.active = nil }
            }
            for model in result.rows.first(where: { $0.id == Profile.openrouter.rawValue })?.models ?? [] {
                // It names the model in a request to OpenRouter. Something private pasted into it must not go out with that.
                guard PickerService.safe(model.id, store: stored) else { continue }
                result.hosts[model.id] = try? PickerService.routerModel(model.id, stored, tables: tables)
            }
            return result
        }
    }

    private static let stale = SetupAPICore.APIError(code: "stale", message: "The saved routes changed. Read settings again.")
    private static let invalid = SetupAPICore.APIError(code: "invalid_value", message: "Choose an available provider, model and effort from route_picker.")

    /// Called only inside the setup-api capture, after caller-id replay.
    /// No user-supplied key, host list, endpoint or activation option enters
    /// any provider helper. The writer validates the capture again at idle.
    @MainActor static func apply(_ request: Object) async throws -> OpenRouterProviderPin.PinOutcome? {
        guard let capture = SettingsCapture.current, !capture.readOnly, request.count == 1,
              let choice = request["route_picker"] as? [String: String],
              choice.count == 4 || (choice.count == 5 && choice["host"] != nil),
              let basis = choice["basis"], SIWCStore.wellFormedMAC(basis),
              let provider = choice["provider"], let model = choice["model"], let effort = choice["effort"]
        else { throw invalid }
        let base = KeychainHelper.loadSnapshot()
        let (stored, current) = selection(projectedStore(base), from: base)
        guard basis == current.basis else { throw stale }
        guard let row = current.rows.first(where: { $0.id.utf8.elementsEqual(provider.utf8) }),
              let selected = row.models.first(where: { $0.id.utf8.elementsEqual(model.utf8) }),
              selected.efforts.contains(effort) else { throw invalid }
        guard let pending = try? SettingsPendingStore.read(), pending.slots.values.allSatisfy(\.isEmpty) else {
            throw SetupAPICore.APIError(code: "conflict", message: SettingsWriter.pickerPendingMessage)
        }
        if let host = choice["host"] {
            // Only a model whose company the status names is asked about at OpenRouter.
            guard current.hosts[model] != nil else { throw invalid }
            try await captureHost(host, provider: provider, model: model, effort: effort,
                                  base: base, stored: stored, capture: capture)
            return nil
        }
        return try await captureRoute(row, model: model, effort: effort, current: current,
                                      base: base, stored: stored, capture: capture)
    }

    /// The same exact choice of company as for several assistants. OpenRouter
    /// must list the company now, and nothing else is chosen in its place.
    @MainActor private static func captureHost(_ value: String, provider: String, model: String, effort: String,
                                               base: [String: String], stored: [String: String],
                                               capture: SettingsCaptureBox) async throws {
        guard provider == Profile.openrouter.rawValue, let level = PickerEffort(rawValue: effort),
              let host = try? PickerHost(value: value),
              let selection = try? PickerSelection(provider: provider, model: model, effort: level, host: host)
        else { throw invalid }
        let endpoints = try await listed(model, stored)
        try Task.checkCancellation()
        capture.recordRoutePicker(provider)
        do {
            let offered = try PickerService.offer(model, endpoints, store: stored, tables: Levels())
            if base != stored { try KeychainHelper.transaction { $0 = stored } }
            try PickerService.captureRouter(selection, model: offered.model, rows: offered.rows, endpoints: endpoints,
                                            stored: stored, tables: Levels())
        } catch let refusal as PickerService.Refusal {
            throw refusal.code == .invalid ? invalid : unlisted
        } catch is OpenRouterProviderPin.PendingLegacyRefusal {
            throw SetupAPICore.APIError(code: "pending_legacy_pin", message: "Choose a host for the current model first.")
        } catch let failure as OpenRouterPinMap.PinMapError {
            throw SetupAPICore.APIError(code: "invalid_value", message: failure.localizedDescription,
                                        detail: failure == .capacity ? "hosts_full" : nil)
        } catch is OpenRouterProviderPin.StaleBasis { throw stale }
    }

    private static let unlisted = SetupAPICore.APIError(code: "host_unavailable", message: "OpenRouter does not list this host for the model. Nothing was saved.")

    private static func listed(_ model: String, _ stored: [String: String],
                               isolation: isolated (any Actor)? = #isolation) async throws -> [OpenRouterProviderPin.Endpoint] {
        guard let key = HostStoredState.nonEmpty(stored, KeychainHelper.openRouterApiKeyKey) else { throw unlisted }
        switch await PhoneStateSnapshot.fetchListing(model: model, apiKey: key) {
        case .ok(let list)? where !list.isEmpty && list.count <= OpenRouterProviderPin.HostListing.maxEndpoints: return list
        case .timeout?: throw SetupAPICore.APIError(code: "timeout", message: "OpenRouter did not answer in time.")
        case nil: throw CancellationError()
        default: throw SetupAPICore.APIError(code: "listing_failed", message: "Could not read the OpenRouter hosts.")
        }
    }

    /// Who runs one of the listed models now. Reads only, with the saved key.
    @MainActor static func hostsReply(_ model: String) async throws -> Object {
        let base = try KeychainHelper.strictSnapshot()
        let (stored, current) = selection(projectedStore(base), from: base, tables: Levels())
        guard current.hosts[model] != nil else { throw invalid }
        let endpoints = try await listed(model, stored)
        guard let offered = try? PickerService.offer(model, endpoints, store: stored, tables: Levels()) else { throw unlisted }
        let rows = offered.rows.map { ["slug": $0.slug, "name": $0.name, "degraded": $0.degraded] as Object }
        guard PickerService.safe(rows.map { "\($0["slug"] ?? "") \($0["name"] ?? "")" }.joined(separator: "\n"), store: stored)
        else { throw unlisted }
        return hostFields(offered.model).merging(["model": model, "basis": current.basis, "rows": rows]) { $1 }
    }

    /// Both pickers use the same validated profile activation and login
    /// preconditions. Only v1 reaches the implicit OpenRouter preset path.
    static func captureRoute(_ row: Row, model: String, effort: String, current: Snapshot,
                             base: [String: String], stored: [String: String],
                             capture: SettingsCaptureBox,
                             isolation: isolated (any Actor)? = #isolation) async throws -> OpenRouterProviderPin.PinOutcome? {
        let provider = row.id
        try Task.checkCancellation()
        // Only a validated selection can carry the projection to the writer.
        // Its expected values still refer to the unprojected on-disk store.
        capture.recordRoutePicker(provider)
        let level: String? = effort == "default" ? nil : effort
        let changedModel = !row.model.utf8.elementsEqual(model.utf8)
        let savedModel = row.profileModel.utf8.elementsEqual(model.utf8)
        let editingCurrent = current.active == provider && !changedModel
        if provider == Profile.chatgpt.rawValue {
            // These bindings are excluded from the generic route digest.
            for key in SettingsKeyRoles.maintenanceKeys { _ = capture.load(key) }
            _ = capture.load(KeychainHelper.openAICompatibleApiKeyKey)
            if let op = current.official { capture.recordReactivation(op) }
            else if let login = current.legacy { capture.expectSubscription(login) }
            else { throw stale }
        }
        if editingCurrent, effort == row.effort { return nil }
        // The route digest guards credential presence only. If the saved
        // copy rotates before commit (including at idle), refuse the switch.
        if !editingCurrent, provider != Profile.openrouter.rawValue, let key = current.backingKey { _ = capture.load(key) }
        if base != stored {
            // Inference can copy runtime or carrier credentials into new
            // slots. Guard their values privately like any transaction.
            try KeychainHelper.transaction { $0 = stored }
        }
        if provider == Profile.chatgpt.rawValue, let offer = current.offer { try KeychainHelper.saveBatch(offer) }
        // An effort edit on the running model must not copy a different
        // remembered model, credential, vision flag or endpoint into use.
        if editingCurrent, provider != Profile.openrouter.rawValue,
           stored[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue {
            try capture.write([KeychainHelper.openAICompatibleReasoningEffortKey: level])
            if let op = current.official, provider == Profile.chatgpt.rawValue {
                try capture.write([ChatGPTRoute.siwcGenerationKey: op.projectedGeneration])
            } else if let login = current.legacy, provider == Profile.chatgpt.rawValue,
                      stored[ProviderProfiles.subscriptionGenerationKey] != login.generation {
                try capture.write([ProviderProfiles.subscriptionGenerationKey: login.generation,
                                   KeychainHelper.openAICompatibleApiKeyKey: login.generation])
            }
            if savedModel {
                let key: String
                switch Profile(rawValue: provider) {
                case .opencode: key = ProviderProfiles.opencodeReasoningEffortKey
                case .openai: key = ProviderProfiles.openaiEffortKey
                case .chatgpt: key = current.official == nil ? ProviderProfiles.subscriptionEffortKey : ChatGPTRoute.siwcEffortKey
                default: key = ProviderProfiles.customReasoningEffortKey
                }
                try capture.write([key: level])
                if provider.hasPrefix("server:") { try KeychainHelper.transaction { try ProviderServers.reconcile(&$0) } }
            }
            return nil
        }
        if provider.hasPrefix("server:") {
            let id = String(provider.dropFirst("server:".count))
            do {
                let server = try ProviderServers.use(id)
                // A keyless server has no compatible runtime. Retire only
                // a redundant mirror of the keyed carrier when leaving it,
                // so later removal of that server leaves no orphan key.
                if !server.keyed, current.backingKey == ProviderProfiles.customApiKeyKey,
                   ProviderServers.carrierState(.custom, base) != nil,
                   ProviderServers.activeProfileRaw(stored) == Profile.custom.rawValue {
                    try KeychainHelper.delete(key: KeychainHelper.openAICompatibleApiKeyKey)
                }
                if server.keyed, effort != effectiveEffort(server.effort, profile: .custom, model: model, responses: server.responses) {
                    try KeychainHelper.saveBatch([ProviderProfiles.customReasoningEffortKey: level,
                                                  KeychainHelper.openAICompatibleReasoningEffortKey: level])
                    try KeychainHelper.transaction { try ProviderServers.reconcile(&$0) }
                }
            } catch let failure as ProviderServers.Failure {
                throw SetupAPICore.APIError(code: "activation_failed", message: failure.message)
            }
            return nil
        }
        guard let profile = Profile(rawValue: provider) else { throw invalid }
        switch profile {
        case .openrouter where changedModel:
            let section: Object = ["profile": provider, "model": model, "preset_host_pin": true]
            let (listing, fetchedAgainst) = try await SetupAPICore.openRouterListing(for: section)
            try Task.checkCancellation()
            if let listing {
                switch listing.result {
                case .failure(let error):
                    throw SetupAPICore.APIError(code: error.kind.rawValue, message: "Could not verify the OpenRouter hosts. Nothing was saved.")
                case .success(let endpoints) where endpoints.isEmpty:
                    throw SetupAPICore.APIError(code: "no_model", message: "OpenRouter has no hosts for this model.")
                default: break
                }
            }
            do {
                // All offered presets take images. Same-model selections
                // below leave both the saved vision choice and pins alone.
                return try OpenRouterProviderPin.saveOpenRouterProfile(
                    apiKey: stored[KeychainHelper.openRouterApiKeyKey], model: model, effort: level, textOnly: false,
                    listing: listing, presetHostPin: true, activate: true, expected: .of(stored),
                    expectedSettings: OpenRouterProviderPin.settingsDigest(stored), listingBasis: fetchedAgainst).outcome
            } catch is OpenRouterProviderPin.PendingLegacyRefusal {
                throw SetupAPICore.APIError(code: "pending_legacy_pin", message: "Choose a host for the current model first.")
            } catch is OpenRouterPinMap.PinMapError { throw invalid }
        case .openrouter:
            if row.effort != effort {
                try KeychainHelper.saveBatch([KeychainHelper.openRouterReasoningEffortKey: level])
            }
            if editingCurrent { return nil }
        case .opencode:
            if !savedModel {
                guard let entry = OpenCodeGo.catalogEntry(for: model) else { throw invalid }
                try KeychainHelper.saveBatch([ProviderProfiles.opencodeModelKey: model,
                                              ProviderProfiles.opencodeTextOnlyKey: entry.textOnly ? "true" : "false"])
            }
            if !savedModel || effectiveEffort(row.profileEffort, profile: profile, model: model,
                                              responses: OpenCodeGo.usesResponses(model)) != effort {
                try KeychainHelper.saveBatch([ProviderProfiles.opencodeReasoningEffortKey: level])
            }
        case .openai:
            try KeychainHelper.saveBatch([ProviderProfiles.openaiEffortKey: level])
        case .chatgpt:
            if let op = current.official {
                try KeychainHelper.saveBatch([ChatGPTRoute.siwcModelKey: model, ChatGPTRoute.siwcEffortKey: level,
                                              ChatGPTRoute.siwcGenerationKey: op.projectedGeneration])
                guard let delta = SIWCSelection.reactivationDelta(stored: capture.snapshot()) else { throw stale }
                try KeychainHelper.saveBatch(delta)
                return nil
            }
            try KeychainHelper.saveBatch([ProviderProfiles.subscriptionModelKey: model, ProviderProfiles.subscriptionEffortKey: level])
        case .custom, .local:
            throw invalid
        }
        do { try ProviderProfiles.activate(profile) }
        catch { throw SetupAPICore.APIError(code: "activation_failed", message: ProviderProfiles.describeActivationError(error)) }
        if profile == .chatgpt, capture.load(ProviderProfiles.subscriptionGenerationKey) != current.legacy?.generation {
            throw stale
        }
        return nil
    }
}
