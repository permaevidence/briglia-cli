import Foundation

/// The single classification of every key Briglia keeps in its secret store
/// (`KeychainHelper` and `ProviderProfiles` constants) plus the dynamic key
/// families. Two consumers read it and nothing else enumerates credentials
/// ad hoc:
///
/// - `KeychainHelper.redactionEnvironment()` seeds `SecretRedactor` with the
///   values tagged `.redact`;
/// - the secret-store selftest scans both source files for `static let …Key`
///   constants and fails when one is missing here, so a new key cannot be
///   added without deciding its treatment.
///
/// Treatment is an owner decision (2026-09-02), not a security ranking:
/// the Telegram bot token is remote control of the machine and is the only
/// first-class key in the redaction set; the provider, search, image,
/// transcription, Google OAuth and AgentMail keys are spend-capped or
/// revocable and stay deliberately visible to the agent because it uses them
/// for debugging and for scripts it writes. Service keys (the labelled
/// deployment-token feature) were designed around redaction and keep it.
/// Changing a tag is a one-line reviewed edit.
enum CredentialCatalog {
    enum Treatment: Equatable {
        /// Scrubbed from bash output, grep matches, MCP results and `read_file`
        /// of the harness secret store.
        case redact
        /// A secret the agent may see and use in full.
        case visible
        /// Configuration, identifiers or preferences — not a credential.
        case notSecret
    }

    struct Entry {
        let key: String
        let treatment: Treatment
        /// Edit protection, a property of its own (phone plan §11.4, stage
        /// S6): the key's field in the harness secret store is masked on
        /// `read_file` and cannot be changed by the agent's file tools.
        /// Masking (`treatment == .redact`) is the other property: the
        /// labelled service keys are masked and stay editable.
        var editProtected = false
        /// Fixed-endpoint model account. Compatible servers bind the key
        /// and address together. The runtime slot may be a login generation.
        var modelAccount = false
        var service: Service? = nil
    }

    /// The smallest independent unit of inheritance is a complete service.
    enum Service: String, CaseIterable, Sendable {
        case search, voice, images

        var keys: [String] { CredentialCatalog.entries.filter { $0.service == self }.map(\.key) }

        static func dependencies(of keys: Set<String>) -> Set<String> {
            var result = Set<String>()
            for group in allCases where !keys.isDisjoint(with: group.keys) {
                result.formUnion(group.keys)
            }
            return result
        }
    }

    /// A key family whose members are constructed at runtime (prefix match).
    struct Family {
        let prefix: String
        let treatment: Treatment
    }

    static let subscriptionTokensTreatment: Treatment = .redact
    static func subscriptionRedactionValues() -> [String: String] {
        guard subscriptionTokensTreatment == .redact else { return [:] }
        var values: [String: String] = [:]
        // Both stores (machine + own), distinct labels per store so neither
        // overwrites the other; default's identical paths count once (§25.13).
        for (index, dir) in SubscriptionSharing.protectedStoreDirectories().enumerated() {
            guard let state = try? SubscriptionAuthStore(directory: dir).read() else { continue }
            let tag = index == 0 ? "" : "_own"
            if let credential = state.credential {
                values["subscription_access" + tag] = credential.access
                values["subscription_refresh" + tag] = credential.refresh
            }
            // A refresh checkpoint (not yet committed) holds the next token set.
            if let pending = state.pendingRotation?.credential {
                values["subscription_pending_access" + tag] = pending.access
                values["subscription_pending_refresh" + tag] = pending.refresh
            }
        }
        for (key, value) in siwcRedactionValues(SubscriptionSharing.protectedStoreDirectories()) { values[key] = value }
        return values
    }

