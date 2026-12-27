import Foundation

/// Writing an assistant's ChatGPT selection on the SIWC route (SIWC plan
/// §3.8 "Selection keys" and "Older binaries", round-1 R1, round-2 runtime
/// representation, D25). Every function here is a pure description of a
/// secrets delta (nil = delete); the settings writer commits it.
enum SIWCSelection {
    /// This assistant's LEGACY selection keys. An SIWC selection removes them
    /// in the same transaction, so a pre-SIWC binary finds no
    /// `subscription_model` (its `isConfigured(.chatgpt)` is false and its
    /// `activate(.chatgpt)` refuses), in every mode and scope.
    static let legacySelectionKeys: [String] = [
        ProviderProfiles.subscriptionModelKey, ProviderProfiles.subscriptionEffortKey,
        ProviderProfiles.subscriptionTextOnlyKey, ProviderProfiles.subscriptionGenerationKey,
        SubscriptionSharing.accountFingerprintKey,
    ]

    /// The SIWC selection keys (never exported to a Mind, never written by an
    /// import, cleared by `/deleteuserdata` and by both scope directions).
    static let selectionKeys: [String] = [
        ChatGPTRoute.routeKey, ChatGPTRoute.siwcRegistrationKey, ChatGPTRoute.siwcIdentityKey,
        ChatGPTRoute.siwcGenerationKey, ChatGPTRoute.siwcModelKey, ChatGPTRoute.siwcEffortKey,
        ChatGPTRoute.siwcTextOnlyKey,
    ]

    /// One verified, saved login this assistant selects.
    struct Choice: Equatable {
        var clientId: String
        var sub: String
        /// The generation the selection binds to (the record's, or the staged
        /// replacement's `generationToBe` when activation promotes it).
        var generation: String
        var model: String
        var effort: String?
        var textOnly: Bool
    }

    /// The runtime keys of an active SIWC selection. The runtime credential
    /// slot is DELETED (no sentinel) and the runtime endpoint is the SIWC
    /// base, so an older binary's main/auxiliary paths refuse the non-legacy
    /// endpoint before any send, its web lane (non-empty slot required) is
    /// off, and its `profiles add --copy-keys` (overwrites the slot only when
    /// it exists) provisions an extra with no slot.
    static func runtimeDelta(model: String, effort: String?, textOnly: Bool) -> [String: String?] {
        [
            ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.chatgpt.rawValue,
            KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue,
            KeychainHelper.openAICompatibleBaseURLKey: SIWCEndpoint.apiBase,
            KeychainHelper.openAICompatibleModelKey: model,
            KeychainHelper.openAICompatibleReasoningEffortKey: effort,
            KeychainHelper.openAICompatibleApiKeyKey: String?.none,
            ProviderProfiles.runtimeProtocolKey: "responses",
            ProviderProfiles.runtimeNativeMediaKey: "false",
            KeychainHelper.textOnlyModelEnabledKey: textOnly ? "true" : "false",
        ]
    }

    /// Selecting `choice` on the SIWC route, as this assistant's active
    /// provider: the SIWC selection keys, the runtime keys, and the removal
    /// of this assistant's legacy selection keys — ONE secrets transaction.
    static func activationDelta(_ choice: Choice) -> [String: String?] {
        var delta = runtimeDelta(model: choice.model, effort: choice.effort, textOnly: choice.textOnly)
        delta[ChatGPTRoute.routeKey] = "siwc"
        delta[ChatGPTRoute.siwcRegistrationKey] = SIWCEndpoint.registrationFingerprint(clientId: choice.clientId)
        delta[ChatGPTRoute.siwcIdentityKey] = SIWCEndpoint.identityFingerprint(clientId: choice.clientId, sub: choice.sub)
        delta[ChatGPTRoute.siwcGenerationKey] = choice.generation
        delta[ChatGPTRoute.siwcModelKey] = choice.model
        delta[ChatGPTRoute.siwcEffortKey] = choice.effort
        delta[ChatGPTRoute.siwcTextOnlyKey] = choice.textOnly ? "true" : "false"
        for key in legacySelectionKeys { delta[key] = String?.none }
        return delta
    }

