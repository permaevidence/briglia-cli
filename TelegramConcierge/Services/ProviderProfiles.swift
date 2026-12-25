import Foundation

/// Multi-provider profiles for the main agent (2026-08-16).
///
/// Before this, OpenCode Go and a custom endpoint squatted on the SAME
/// storage slots (`openai_compatible_*`), so configuring one overwrote the
/// other; OpenRouter's native slots existed (Ada.app heritage) but nothing in
/// the CLI could set them. Now each of the four providers keeps its own
/// remembered configuration — key, endpoint, model, reasoning effort, and
/// vision/text-only state — and hopping between them (`/provider`) is a pure
/// storage operation.
///
/// Design: the existing runtime slots (`llm_provider`, `openai_compatible_*`,
/// `openrouter_*`, `lmstudio_*`, `text_only_model_enabled`) stay authoritative
/// for OpenRouterService and everything downstream — nothing in the request
/// path changed. Profiles are the durable per-provider memory BEHIND those
/// slots; `activate()` copies a profile into the runtime slots, and the
/// `/model` + `/effort` commands mirror their writes back into the active
/// profile so a hop away and back restores what the user last used.
/// OpenRouter and local profiles ARE their native runtime slots (no copy);
/// only OpenCode and custom need dedicated namespaces because they share the
/// `openai_compatible_*` runtime slots.
enum ProviderProfiles {
    /// The model a NEW OpenRouter setup suggests (wizard, setup-api probe,
    /// quick setup, briglia menu). Vision-capable on OpenRouter. Existing
    /// profiles keep their stored model or the implicit Gemini fallback.
    static let openRouterSetupDefaultModel = "deepseek/deepseek-v4.1-flash-1214"

    enum Profile: String, CaseIterable {
        case opencode
        case openrouter
        case custom
        case local
        case openai
        case chatgpt

        var displayName: String {
            switch self {
            case .opencode: return "OpenCode Go"
            case .openrouter: return "OpenRouter"
            case .custom: return "Custom endpoint"
            case .local: return "Local server"
            case .openai: return "OpenAI API (Responses)"
            case .chatgpt: return "ChatGPT subscription"
            }
        }
    }

    // MARK: Storage keys

    /// Which profile the runtime slots currently mirror. Absent on
    /// pre-profile installs until `ensureMigrated()` runs, and on fresh
    /// installs until the wizard configures a provider.
    static let activeProfileKey = "active_provider_profile"

    // OpenCode profile namespace (base URL is fixed: OpenCodeGo.baseURL).
    static let opencodeApiKeyKey = "opencode_api_key"
    static let opencodeModelKey = "opencode_model"
    static let opencodeReasoningEffortKey = "opencode_reasoning_effort"
    static let opencodeTextOnlyKey = "opencode_text_only"

    // Custom-endpoint profile namespace.
    static let customBaseURLKey = "custom_endpoint_base_url"
    static let customApiKeyKey = "custom_endpoint_api_key"
    static let customModelKey = "custom_endpoint_model"
    static let customReasoningEffortKey = "custom_endpoint_reasoning_effort"
    static let customTextOnlyKey = "custom_endpoint_text_only"

    static let subscriptionModelKey = "subscription_model"
    static let subscriptionEffortKey = "subscription_effort"
    static let subscriptionGenerationKey = "subscription_generation"
    static let subscriptionTextOnlyKey = "subscription_text_only"

    static let openaiApiKeyKey = "openai_platform_api_key"
    static let openaiModelKey = "openai_platform_model"
    static let openaiEffortKey = "openai_platform_effort"
    static let openaiTextOnlyKey = "openai_platform_text_only"
    static let customProtocolKey = "custom_endpoint_protocol"
    static let runtimeProtocolKey = "active_provider_protocol"
    static let customNativeMediaKey = "custom_responses_native_tool_media"
    static let runtimeNativeMediaKey = "responses_native_tool_media"

    /// The protocol a profile runs its configured model on. OpenCode Go's
    /// protocol follows the model (see the two-argument form); the other
    /// profiles are fixed.
    static func wireProtocol(_ profile: Profile) -> ProviderWireProtocol {
        wireProtocol(profile, model: profile == .opencode ? value(opencodeModelKey) : nil)
    }