    /// Sign in with ChatGPT tokens of every protected store (SIWC plan §3.8
    /// "File tools and redaction"): access, refresh and ID tokens of the
    /// committed set, the staged replacement, the refresh checkpoint and the
    /// cleanup list, with distinct labels per store and per registration.
    static func siwcRedactionValues(_ directories: [URL]) -> [String: String] {
        var values: [String: String] = [:]
        // Deduplicated, collision-free labels (Codex C-R1): a store listed
        // twice counts once; every further store gets its own index.
        var seen = Set<String>()
        let unique = directories.filter { seen.insert($0.standardizedFileURL.path).inserted }
        for (index, dir) in unique.enumerated() {
            guard let file = try? SIWCStore(directory: dir).readTokens() else { continue }
            let tag = index == 0 ? "" : index == 1 ? "_own" : "_\(index)"
            for (r, record) in file.records.enumerated() {
                let base = "siwc\(tag)_\(r)_"
                func add(_ label: String, _ tokens: SIWCTokens?) {
                    guard let tokens else { return }
                    values[base + label + "_access"] = tokens.access
                    values[base + label + "_refresh"] = tokens.refresh
                    if let id = tokens.idToken { values[base + label + "_id"] = id }
                }
                add("current", record.tokens)
                add("staged", record.staged?.tokens)
                add("pending", record.pendingRotation?.tokens)
                for (c, token) in (record.cleanup ?? []).enumerated() { values[base + "cleanup_\(c)"] = token }
            }
        }
        return values
    }