    /// Removing every SIWC selection key (route absent = legacy). Used by the
    /// explicit legacy selection, by both scope directions and by the wipe.
    /// When this assistant's ACTIVE runtime is the SIWC endpoint, the runtime
    /// endpoint is cleared too, so nothing is left pointing ChatGPT at a
    /// route it no longer selects.
    static func clearDelta(stored: [String: String]) -> [String: String?] {
        var delta: [String: String?] = [:]
        for key in selectionKeys where stored[key] != nil { delta[key] = String?.none }
        if stored[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.chatgpt.rawValue,
           stored[KeychainHelper.openAICompatibleBaseURLKey] == SIWCEndpoint.apiBase,
           stored[ChatGPTRoute.routeKey] == "siwc" {
            delta[KeychainHelper.openAICompatibleBaseURLKey] = String?.none
            delta[KeychainHelper.openAICompatibleApiKeyKey] = String?.none
        }
        return delta
    }

    /// Re-activating ChatGPT (after another provider was used) when this
    /// assistant's saved ChatGPT selection is on the SIWC route: only the
    /// runtime keys, from the saved SIWC choices. nil when the saved
    /// selection is not a complete SIWC selection (the caller then says
    /// "choose ChatGPT again").
    static func reactivationDelta(stored: [String: String]) -> [String: String?]? {
        guard stored[ChatGPTRoute.routeKey] == "siwc", stored[ProviderProfiles.subscriptionGenerationKey] == nil,
              let model = stored[ChatGPTRoute.siwcModelKey], !model.isEmpty,
              stored[ChatGPTRoute.siwcRegistrationKey] != nil, stored[ChatGPTRoute.siwcIdentityKey] != nil,
              stored[ChatGPTRoute.siwcGenerationKey] != nil else { return nil }
        return runtimeDelta(model: model, effort: stored[ChatGPTRoute.siwcEffortKey],
                            textOnly: stored[ChatGPTRoute.siwcTextOnlyKey] == "true")
    }

    /// The SIWC selection keys (plus the legacy generation key, whose
    /// presence makes a selection ambiguous) read one by one through `load`.
    static func selectionSnapshot(load: (String) -> String?) -> [String: String] {
        var out: [String: String] = [:]
        for key in selectionKeys + [ProviderProfiles.subscriptionGenerationKey] { if let v = load(key) { out[key] = v } }
        return out
    }

    static func binding(_ stored: [String: String]) -> ChatGPTRoute.Selection? {
        guard reactivationDelta(stored: stored) != nil,
              let fp = stored[ChatGPTRoute.siwcRegistrationKey], SIWCStore.wellFormedMAC(fp),
              let identity = stored[ChatGPTRoute.siwcIdentityKey], SIWCStore.wellFormedMAC(identity),
              let generation = stored[ChatGPTRoute.siwcGenerationKey], UUID(uuidString: generation) != nil else { return nil }
        return .init(registrationFingerprint: fp, identityFingerprint: identity, generation: generation)
    }

    /// The saved choice can follow only its own verified registration or
    /// this profile's exact binding on the last approved machine switch.
    static func matches(_ stored: [String: String], store: SIWCStore,
                        registrations: SIWCRegistrationsFile, file: SIWCTokenFile) -> Bool {
        guard let id = registrations.active, let registration = registrations.registration(id),
              let selection = binding(stored) else { return false }
        if selection.registrationFingerprint == SIWCEndpoint.registrationFingerprint(clientId: id),
           selection.identityFingerprint == SIWCEndpoint.identityFingerprint(clientId: id, sub: registration.sub) { return true }
        return SubscriptionSharing.scope(stored: stored) == .shared &&
            SIWCSharedSwitch.permits(selection, store: store, registrations: registrations, file: file)
    }

    static func isConfigured(_ selection: [String: String], store: SIWCStore = .resolved()) -> Bool {
        (try? configuredOrThrow(selection, store: store)) == true
    }

    /// Before the first operation, removal checks still protect the newly
    /// approved account. Do not treat an arbitrary stale generation as ready.
    static func approvedLogin(_ selection: ChatGPTRoute.Selection, store: SIWCStore) -> Bool {
        guard let regs = try? store.readRegistrations(), regs.sharedSwitch != nil, let id = regs.active,
              let file = try? store.readTokens(), SIWCSharedSwitch.permits(selection, store: store, registrations: regs, file: file)
        else { return false }
        return store.usability(file.record(id), registration: regs.registration(id), key: try? store.integrityKey(create: false)) == .usable
    }

    /// `isConfigured` for a reader that must keep "could not be read" apart
    /// from "not signed in" (the host contract's discovery and status): the
    /// registrations, the sign-in records and the integrity key are each
    /// read once, a failed read is thrown, and the answer is made of what
    /// was read.
    static func configuredOrThrow(_ selection: [String: String], store: SIWCStore = .resolved()) throws -> Bool {
        let registrations = try store.readRegistrations()
        let tokens = try store.readTokens()
        let key = try store.integrityKey(create: false)
        guard let registrations, let active = registrations.active,
              let registration = registrations.registration(active),
              let tokens, let record = tokens.record(active),
              matches(selection, store: store, registrations: registrations, file: tokens) else { return false }
        return store.usability(record, registration: registration, key: key) == .usable
    }

    /// Whether this assistant's saved ChatGPT selection is on the SIWC route.
    static func selectsSIWC(_ stored: [String: String]) -> Bool { stored[ChatGPTRoute.routeKey] == "siwc" }

    /// An additional assistant without a working ChatGPT choice of its own
    /// can take the account this computer already shares, without a new
    /// sign-in. The pickers show it, and the settings owner checks it again
    /// before it saves. These are the selection keys only, nothing is saved
    /// here. Whether the sign-in works is `SIWCSettingsOp.reactivation`'s
    /// question.
    static func sharedOffer(_ stored: [String: String]) -> [String: String?]? {
        guard AssistantProfile.isExtra, SubscriptionSharing.scope(stored: stored) == .shared, stored[ChatGPTRoute.routeKey] == nil,
              stored[ProviderProfiles.activeProfileKey] != ProviderProfiles.Profile.chatgpt.rawValue,
              RoutePicker.legacyLogin(stored) == nil else { return nil }
        let store = SIWCStore(directory: SubscriptionSharing.storeDirectory(stored: stored))
        guard let registrations = try? store.readRegistrations(), let active = registrations.active,
              let registration = registrations.registration(active),
              let record = (try? store.readTokens())?.record(active) else { return nil }
        let choice = Choice(clientId: active, sub: registration.sub, generation: record.generation,
                            model: ResponsesAdapter.subscriptionDefaultModel, effort: "high", textOnly: false)
        return activationDelta(choice).filter { selectionKeys.contains($0.key) || legacySelectionKeys.contains($0.key) }
    }

    /// The settings with that offer in place, or as they are.
    static func withSharedOffer(_ stored: [String: String]) -> [String: String] {
        var out = stored
        for (key, value) in sharedOffer(stored) ?? [:] { out[key] = value }
        return out
    }

    /// `profiles add --copy-keys` from a default on the SIWC route (§3.8
    /// "Adding an assistant"): the route and the SIWC selection keys, bound
    /// to the shared store's current verified login, including a confirmed
    /// switch main hasn't used yet. No token is ever copied.
    static func copyForNewExtra(defaultStored: [String: String], machineStore: SIWCStore) -> [String: String] {
        guard case .siwc = ChatGPTRoute.resolve(stored: defaultStored),
              let model = defaultStored[ChatGPTRoute.siwcModelKey], !model.isEmpty,
              let registrations = try? machineStore.readRegistrations(), let active = registrations.active,
              let registration = registrations.registration(active),
              let file = try? machineStore.readTokens(), let record = file.record(active),
              matches(defaultStored, store: machineStore, registrations: registrations, file: file),
              machineStore.usability(record, registration: registration, key: try? machineStore.integrityKey(create: false)) == .usable,
              file.pendingLogin == nil else { return [:] }
        var out: [String: String] = [:]
        let choice = Choice(clientId: active, sub: registration.sub, generation: record.generation, model: model,
                            effort: defaultStored[ChatGPTRoute.siwcEffortKey],
                            textOnly: defaultStored[ChatGPTRoute.siwcTextOnlyKey] == "true")
        for (key, value) in activationDelta(choice) { if let value { out[key] = value } }
        return out
    }
}

/// Route facts of the SIWC store a route depends on (§3.9 "Route snapshot"):
/// what the request path reads — record present and usable, plan usage, the
/// registration and identity fingerprints, the generation in use, and the
/// store's active registration. Non-secret.
struct SIWCRouteFacts: Equatable {
    var present: Bool
    var usable: Bool
    var planUsage: Bool
    var registrationFingerprint: String?
    var identityFingerprint: String?
    var generation: String?
    var activeRegistration: String?