    /// Per-model protocol (v0.2.31). OpenCode Go serves its GPT models over
    /// the Responses API and everything else over chat completions, exactly
    /// as OpenCode's own client does, so the OpenCode profile's protocol is
    /// a function of the model; every other profile ignores `model`.
    static func wireProtocol(_ profile: Profile, model: String?) -> ProviderWireProtocol {
        if profile == .openai || profile == .chatgpt { return .responses }
        if profile == .opencode { return OpenCodeGo.usesResponses(model ?? "") ? .responses : .chatCompletions }
        if profile == .custom { return value(customProtocolKey).flatMap(ProviderWireProtocol.init(rawValue:)) ?? .chatCompletions }
        return .chatCompletions
    }

    static var usesResponses: Bool {
        let stored = KeychainHelper.loadSnapshot()
        return stored[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue
            && runtimeProtocolValue(stored: stored, model: nil)
                .map { !$0.isEmpty && $0 != ProviderWireProtocol.chatCompletions.rawValue } == true
    }

    /// Whether the runtime slots belong to the OpenCode profile — the ONE
    /// identification every per-model rule uses (protocol derivation, the
    /// `/model` slot/effort writes, request-time effort adaptation): the
    /// NAMED `.opencode` profile, or, only on a pre-profile install with no
    /// active profile yet, an OpenCode runtime base URL. A custom profile
    /// pointed at an OpenCode host is NOT OpenCode here: its explicit
    /// protocol choice stands (Codex R2, 2026-09-21).
    static func isOpenCodeRuntime(stored: [String: String]) -> Bool {
        if let active = stored[activeProfileKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !active.isEmpty {
            return active == Profile.opencode.rawValue
        }
        return SessionAffinity.isOpenCodeBaseURL(stored[KeychainHelper.openAICompatibleBaseURLKey] ?? "")
    }

    /// The raw `active_provider_protocol` value the runtime slots resolve to
    /// for `model` (nil or blank = the main model). On the OpenCode profile
    /// the protocol is DERIVED from the effective model on every read — a
    /// cheap-lane model, a `/model` switch, or a hand-edited `opencode_model`
    /// can never pair a GPT model with chat completions or GLM with
    /// Responses, whatever the stored key says. Every other profile returns
    /// the stored value untouched, so their requests stay byte-identical.
    /// `activate()` and the `/model` handler keep the stored key in step for
    /// readers of the raw value (status listings, the credential catalog).
    /// Pre-profile installs (no active profile yet) are recognized by the
    /// runtime base URL, the same rule `/model` uses.
    static func runtimeProtocolValue(stored: [String: String], model: String?) -> String? {
        guard isOpenCodeRuntime(stored: stored) else { return stored[runtimeProtocolKey] }
        let requested = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effective = requested.isEmpty ? (stored[KeychainHelper.openAICompatibleModelKey] ?? "") : requested
        return OpenCodeGo.usesResponses(effective) ? ProviderWireProtocol.responses.rawValue : nil
    }

    // OpenRouter + local profiles ride their existing native slots
    // (openrouter_api_key/model/reasoning_effort, lmstudio_base_url/model);
    // only the vision/text-only memory is new.
    static let openrouterTextOnlyKey = "openrouter_text_only"
    static let localTextOnlyKey = "lmstudio_text_only"

    // MARK: Reads

    private static func value(_ key: String) -> String? {
        let trimmed = KeychainHelper.load(key: key)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    static func activeProfile() -> Profile? {
        // Use the effective route. Inside a settings capture, keep the
        // dependency on this field alone and honor the capture's edits.
        if SettingsCapture.current != nil { return value(activeProfileKey).flatMap(Profile.init(rawValue:)) }
        return ProviderServers.activeProfileRaw(KeychainHelper.loadSnapshot()).flatMap(Profile.init(rawValue:))
    }

    /// Whether a profile has enough saved state to be hopped to.
    /// OpenRouter needs only a key: the runtime falls back to its default
    /// model, and Ada.app-heritage installs may have a key without a model.
    static func isConfigured(_ profile: Profile) -> Bool {
        switch profile {
        case .chatgpt:
            // Sign in with ChatGPT (SIWC plan §3.8): its own selection keys.
            if value(ChatGPTRoute.routeKey) == "siwc" { return SIWCSelection.isConfigured(SIWCSelection.selectionSnapshot(load: value)) }
            return chatgptLoginConfigured(try? SubscriptionAuthStore().read(), value: value)
        case .openai, .opencode, .openrouter, .custom, .local:
            return keysConfigured(profile, value: value)
        }
    }

    /// A profile whose setup is all in the settings (every one but
    /// ChatGPT, whose sign-in lives in files of its own), judged from
    /// settings that were already read (`value`).
    static func keysConfigured(_ profile: Profile, value: (String) -> String?) -> Bool {
        switch profile {
        case .chatgpt: return false
        case .openai: return value(openaiApiKeyKey) != nil && value(openaiModelKey) != nil
        case .opencode:
            return value(opencodeApiKeyKey) != nil && value(opencodeModelKey) != nil
        case .openrouter:
            return value(KeychainHelper.openRouterApiKeyKey) != nil
        case .custom:
            return value(customBaseURLKey) != nil && value(customApiKeyKey) != nil
                && value(customModelKey) != nil
        case .local:
            return value(KeychainHelper.lmStudioBaseURLKey) != nil
                && value(KeychainHelper.lmStudioModelKey) != nil
        }
    }

    /// The ChatGPT profile on the route of the earlier sign-in, judged from
    /// a login state that was already read (`value`: the settings).
    /// `multi`: whether several assistants are set up, when the caller
    /// already knows (nil: looked up here).
    static func chatgptLoginConfigured(_ state: SubscriptionAuthState?, value: (String) -> String?,
                                       stored: [String: String]? = nil, multi: Bool? = nil) -> Bool {
        guard let state, state.credential != nil, state.requiresLogin != true else { return false }
        // Several assistants (§25.4): a usable shared login can be chosen
        // explicitly even when another assistant signed in again (the
        // explicit choice rebinds; requests never switch silently).
        if multi ?? CoordinationMode.multi, (stored.map { SubscriptionSharing.scope(stored: $0) } ?? SubscriptionSharing.scope()) == .shared {
            return value(subscriptionModelKey) != nil
        }
        return value(subscriptionModelKey) != nil && state.generation == value(subscriptionGenerationKey)
    }

    /// The model a profile would run — nil when not configured (except
    /// OpenRouter, which reports its runtime default).
    static func configuredModel(_ profile: Profile) -> String? { configuredModel(profile, value: value) }

    /// The same, from settings that were already read (`value`).
    static func configuredModel(_ profile: Profile, value: (String) -> String?) -> String? {
        switch profile {
        case .chatgpt: return value(ChatGPTRoute.routeKey) == "siwc" ? value(ChatGPTRoute.siwcModelKey) : value(subscriptionModelKey)
        case .openai: return value(openaiModelKey)
        case .opencode: return value(opencodeModelKey)
        case .openrouter:
            guard keysConfigured(.openrouter, value: value) else { return nil }
            // Runtime fallback for a profile saved without a model id: kept
            // equal to OpenRouterService's, so existing installs don't move.
            return value(KeychainHelper.openRouterModelKey) ?? "google/gemini-3-flash-preview"
        case .custom: return value(customModelKey)
        case .local: return value(KeychainHelper.lmStudioModelKey)
        }
    }

    static func configuredEndpoint(_ profile: Profile) -> String? {
        switch profile {
        case .chatgpt:
            guard isConfigured(.chatgpt) else { return nil }
            return value(ChatGPTRoute.routeKey) == "siwc" ? SIWCEndpoint.apiBase : SubscriptionEndpoint.inference
        case .openai: return isConfigured(.openai) ? "https://api.openai.com/v1" : nil
        case .opencode: return isConfigured(.opencode) ? OpenCodeGo.baseURL : nil
        case .openrouter: return isConfigured(.openrouter) ? "https://openrouter.ai/api/v1" : nil
        case .custom: return value(customBaseURLKey)
        case .local: return value(KeychainHelper.lmStudioBaseURLKey)
        }
    }

    /// Masked API key for listings — never the full value.
    static func maskedKey(_ profile: Profile) -> String? {
        let raw: String?
        switch profile {
        case .chatgpt: return nil
        case .openai: raw = value(openaiApiKeyKey)
        case .opencode: raw = value(opencodeApiKeyKey)
        case .openrouter: raw = value(KeychainHelper.openRouterApiKeyKey)
        case .custom: raw = value(customApiKeyKey)
        case .local: return nil  // keyless by definition
        }
        guard let raw else { return nil }
        guard raw.count > 10 else { return "•••" }
        return "\(raw.prefix(5))…\(raw.suffix(4))"
    }

    static func configuredEffort(_ profile: Profile) -> String? {
        switch profile {
        case .chatgpt: return value(subscriptionEffortKey)
        case .openai: return value(openaiEffortKey)
        case .opencode: return value(opencodeReasoningEffortKey)
        case .openrouter: return value(KeychainHelper.openRouterReasoningEffortKey)
        case .custom: return value(customReasoningEffortKey)
        case .local: return nil  // local provider takes no effort setting
        }
    }

    /// Profile-remembered vision state: true = text-only, false = vision,
    /// nil = unknown (legacy OpenRouter key never configured via the wizard).
    static func textOnly(_ profile: Profile) -> Bool? {
        let key: String
        switch profile {
        case .chatgpt: key = subscriptionTextOnlyKey
        case .openai: key = openaiTextOnlyKey
        case .opencode: key = opencodeTextOnlyKey
        case .openrouter: key = openrouterTextOnlyKey
        case .custom: key = customTextOnlyKey
        case .local: key = localTextOnlyKey
        }
        guard let stored = value(key) else { return nil }
        return stored == "true"
    }

    // MARK: Writes

    /// Save a full profile configuration (wizard path). Does NOT activate.
    /// One atomic batch write — a failure saves nothing.
    static func saveProfile(
        _ profile: Profile,
        apiKey: String?,
        baseURL: String?,
        model: String,
        effort: String?,
        textOnly: Bool,
        wireProtocol: ProviderWireProtocol? = nil,
        nativeToolMedia: Bool? = nil
    ) throws {
        try KeychainHelper.saveBatch(try profileChanges(profile, apiKey: apiKey, baseURL: baseURL, model: model, effort: effort,
                                                        textOnly: textOnly, wireProtocol: wireProtocol, nativeToolMedia: nativeToolMedia))
    }

    /// The store changes `saveProfile` writes (nil value = delete), for a
    /// caller that commits them inside a larger transaction (the OpenRouter
    /// model/pin save).
    static func profileChanges(
        _ profile: Profile,
        apiKey: String?,
        baseURL: String?,
        model: String,
        effort: String?,
        textOnly: Bool,
        wireProtocol: ProviderWireProtocol? = nil,
        nativeToolMedia: Bool? = nil
    ) throws -> [String: String?] {
        // nil-valued EXPRESSIONS on the right store String?.none (= delete in
        // saveBatch); never assign a literal nil here — that removes the key
        // from the batch instead of recording a deletion.
        var changes: [String: String?] = [:]
        switch profile {
        case .chatgpt:
            guard apiKey == nil, baseURL == nil, let state = try SubscriptionAuthStore().read(), state.credential != nil, state.requiresLogin != true else {
                throw SubscriptionError("Use briglia subscription login to connect ChatGPT; tokens and custom URLs are not accepted")
            }
            SettingsCapture.current?.expectUsableLogin(store: SubscriptionAuthStore().directory.path,
                                                       generation: state.generation, requireNoPending: false)
            changes[subscriptionModelKey] = model
            changes[subscriptionEffortKey] = effort
            changes[subscriptionTextOnlyKey] = textOnly ? "true" : "false"
            changes[subscriptionGenerationKey] = state.generation
            // An explicit legacy selection switches this assistant's route
            // back to legacy (SIWC plan §3.8): the SIWC selection keys go in
            // the same transaction, so the result is never ambiguous.
            if value(ChatGPTRoute.routeKey) != nil {
                for key in SIWCSelection.selectionKeys { changes[key] = String?.none }
            }
        case .openai:
            changes[openaiApiKeyKey] = apiKey
            changes[openaiModelKey] = model
            changes[openaiEffortKey] = effort
            changes[openaiTextOnlyKey] = textOnly ? "true" : "false"
        case .opencode:
            changes[opencodeApiKeyKey] = apiKey
            changes[opencodeModelKey] = model
            changes[opencodeReasoningEffortKey] = effort
            changes[opencodeTextOnlyKey] = textOnly ? "true" : "false"
        case .openrouter:
            changes[KeychainHelper.openRouterApiKeyKey] = apiKey
            changes[KeychainHelper.openRouterModelKey] = model
            changes[KeychainHelper.openRouterReasoningEffortKey] = effort
            changes[openrouterTextOnlyKey] = textOnly ? "true" : "false"
        case .custom:
            if let nativeToolMedia { changes[customNativeMediaKey] = nativeToolMedia ? "true" : "false" }
            if let wireProtocol {
                changes[customProtocolKey] = wireProtocol == .responses ? wireProtocol.rawValue : String?.none
            }
            changes[customApiKeyKey] = apiKey
            changes[customBaseURLKey] = baseURL
            changes[customModelKey] = model
            changes[customReasoningEffortKey] = effort
            changes[customTextOnlyKey] = textOnly ? "true" : "false"
        case .local:
            changes[KeychainHelper.lmStudioBaseURLKey] = baseURL
            changes[KeychainHelper.lmStudioModelKey] = model
            changes[localTextOnlyKey] = textOnly ? "true" : "false"
        }
        return changes
    }

    /// Copy a profile into the runtime slots and mark it active. Pure
    /// storage — in-process service reconfiguration (OpenRouterService key,
    /// change notification) is the caller's job. The runtime slots, vision
    /// flag, and active-profile marker commit as ONE atomic batch write, so
    /// a storage failure activates nothing — never a half-switch.
    static func activate(_ profile: Profile) throws {
        if ProviderAccounts.enabled, SettingsCapture.current == nil, profile != .chatgpt {
            // The profile can change between any two loads, even without
            // another local writer (a rotation by the first assistant).
            // Assemble the selection on one image and compare it under
            // both locks before publishing any runtime slots.
            let before = try KeychainHelper.strictSnapshot()
            let box = SettingsCaptureBox(base: before)
            try SettingsCapture.$current.withValue(box) { try activate(profile) }
            let after = box.snapshot()
            try KeychainHelper.transaction { store in
                guard store == before else {
                    throw ProviderAccounts.Failure("Provider settings changed. Choose the provider again.")
                }
                store = after
            }
            return
        }
        if profile == .custom, let raw = value(customProtocolKey), ProviderWireProtocol(rawValue: raw) == nil {
            throw ResponsesFailure.malformed("unsupported explicit custom protocol")
        }
        guard isConfigured(profile) else {
            throw ActivationError.notConfigured(profile)
        }
        // Same literal-nil caveat as saveProfile: nil-valued expressions mean
        // "delete this key" in the batch.
        var changes: [String: String?] = [:]
        switch profile {
        case .chatgpt where value(ChatGPTRoute.routeKey) == "siwc":
            // Re-activating ChatGPT on the SIWC route: the runtime keys from
            // the saved SIWC choices (slot deleted, SIWC endpoint); the
            // selection itself is unchanged (SIWC plan §3.8).
            guard let delta = SIWCSelection.reactivationDelta(stored: SIWCSelection.selectionSnapshot(load: value)) else {
                throw SubscriptionError(ChatGPTRoute.chooseAgainMessage)
            }
            for (k, v) in delta { changes[k] = .some(v) }
        case .chatgpt:
            let saved = KeychainHelper.loadSnapshot()
            var generation = saved[subscriptionGenerationKey]
            // Explicit activation in multi mode binds the CURRENT shared login
            // (generation + account fingerprint): this is "choose ChatGPT
            // again" after a sign-in to another account (D18).
            if CoordinationMode.multi, SubscriptionSharing.scope() == .shared,
               let current = try SubscriptionAuthStore().read(), current.credential != nil, current.requiresLogin != true,
               current.pendingLogin == nil {
                generation = current.generation
                changes[subscriptionGenerationKey] = current.generation
                for (k, v) in SubscriptionSharing.bindingChanges(for: current) { changes[k] = v }
            }
            guard let model = saved[subscriptionModelKey], let generation,
                  let state = try SubscriptionAuthStore().read(), state.generation == generation, state.credential != nil, state.requiresLogin != true, state.pendingLogin == nil else {
                throw SubscriptionError("Subscription login changed before activation; retry selection")
            }
            SettingsCapture.current?.expectUsableLogin(store: SubscriptionAuthStore().directory.path,
                                                       generation: generation, requireNoPending: true)
            changes[KeychainHelper.openAICompatibleBaseURLKey] = SubscriptionEndpoint.inference
            changes[KeychainHelper.openAICompatibleModelKey] = model
            // Runtime slot contains only an opaque login generation, never OAuth.
            changes[KeychainHelper.openAICompatibleApiKeyKey] = generation
            changes[KeychainHelper.openAICompatibleReasoningEffortKey] = saved[subscriptionEffortKey]
            changes[KeychainHelper.llmProviderKey] = LLMProvider.openAICompatible.rawValue
        case .openai:
            changes[KeychainHelper.openAICompatibleBaseURLKey] = "https://api.openai.com/v1"
            changes[KeychainHelper.openAICompatibleModelKey] = value(openaiModelKey)!
            changes[KeychainHelper.openAICompatibleApiKeyKey] = value(openaiApiKeyKey)!
            changes[KeychainHelper.openAICompatibleReasoningEffortKey] = value(openaiEffortKey)
            changes[KeychainHelper.llmProviderKey] = LLMProvider.openAICompatible.rawValue
        case .opencode:
            changes[KeychainHelper.openAICompatibleBaseURLKey] = OpenCodeGo.baseURL
            changes[KeychainHelper.openAICompatibleModelKey] = value(opencodeModelKey)!
            changes[KeychainHelper.openAICompatibleApiKeyKey] = value(opencodeApiKeyKey)!
            changes[KeychainHelper.openAICompatibleReasoningEffortKey] = value(opencodeReasoningEffortKey)
            changes[KeychainHelper.llmProviderKey] = LLMProvider.openAICompatible.rawValue
        case .custom:
            changes[KeychainHelper.openAICompatibleBaseURLKey] = value(customBaseURLKey)!
            changes[KeychainHelper.openAICompatibleModelKey] = value(customModelKey)!
            changes[KeychainHelper.openAICompatibleApiKeyKey] = value(customApiKeyKey)!
            changes[KeychainHelper.openAICompatibleReasoningEffortKey] = value(customReasoningEffortKey)
            changes[KeychainHelper.llmProviderKey] = LLMProvider.openAICompatible.rawValue
        case .openrouter:
            // Native slots are already the profile storage.
            changes[KeychainHelper.llmProviderKey] = LLMProvider.openRouter.rawValue
        case .local:
            changes[KeychainHelper.llmProviderKey] = LLMProvider.lmStudio.rawValue
        }
        // Restore the profile's vision/text-only state. nil (legacy
        // OpenRouter key never touched by the wizard) leaves the global flag
        // as it was — better unchanged than a wrong deterministic guess.
        if let profileTextOnly = textOnly(profile) {
            changes[KeychainHelper.textOnlyModelEnabledKey] = profileTextOnly ? "true" : "false"
        }
        changes[runtimeProtocolKey] = wireProtocol(profile) == .responses ? "responses" : String?.none
        changes[runtimeNativeMediaKey] = profile == .chatgpt ? "false" : profile == .custom && wireProtocol(profile) == .responses ? value(customNativeMediaKey) : String?.none
        changes[activeProfileKey] = profile.rawValue
        // Phone polish §1.4, enforcement point 3 (/provider): on the store
        // about to be written, before writing.
        if let why = ProviderReadiness.removalRefusal(applying: changes) { throw ActivationError.lastProvider(why) }
        try KeychainHelper.saveBatch(changes)
    }

    enum ActivationError: Error, LocalizedError {
        case notConfigured(Profile)
        /// Phone polish §1.4: the change would leave a running Briglia with
        /// no usable provider.
        case lastProvider(String)
        /// Explicit message: corelibs Foundation on Linux does not reliably
        /// route errorDescription through localizedDescription, so callers
        /// use this instead of error.localizedDescription.
        var message: String {
            switch self {
            case .notConfigured(let profile):
                return "\(profile.displayName) is not configured yet — run `\(AssistantProfile.commandPrefix) setup` (step 1) to add it."
            case .lastProvider(let why):
                return why
            }
        }
        var errorDescription: String? { message }
    }

    /// User-facing text for any error thrown by activate().
    static func describeActivationError(_ error: Error) -> String {
        (error as? ActivationError)?.message ?? error.localizedDescription
    }

    // MARK: /model + /effort mirrors

    /// What a `/model` switch also changes in the active profile, so hopping
    /// away and back restores it. The command saves it together with the
    /// runtime slots: both or neither.
    /// `textOnly` is passed only when the switch determined it (OpenCode
    /// catalog match); nil leaves the remembered state untouched.
    static func modelChange(_ model: String, textOnly: Bool?) -> [String: String?] {
        guard let profile = activeProfile() else { return [:] }
        let modelKey: String
        let textOnlyKey: String
        switch profile {
        // On the Sign in with ChatGPT route the choice is kept under the SIWC
        // keys: a legacy `subscription_model` would let an older binary use
        // the legacy login again (SIWC plan §3.8 R1).
        case .chatgpt where value(ChatGPTRoute.routeKey) == "siwc":
            modelKey = ChatGPTRoute.siwcModelKey; textOnlyKey = ChatGPTRoute.siwcTextOnlyKey
        case .chatgpt: modelKey = subscriptionModelKey; textOnlyKey = subscriptionTextOnlyKey
        case .openai: modelKey = openaiModelKey; textOnlyKey = openaiTextOnlyKey
        case .opencode: modelKey = opencodeModelKey; textOnlyKey = opencodeTextOnlyKey
        case .openrouter: modelKey = KeychainHelper.openRouterModelKey; textOnlyKey = openrouterTextOnlyKey
        case .custom: modelKey = customModelKey; textOnlyKey = customTextOnlyKey
        case .local: modelKey = KeychainHelper.lmStudioModelKey; textOnlyKey = localTextOnlyKey
        }
        var changes: [String: String?] = [modelKey: model]
        if let textOnly { changes[textOnlyKey] = textOnly ? "true" : "false" }
        return changes
    }

    /// The same for `/effort` (nil = cleared).
    static func effortChange(_ effort: String?) -> [String: String?] {
        guard let profile = activeProfile() else { return [:] }
        let key: String
        switch profile {
        case .chatgpt where value(ChatGPTRoute.routeKey) == "siwc": key = ChatGPTRoute.siwcEffortKey
        case .chatgpt: key = subscriptionEffortKey
        case .openai: key = openaiEffortKey
        case .opencode: key = opencodeReasoningEffortKey
        case .openrouter: key = KeychainHelper.openRouterReasoningEffortKey
        case .custom: key = customReasoningEffortKey
        case .local: return [:]
        }
        return [key: effort]
    }

    // MARK: Migration

    /// One-time, idempotent: derive the active profile from a pre-profile
    /// install's runtime slots and seed that profile's namespace. Runs at
    /// startup, wizard entry, and defensively in the /provider handler.
    /// A fresh install (no stored llm_provider) is left unmigrated — the
    /// wizard creates its first profile explicitly.
    static func ensureMigrated() {
        // In multi mode the account projection already performed safe
        // inference. Do not retry an ambiguous legacy endpoint outside it.
        if !ProviderAccounts.enabled { migrateActiveProfile() }
        // Named servers (2026-09-25): fold the local-server / custom-endpoint
        // carriers into the server list (first run: one named server each).
        ProviderServers.reconcileStored()
        // Per-model OpenRouter hosts (v0.2.56) are NOT migrated here: this
        // runs from read-only diagnostics too (setup-api status, the menu
        // snapshot), which must write nothing. Every pin/model mutation
        // migrates inside its own transaction; the running agent migrates at
        // startup (ConversationManager.configure).
    }

    static func migrateActiveProfile() {
        // Only a saved selection (or one in this overlay) completes migration.
        guard value(activeProfileKey).flatMap(Profile.init(rawValue:)) == nil else { return }
        // fromStoredValue silently defaults to .lmStudio — read raw so an
        // absent key (fresh install) is distinguishable from a real choice.
        guard let rawProvider = value(KeychainHelper.llmProviderKey),
              let provider = LLMProvider(rawValue: rawProvider) else { return }
        let globalTextOnly = KeychainHelper.load(key: KeychainHelper.textOnlyModelEnabledKey) == "true"

        do {
            switch provider {
            case .openAICompatible:
                guard let baseURL = value(KeychainHelper.openAICompatibleBaseURLKey),
                      let model = value(KeychainHelper.openAICompatibleModelKey),
                      let apiKey = value(KeychainHelper.openAICompatibleApiKeyKey) else { return }
                let effort = value(KeychainHelper.openAICompatibleReasoningEffortKey)
                if SessionAffinity.isOpenCodeBaseURL(baseURL) {
                    try saveProfile(.opencode, apiKey: apiKey, baseURL: nil, model: model,
                                    effort: effort, textOnly: globalTextOnly)
                    try KeychainHelper.save(key: activeProfileKey, value: Profile.opencode.rawValue)
                } else {
                    try saveProfile(.custom, apiKey: apiKey, baseURL: baseURL, model: model,
                                    effort: effort, textOnly: globalTextOnly)
                    try KeychainHelper.save(key: activeProfileKey, value: Profile.custom.rawValue)
                }
            case .openRouter:
                guard isConfigured(.openrouter) else { return }
                try KeychainHelper.save(key: openrouterTextOnlyKey, value: globalTextOnly ? "true" : "false")
                try KeychainHelper.save(key: activeProfileKey, value: Profile.openrouter.rawValue)
            case .lmStudio:
                guard isConfigured(.local) else { return }
                try KeychainHelper.save(key: localTextOnlyKey, value: globalTextOnly ? "true" : "false")
                try KeychainHelper.save(key: activeProfileKey, value: Profile.local.rawValue)
            }
        } catch {
            // A failed migration write means storage is broken; every later
            // save will fail loudly on its own. Don't block startup here.
            FileHandle.standardError.write(Data("⚠ provider-profile migration failed: \(error.localizedDescription)\n".utf8))
        }
    }

    // MARK: Listing

    /// Human-readable status lines for /provider and the wizard summary.
    /// The local-server and custom-endpoint profiles are listed as the
    /// named servers they carry (`ProviderServers.statusLines`).
    static func statusLines() -> [String] {
        let active = activeProfile()
        let builtIns = Profile.allCases.filter { $0 != .custom && $0 != .local }.map { profile -> String in
            var line = "• \(profile.rawValue)"
            if profile == active { line += " — ACTIVE" }
            guard isConfigured(profile) else { return line + " — not configured" }
            var parts: [String] = profile == .chatgpt ? ["billing: subscription; quota unknown (not unlimited)"] : []
            if profile == .chatgpt, let line = SubscriptionSharing.scopeStatus() { parts.append(line) }
            if let model = configuredModel(profile) { parts.append(model) }
            if let endpoint = configuredEndpoint(profile) { parts.append("@ \(endpoint)") }
            if let masked = maskedKey(profile) { parts.append("key \(masked)") }
            if let effort = configuredEffort(profile) { parts.append("effort \(effort)") }
            if profile == .opencode, wireProtocol(profile) == .responses { parts.append("Responses API") }
            switch textOnly(profile) {
            case .some(true): parts.append("text-only (OCR preprocessing)")
            case .some(false): parts.append("vision")
            case .none: parts.append("vision unknown")
            }
            return line + " — " + parts.joined(separator: ", ")
        }
        return builtIns + ProviderServers.statusLines()
    }

    /// Identity of what runs now, for Telegram menu context binding: the
    /// active profile, plus the server id when a named server runs (two
    /// servers with the same model id are different destinations).
    static func menuContextIdentity() -> String? {
        guard let active = activeProfile() else { return nil }
        guard active == .custom || active == .local, let server = ProviderServers.activeServerID(KeychainHelper.loadSnapshot()) else {
            return active.rawValue
        }
        return "\(active.rawValue)#\(server)"
    }
}