    static let entries: [Entry] = [
        // Telegram pairing
        Entry(key: KeychainHelper.telegramBotTokenKey, treatment: .redact, editProtected: true),
        // Phone link (experimental). PROVISIONAL DEFAULT, the owner may
        // change it (phone plan §11.4): masked and edit-protected like the
        // bot token (whoever holds it can read and impersonate the app
        // chat). This extends the redaction scope the owner fixed on
        // 2026-09-02 by one item; a reversal is this entry plus the
        // expected sets of the secret-store selftest. The key exists only
        // once a phone pairing was offered with the experimental switch on.
        Entry(key: KeychainHelper.phoneLinkKeyKey, treatment: .redact, editProtected: true),
        Entry(key: KeychainHelper.telegramChatIdKey, treatment: .notSecret),
        Entry(key: KeychainHelper.telegramBotUsernameKey, treatment: .notSecret),
        Entry(key: KeychainHelper.telegramPairOperationKey, treatment: .notSecret),
        Entry(key: KeychainHelper.assistantGreetingPendingKey, treatment: .notSecret),
        Entry(key: KeychainHelper.retiredWhatsappOwnerPhoneKey, treatment: .notSecret),  // retired 2026-10-24, until migrated

        Entry(key: ProviderProfiles.subscriptionModelKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.subscriptionEffortKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.subscriptionGenerationKey, treatment: .notSecret),
        // Shared ChatGPT login (MULTI_ASSISTANT_PLAN §25): scope and the
        // account fingerprint (a SHA-256, never the account id).
        Entry(key: SubscriptionSharing.scopeKey, treatment: .notSecret),
        Entry(key: SubscriptionSharing.accountFingerprintKey, treatment: .notSecret),
        // Sign in with ChatGPT selection (SIWC plan §3.8): route, fingerprints
        // (SHA-256), generation and model choices. Tokens never live here.
        Entry(key: ChatGPTRoute.routeKey, treatment: .notSecret),
        Entry(key: ChatGPTRoute.siwcRegistrationKey, treatment: .notSecret),
        Entry(key: ChatGPTRoute.siwcIdentityKey, treatment: .notSecret),
        Entry(key: ChatGPTRoute.siwcGenerationKey, treatment: .notSecret),
        Entry(key: ChatGPTRoute.siwcModelKey, treatment: .notSecret),
        Entry(key: ChatGPTRoute.siwcEffortKey, treatment: .notSecret),
        Entry(key: ChatGPTRoute.siwcTextOnlyKey, treatment: .notSecret),
        // Sign in with ChatGPT preview opt-in and the one-time invitation (stage D).
        Entry(key: SIWCSurface.optInKey, treatment: .notSecret),
        Entry(key: SIWCSurface.invitedKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.subscriptionTextOnlyKey, treatment: .notSecret),

        Entry(key: ProviderAccounts.bindingKey, treatment: .notSecret),
        Entry(key: ProviderAccounts.backendMigrated, treatment: .notSecret),
        Entry(key: ProviderAccounts.webFallback, treatment: .notSecret),
        // Model providers (visible by owner decision)
        Entry(key: KeychainHelper.openRouterApiKeyKey, treatment: .visible, modelAccount: true),
        Entry(key: KeychainHelper.openAICompatibleApiKeyKey, treatment: .visible),
        Entry(key: ProviderProfiles.opencodeApiKeyKey, treatment: .visible, modelAccount: true),
        Entry(key: ProviderProfiles.customApiKeyKey, treatment: .visible),
        Entry(key: ProviderProfiles.openaiApiKeyKey, treatment: .visible, modelAccount: true),

        // Web search / extraction
        Entry(key: KeychainHelper.serperApiKeyKey, treatment: .visible, service: .search),
        Entry(key: KeychainHelper.jinaApiKeyKey, treatment: .visible, service: .search),
        Entry(key: KeychainHelper.keylessSearchKey, treatment: .notSecret, service: .search),
        Entry(key: KeychainHelper.phoneAppEnabledKey, treatment: .notSecret),
        Entry(key: KeychainHelper.keepAwakeEnabledKey, treatment: .notSecret),
        // /websearch's choice (live menu plan B.4) and the settings writer's
        // bookkeeping (attempt markers, scope publication marker).
        Entry(key: WebSearchBackend.secretsSelectionKey, treatment: .notSecret, service: .search),
        Entry(key: SettingsWriter.scopePublishedKey, treatment: .notSecret),
        Entry(key: KeychainHelper.webSearchOpenAIApiKeyKey, treatment: .visible, service: .search),
        Entry(key: KeychainHelper.webSearchOpenCodeApiKeyKey, treatment: .visible, service: .search),

        // Voice transcription
        Entry(key: KeychainHelper.openAITranscriptionApiKeyKey, treatment: .visible, service: .voice),

        // Image generation
        Entry(key: KeychainHelper.geminiApiKeyKey, treatment: .visible, service: .images),
        Entry(key: KeychainHelper.openAIImageApiKeyKey, treatment: .visible, service: .images),

        // Email / calendar
        Entry(key: KeychainHelper.agentMailApiKeyKey, treatment: .visible),
        Entry(key: KeychainHelper.retiredGwsOAuthClientIDKey, treatment: .visible),  // retired 2026-10-24, until migrated
        Entry(key: KeychainHelper.retiredGwsOAuthClientSecretKey, treatment: .visible),  // retired 2026-10-24, until migrated
        Entry(key: KeychainHelper.agentMailInboxAddressKey, treatment: .notSecret),
        Entry(key: KeychainHelper.emailCalendarProviderKey, treatment: .notSecret),

        // Balance thresholds
        Entry(key: KeychainHelper.balanceThresholdOpenRouterUSDKey, treatment: .notSecret),
        Entry(key: KeychainHelper.balanceThresholdSerperCreditsKey, treatment: .notSecret),
        Entry(key: KeychainHelper.balanceThresholdJinaTokensKey, treatment: .notSecret),

        // Image generation settings
        Entry(key: KeychainHelper.imageGenerationProviderKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.geminiImageModelKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.geminiImageInputCostPerMillionTokensUSDKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.geminiImageOutputTextCostPerMillionTokensUSDKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.geminiImageOutputImageCostPerMillionTokensUSDKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.openAIImageModelKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.openAIImagePreciseModelKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.openAIImageQualityKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.openAIImageOutputFormatKey, treatment: .notSecret, service: .images),
        Entry(key: KeychainHelper.openAIImageModerationKey, treatment: .notSecret, service: .images),

        // Persona
        Entry(key: KeychainHelper.assistantNameKey, treatment: .notSecret),
        Entry(key: KeychainHelper.userNameKey, treatment: .notSecret),
        Entry(key: KeychainHelper.userContextKey, treatment: .notSecret),
        Entry(key: KeychainHelper.structuredUserContextKey, treatment: .notSecret),

        // Model settings
        Entry(key: KeychainHelper.openRouterModelKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openRouterWebSearchModelKey, treatment: .notSecret, service: .search),
        Entry(key: KeychainHelper.openRouterProvidersKey, treatment: .notSecret),
        Entry(key: OpenRouterPinMap.storageKey, treatment: .notSecret),
        Entry(key: OpenRouterPinMap.corruptBackupKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openRouterReasoningEffortKey, treatment: .notSecret),
        Entry(key: KeychainHelper.legacyReasoningMigrationDoneKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openRouterToolSpendLimitPerTurnUSDKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openRouterToolSpendLimitDailyUSDKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openRouterToolSpendLimitMonthlyUSDKey, treatment: .notSecret),
        Entry(key: KeychainHelper.voiceTranscriptionProviderKey, treatment: .notSecret, service: .voice),
        Entry(key: KeychainHelper.llmProviderKey, treatment: .notSecret),
        Entry(key: KeychainHelper.lmStudioBaseURLKey, treatment: .notSecret),
        Entry(key: KeychainHelper.lmStudioModelKey, treatment: .notSecret),
        Entry(key: KeychainHelper.lmStudioDescriptionModelKey, treatment: .notSecret),
        Entry(key: KeychainHelper.lmStudioDescriptionBaseURLKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openAICompatibleBaseURLKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openAICompatibleModelKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openAICompatibleReasoningEffortKey, treatment: .notSecret),
        Entry(key: KeychainHelper.textOnlyModelEnabledKey, treatment: .notSecret),
        Entry(key: KeychainHelper.visionPreprocessorModelKey, treatment: .notSecret),
        Entry(key: KeychainHelper.visionPreprocessorProviderKey, treatment: .notSecret),
        Entry(key: KeychainHelper.visionPreprocessorBackendKey, treatment: .notSecret),
        Entry(key: KeychainHelper.visionPreprocessorReasoningEffortKey, treatment: .notSecret),
        Entry(key: KeychainHelper.archiveChunkSizeKey, treatment: .notSecret),
        Entry(key: KeychainHelper.maxContextTokensKey, treatment: .notSecret),
        Entry(key: KeychainHelper.targetContextTokensKey, treatment: .notSecret),
        Entry(key: KeychainHelper.subagentTurnTokenBudgetKey, treatment: .notSecret),

        // Provider profiles
        Entry(key: ProviderProfiles.activeProfileKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.openaiModelKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.openaiEffortKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.openaiTextOnlyKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.customProtocolKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.runtimeProtocolKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.customNativeMediaKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.runtimeNativeMediaKey, treatment: .notSecret),

        Entry(key: ProviderProfiles.opencodeModelKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.opencodeReasoningEffortKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.opencodeTextOnlyKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.customBaseURLKey, treatment: .notSecret),
        // Named servers (2026-09-25): the list holds each server's API key,
        // treated like the other provider keys (visible); the carrier
        // bindings are server ids.
        Entry(key: ProviderServers.listKey, treatment: .visible),
        Entry(key: ProviderServers.customBindingKey, treatment: .notSecret),
        Entry(key: ProviderServers.localBindingKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.customModelKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.customReasoningEffortKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.customTextOnlyKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.openrouterTextOnlyKey, treatment: .notSecret),
        Entry(key: ProviderProfiles.localTextOnlyKey, treatment: .notSecret),

        // UserDefaults-backed bookkeeping (not in the secret store, listed so
        // the completeness scan has no exceptions)
        Entry(key: KeychainHelper.serviceKeysMetadataDefaultsKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openRouterSpendLedgerDefaultsKey, treatment: .notSecret),
        Entry(key: KeychainHelper.openRouterSpendLimitBoostDefaultsKey, treatment: .notSecret),
    ]