    static let absent = SIWCRouteFacts(present: false, usable: false, planUsage: false)

    init(present: Bool, usable: Bool, planUsage: Bool, registrationFingerprint: String? = nil,
         identityFingerprint: String? = nil, generation: String? = nil, activeRegistration: String? = nil) {
        self.present = present; self.usable = usable; self.planUsage = planUsage
        self.registrationFingerprint = registrationFingerprint; self.identityFingerprint = identityFingerprint
        self.generation = generation; self.activeRegistration = activeRegistration
    }

    /// The facts of `clientId` in one read of a store (nil = no record).
    init(tokens: SIWCTokenFile?, registrations: SIWCRegistrationsFile?, clientId: String?, store: SIWCStore) {
        guard let clientId, let record = tokens?.record(clientId) else {
            self = .absent
            self.activeRegistration = registrations?.active.map { SIWCEndpoint.registrationFingerprint(clientId: $0) }
            return
        }
        let registration = registrations?.registration(clientId)
        let usability = store.usability(record, registration: registration, key: try? store.integrityKey(create: false))
        self.init(present: true, usable: usability == .usable, planUsage: record.tokens?.planUsage ?? false,
                  registrationFingerprint: SIWCEndpoint.registrationFingerprint(clientId: clientId),
                  identityFingerprint: registration.map { SIWCEndpoint.identityFingerprint(clientId: clientId, sub: $0.sub) },
                  generation: record.generation,
                  activeRegistration: registrations?.active.map { SIWCEndpoint.registrationFingerprint(clientId: $0) })
    }

    /// The route-input text for `RouteSnapshot` (fingerprints only).
    var snapshotText: String {
        guard present else { return "absent|\(activeRegistration ?? "")" }
        return [usable ? "usable" : "unusable", planUsage ? "plan" : "noplan", registrationFingerprint ?? "",
                identityFingerprint ?? "", generation ?? "", activeRegistration ?? ""].joined(separator: "|")
    }
}
