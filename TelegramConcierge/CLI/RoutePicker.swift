import BrigliaLink
import Foundation

/// The host's quick picker only selects existing routes. Both status and
/// apply use this projection, including the inactive profiles' own slots.
@MainActor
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

        var json: Object {
            ["id": id, "model": model, "effort": effort, "models": models.map(\.json)]
        }
    }

    struct Snapshot {
        var rows: [Row] = []
        var active: String?
        var basis = OpenRouterPinMap.sha256("route_picker_v1:unavailable")
        var official: SIWCSettingsOp?
        var legacy: SettingsSubscriptionExpectation?

        var json: Object {
            var out: Object = ["providers": rows.map(\.json), "basis": basis]
            if let active { out["active"] = active }
            return out
        }
    }

    /// The caller-id handler checks the id itself. Reject duplicate JSON
    /// members before Foundation's dictionary can hide one from validation.
    nonisolated static func validEnvelope(_ object: Object, data: Data) -> Bool {
        guard Set(object.keys) == ["request_id", "accept_pending", "route_picker"],
              let flag = object["accept_pending"], BashTools.isJSONBoolean(flag), flag as? Bool == true,
              (try? LinkJSON.parse(bytes: Array(data), maximumBytes: data.count)) != nil else { return false }
        return true
    }

    private static func validID(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !value.contains("://")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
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

    /// Use the command's vocabulary and the transport's per-model rules.
    /// "default" clears an optional effort. OpenRouter sends high when unset.
    private static func efforts(_ profile: Profile, model: String, responses: Bool) -> [String] {
        if profile == .local { return ["default"] }
        if profile == .openrouter { return ConversationManager.effortLevels(for: .openRouter) }
        if responses { return ["default"] + ResponsesAdapter.allowedEfforts(model: model) }
        let levels = ConversationManager.effortLevels(for: .openAICompatible)
        guard profile == .opencode else { return ["default"] + levels }
        var result = ["default"]
        for level in levels {
            let fields = OpenRouterService.openAICompatibleChatReasoning(effort: level, model: model, onOpenCodeRuntime: true)
            if let sent = fields.reasoningEffort, !result.contains(sent) { result.append(sent) }
        }
        return result
    }

    private static func row(_ profile: Profile, server: ProviderServers.Server? = nil,
                            model: String, saved: String?) -> Row? {
        guard validID(model), profile != .openrouter || OpenRouterPinMap.isValidModelID(model) else { return nil }
        var current = saved ?? (profile == .openrouter ? "high" : "default")
        let models = choices(profile, saved: model).map { item -> Model in
            let responses = server?.responses ?? (ProviderProfiles.wireProtocol(profile, model: item.id) == .responses)
            var levels = efforts(profile, model: item.id, responses: responses)
            if item.id == model, let saved, !levels.contains(saved) {
                // Older Go profiles can store a level the transport folds
                // (e.g. medium on GLM). Keep that choice on its own model.
                if profile == .opencode {
                    current = OpenCodeGo.compatibleEffort(saved, for: model) ?? "default"
                }
                if !levels.contains(current), !responses, profile != .local,
                   ConversationManager.effortLevels(for: .openRouter).contains(current) {
                    levels.append(current)
                }
            }
            let preferred = profile == .openai || server != nil ? "default" : "high"
            return Model(id: item.id, label: item.label, efforts: levels,
                         defaultEffort: levels.contains(preferred) ? preferred : levels[0])
        }
        guard models.contains(where: { $0.id == model && $0.efforts.contains(current) }) else { return nil }
        return Row(id: server.map { "server:" + $0.id } ?? profile.rawValue, model: model, effort: current, models: models)
    }

    static func snapshot(_ stored: [String: String]) -> Snapshot {
        SettingsCapture.evaluate(store: stored) {
            var result = Snapshot()
            var routing: Object = [:]
            for profile in [Profile.openrouter, .chatgpt, .opencode, .openai] {
                guard let model = ProviderProfiles.configuredModel(profile) else { continue }
                let official = profile == .chatgpt && SIWCSelection.selectsSIWC(stored)
                let effort = official ? HostStoredState.nonEmpty(stored, ChatGPTRoute.siwcEffortKey) : ProviderProfiles.configuredEffort(profile)
                let textOnly = official ? stored[ChatGPTRoute.siwcTextOnlyKey] == "true" : ProviderProfiles.textOnly(profile)
                if profile == .chatgpt {
                    if official {
                        guard let op = SIWCSettingsOp.reactivation(stored: stored) else { continue }
                        result.official = op
                        routing["official"] = [op.registrationFingerprint, op.identityFingerprint, op.projectedGeneration]
                    } else {
                        let directory = SubscriptionSharing.storeDirectory(stored: stored)
                        guard stored[ChatGPTRoute.routeKey] == nil,
                              let state = try? SubscriptionAuthStore(directory: directory).read(),
                              let credential = state.credential, state.pendingLogin == nil,
                              ProviderProfiles.chatgptLoginConfigured(state, value: { HostStoredState.nonEmpty(stored, $0) }, stored: stored)
                        else { continue }
                        let account = SubscriptionSharing.fingerprint(credential.account)
                        // Explicit /provider may choose a new shared account.
                        // A model picker can only follow the same account.
                        let bound = stored[SubscriptionSharing.accountFingerprintKey]
                        guard bound == nil || bound == account,
                              stored[ProviderProfiles.subscriptionGenerationKey] == state.generation || bound == account
                        else { continue }
                        var login = SettingsSubscriptionExpectation(store: directory.path, generation: state.generation,
                                                                    requireUsable: true, requireNoPending: true)
                        login.accountFingerprint = account
                        result.legacy = login
                        routing["legacy"] = [state.generation, account]
                    }
                    routing["scope"] = SubscriptionSharing.scope(stored: stored).rawValue
                } else if !ProviderProfiles.isConfigured(profile) { continue }
                guard let row = row(profile, model: model, saved: effort) else { continue }
                result.rows.append(row)
                if let textOnly { routing[row.id] = textOnly }
            }

            // Only project endpoint identity and capabilities into the hash.
            // Neither the serialized server list nor masked keys belong here.
            let servers = ProviderServers.list(stored) ?? []
            let savedIDs = Set((ProviderServers.decode(stored) ?? []).map(\.id))
            for server in servers {
                guard validID(server.id), savedIDs.contains(server.id), servers.filter({ $0.id == server.id }).count == 1,
                      ProviderServers.normalizeBase(server.baseURL) != nil,
                      !server.keyed || (!OpenRouterPinMap.trimmed(server.apiKey).isEmpty && ProviderServers.keySafe(server.baseURL)),
                      server.wireProtocol == nil || server.responses || server.wireProtocol == ProviderWireProtocol.chatCompletions.rawValue,
                      !server.responses || (try? ResponsesAdapter.endpoint(server.baseURL)) != nil,
                      let row = row(server.carrier, server: server, model: server.model, saved: server.effort)
                else { continue }
                result.rows.append(row)
                routing[row.id] = ["endpoint": server.baseURL, "keyed": server.keyed, "responses": server.responses,
                                   "native": server.nativeToolMedia ?? true, "text_only": server.textOnly] as Object
            }
            let active = ProviderServers.activeServerID(stored).map { "server:" + $0 } ?? ProviderServers.activeProfileRaw(stored)
            if result.rows.contains(where: { $0.id == active }) { result.active = active }
            for key in [ProviderProfiles.activeProfileKey, KeychainHelper.llmProviderKey, ProviderProfiles.runtimeProtocolKey,
                        ProviderProfiles.runtimeNativeMediaKey, KeychainHelper.textOnlyModelEnabledKey,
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
            return result
        }
    }

    private static let stale = SetupAPICore.APIError(code: "stale", message: "The saved routes changed. Read settings again.")
    private static let invalid = SetupAPICore.APIError(code: "invalid_value", message: "Choose an available provider, model and effort from route_picker.")

    /// Called only inside the setup-api capture, after caller-id replay.
    /// No user-supplied key, host list, endpoint or activation option enters
    /// any provider helper. The writer validates the capture again at idle.
    static func apply(_ request: Object) async throws -> OpenRouterProviderPin.PinOutcome? {
        guard let capture = SettingsCapture.current, !capture.readOnly, request.count == 1,
              let choice = request["route_picker"] as? [String: String], choice.count == 4,
              let basis = choice["basis"], SIWCStore.wellFormedMAC(basis),
              let provider = choice["provider"], let model = choice["model"], let effort = choice["effort"]
        else { throw invalid }
        let stored = KeychainHelper.loadSnapshot()
        let current = snapshot(stored)
        guard basis == current.basis else { throw stale }
        guard let row = current.rows.first(where: { $0.id.utf8.elementsEqual(provider.utf8) }),
              let selected = row.models.first(where: { $0.id.utf8.elementsEqual(model.utf8) }),
              selected.efforts.contains(effort) else { throw invalid }

        let level: String? = effort == "default" ? nil : effort
        let changedModel = row.model != model
        try Task.checkCancellation()
        if provider.hasPrefix("server:") {
            let id = String(provider.dropFirst("server:".count))
            do {
                let server = try ProviderServers.use(id)
                if server.keyed, effort != row.effort {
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
        case .opencode:
            if changedModel {
                guard let entry = OpenCodeGo.catalogEntry(for: model) else { throw invalid }
                try KeychainHelper.saveBatch([ProviderProfiles.opencodeModelKey: model,
                                              ProviderProfiles.opencodeTextOnlyKey: entry.textOnly ? "true" : "false"])
            }
            if changedModel || row.effort != effort {
                try KeychainHelper.saveBatch([ProviderProfiles.opencodeReasoningEffortKey: level])
            }
        case .openai:
            try KeychainHelper.saveBatch([ProviderProfiles.openaiEffortKey: level])
        case .chatgpt:
            // These bindings are excluded from the generic route digest
            // for automatic maintenance. Here a specific login was chosen.
            for key in SettingsKeyRoles.maintenanceKeys { _ = capture.load(key) }
            if let op = current.official {
                capture.recordReactivation(op)
                try KeychainHelper.saveBatch([ChatGPTRoute.siwcModelKey: model, ChatGPTRoute.siwcEffortKey: level,
                                              ChatGPTRoute.siwcGenerationKey: op.projectedGeneration])
                guard let delta = SIWCSelection.reactivationDelta(stored: capture.snapshot()) else { throw stale }
                try KeychainHelper.saveBatch(delta)
                return nil
            }
            guard let login = current.legacy else { throw stale }
            capture.expectSubscription(login)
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