    static let families: [Family] = [
        // Labelled deployment tokens: `servicekey_<NAME>`; surfaced to the
        // redactor as BRIGLIA_KEY_<NAME> by KeychainHelper.serviceKeyEnvironment().
        Family(prefix: KeychainHelper.serviceKeyPrefix, treatment: .redact),
        // MCP server secrets: `mcp_env_<server>_<variable>` (MCPRegistry).
        Family(prefix: "mcp_env_", treatment: .visible),
        Family(prefix: SettingsWriter.attemptMarkerPrefix, treatment: .notSecret),
    ]

    static func treatment(forKey key: String) -> Treatment? {
        if let entry = entries.first(where: { $0.key == key }) { return entry.treatment }
        if let family = families.first(where: { key.hasPrefix($0.prefix) }) { return family.treatment }
        return nil
    }

    /// Check copied shell syntax without ever turning the unwrapped value
    /// into a model ID. Apply the same rule to the saved prompt default.
    static func unsafeModelInput(_ input: String, store: [String: String], apiKey: String? = nil) -> Bool {
        guard input.count <= OpenRouterPinMap.maxModelIDLength else { return true }
        var value = input[...]
        while let first = value.first, !value.dropFirst().isEmpty {
            if (first == "<" && value.last == ">") || ("'\"`".contains(first) && value.last == first) {
                value = value.dropFirst().dropLast()
            } else if let assignment = value.range(of: #"^(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) {
                value = value[assignment.upperBound...]
            } else {
                break
            }
        }
        let unwrapped = String(value)
        return unwrapped == apiKey || input == apiKey
            || looksLikeCredential(unwrapped, store: store)
            || (value != input && looksLikeCredential(input, store: store))
            || input.unicodeScalars.contains {
                $0 == "=" || $0 == "`" || $0.properties.isQuotationMark || $0.properties.isWhitespace
            }
    }

    /// Catch accidental pastes in a model field, including a
    /// saved credential with no distinctive prefix. "sk-" includes "sk-or-".
    static func looksLikeCredential(_ value: String, store: [String: String]) -> Bool {
        guard !value.isEmpty else { return false }
        let lower = value.lowercased()
        let prefixes = ["sk-", "sk_", "oc-", "jina_", "am_", "srp-", "aiza", "gocspx-", "ya29.",
                        "gsk_", "xai-", "ghp_", "github_pat_", "hf_", "xoxb-"]
        if prefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        if let colon = value.firstIndex(of: ":"), let id = Int64(value[..<colon]),
           ManagedBots.looksLikeToken(value, botId: id) { return true }
        // Unbound servers have no carrier slot. Only decoded records
        // contribute keys, never a damaged list's raw text.
        if ProviderServers.decode(store)?.contains(where: { $0.apiKey == value }) == true { return true }
        return store.contains { key, stored in
            guard key != ProviderServers.listKey, stored == value, let treatment = treatment(forKey: key) else { return false }
            return treatment != .notSecret
        }
    }

    /// Keys of the first-class entries tagged `.redact` (the dynamic service-key
    /// family is contributed separately by `KeychainHelper.serviceKeyEnvironment()`).
    static var redactedKeys: [String] {
        entries.filter { $0.treatment == .redact }.map(\.key)
    }

    /// Keys whose field in the harness secret store the agent's file tools
    /// may not change, in catalogue order (the bot token first).
    static var editProtectedKeys: [String] {
        entries.filter { $0.editProtected }.map(\.key)
    }
}

/// Rules for the harness's own secret store (`secrets.json` under the config
/// root) as seen through the model-facing file tools. The file stays
/// agent-editable field by field — the agent legitimately updates Serper,
/// Jina, AgentMail or provider keys when the user pastes a new one — but the
/// Telegram bot token is masked on read and owned by `/switchbot`, so:
///
/// - `read_file` returns the token value as the placeholder;
/// - `edit_file` / `apply_patch` refuse any edit whose old or new text touches
///   the token field or carries a placeholder back into the file;
/// - `write_file` refuses the file outright: a whole-file rewrite composed
///   from a masked read would write the placeholder over the real token.
///
/// Files anywhere else (a project `.env`, another app's config) are untouched
/// by these rules.
enum HarnessSecretStore {
    static let tokenPlaceholder = "[REDACTED:\(KeychainHelper.telegramBotTokenKey)]"
    static let placeholderPrefix = "[REDACTED:"

    /// Minimum length for a value to be treated as a secret worth matching;
    /// shorter strings would produce false positives on ordinary text.
    static let minimumSecretLength = 8

    static var storePath: String { KeychainHelper.secretStorePath }

    /// True when `path` (already absolute) denotes the secret store, after
    /// resolving symlinks on both sides so `/var` vs `/private/var` and a
    /// linked config directory compare equal.
    static func isSecretStore(_ path: String) -> Bool {
        let candidate = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let store = URL(fileURLWithPath: storePath).resolvingSymlinksInPath().standardizedFileURL.path
        return candidate == store
    }

    private static func storedToken() -> String? {
        guard let token = KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey),
              token.count >= minimumSecretLength else { return nil }
        return token
    }

    /// The stored value of an edit-protected key, when it is long enough
    /// to be matched as a secret.
    private static func storedValue(_ key: String) -> String? {
        guard let value = KeychainHelper.load(key: key), value.count >= minimumSecretLength else { return nil }
        return value
    }

    /// The edit-protected keys other than the bot token (today: the phone
    /// link key). The bot token keeps its own code path and its own words,
    /// unchanged; these follow the catalogue.
    private static var otherProtectedKeys: [String] {
        CredentialCatalog.editProtectedKeys.filter { $0 != KeychainHelper.telegramBotTokenKey }
    }

    private static func owner(of key: String) -> String {
        key == KeychainHelper.phoneLinkKeyKey ? "the phone app's pairing (`briglia menu`, reset phone link)" : "Briglia"
    }

    /// The store's text with the Telegram token value replaced by the
    /// placeholder, and likewise every other edit-protected value.
    static func maskedForRead(_ text: String) -> String {
        var masked = text
        if let token = storedToken() { masked = masked.replacingOccurrences(of: token, with: tokenPlaceholder) }
        for key in otherProtectedKeys {
            if let value = storedValue(key) { masked = masked.replacingOccurrences(of: value, with: "\(placeholderPrefix)\(key)]") }
        }
        return masked
    }

    /// Reason to refuse an in-place edit of the store, or nil when the edit is
    /// a targeted change to some other field.
    static func editRefusal(oldText: String, newText: String) -> String? {
        if newText.contains(placeholderPrefix) {
            return "edit refused: new_string contains a \(placeholderPrefix)…] placeholder. That is the masked display of the Telegram bot token, not file content — never write it back. The token field is managed by /switchbot; every other field of this file can be edited one at a time."
        }
        return refusalForTokenField(texts: [oldText, newText])
    }

    /// Reason to refuse an apply_patch hunk set on the store, or nil.
    static func patchRefusal(hunks: [ApplyPatch.Hunk]) -> String? {
        var changed: [(added: Bool, text: String)] = []
        for hunk in hunks {
            for (kind, line) in hunk.diff where kind != .context {
                changed.append((added: kind == .added, text: line))
            }
        }
        return patchRefusal(changedLines: changed)
    }

    /// Engine-neutral form (shared by the legacy `apply_patch` and the GPT
    /// `CodexPatch` engine through `EditProtections`): every non-context
    /// line of the patch, in patch order, flagged when it is an added line.
    static func patchRefusal(changedLines: [(added: Bool, text: String)]) -> String? {
        var touched: [String] = []
        for line in changedLines {
            if line.added, line.text.contains(placeholderPrefix) {
                return "patch refused: an added line contains a \(placeholderPrefix)…] placeholder. That is the masked display of the Telegram bot token, not file content — never write it back."
            }
            touched.append(line.text)
        }
        return refusalForTokenField(texts: touched)
    }

    static var wholeFileRewriteRefusal: String {
        "write_file refused: \(storePath) is Briglia's own secret store and is read with the Telegram bot token masked, so a whole-file rewrite would overwrite the real token with the placeholder. Use edit_file for individual fields (Serper, Jina, AgentMail, provider keys…); the token itself is managed by /switchbot."
    }

    static var deleteOrMoveRefusal: String {
        "refused: \(storePath) is Briglia's own secret store and cannot be deleted or moved by the file tools. Use edit_file for individual fields; /deleteuserdata removes the store."
    }

    /// The same two refusals as the GPT `apply_patch` (CodexPatch) words
    /// them: a GPT run has no edit_file or write_file (pre-release review S2).
    static var patchWholeFileRewriteRefusal: String {
        "refused: \(storePath) is Briglia's own secret store and is read with the Telegram bot token masked, so writing the whole file would overwrite the real token with the placeholder. Change individual fields (Serper, Jina, AgentMail, provider keys…) with an *** Update File hunk; the token itself is managed by /switchbot."
    }

    static var patchDeleteOrMoveRefusal: String {
        "refused: \(storePath) is Briglia's own secret store and cannot be deleted or moved by apply_patch. Change individual fields with an *** Update File hunk; /deleteuserdata removes the store."
    }

    /// Post-edit invariant, the check the text-level refusals cannot provide
    /// (an edit may target a substring of the token or of the field name):
    /// parse both versions of the store and require the token entry to be
    /// byte-identical. A result that is no longer a JSON object of strings is
    /// refused too — the store's own loader would reject it and every key
    /// would be lost to the daemon.
    static func tokenInvariantViolation(original: String, updated: String) -> String? {
        func parse(_ s: String) -> [String: String]? {
            guard let data = s.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            var out: [String: String] = [:]
            for (k, v) in obj {
                guard let str = v as? String else { return nil }
                out[k] = str
            }
            return out
        }
        guard let after = parse(updated) else {
            return "edit refused: the result is not a JSON object of string values, which is the only shape Briglia's secret store accepts — the daemon would lose every key. Edit one field at a time and keep the file valid JSON."
        }
        let before = parse(original)
        let key = KeychainHelper.telegramBotTokenKey
        if before?[key] != after[key] {
            return "edit refused: the result changes the Telegram bot token entry of Briglia's secret store (the edit overlapped the token or its field name). The token is managed by /switchbot (and `briglia setup`); every other field of this file can be edited one at a time."
        }
        for other in otherProtectedKeys where before?[other] != after[other] {
            return "edit refused: the result changes the \(other) entry of Briglia's secret store (the edit overlapped the value or its field name). It is managed by \(owner(of: other)); every other field of this file can be edited one at a time."
        }
        return nil
    }

    private static func refusalForTokenField(texts: [String]) -> String? {
        let fieldMarker = "\"\(KeychainHelper.telegramBotTokenKey)\""
        let token = storedToken()
        for text in texts {
            if text.contains(fieldMarker) || (token.map { text.contains($0) } ?? false) {
                return "edit refused: this change touches the Telegram bot token field of Briglia's secret store. The token is managed by /switchbot (and `briglia setup`); every other field of this file can be edited one at a time."
            }
        }
        for key in otherProtectedKeys {
            let marker = "\"\(key)\""
            let value = storedValue(key)
            for text in texts where text.contains(marker) || (value.map { text.contains($0) } ?? false) {
                return "edit refused: this change touches the \(key) field of Briglia's secret store. It is managed by \(owner(of: key)); every other field of this file can be edited one at a time."
            }
        }
        return nil
    }
}
