import Foundation

extension HostContractRoutePicker {
    // Frozen b08b3afc nested decoder for legacy changes. In particular
    // version is a required Int with NO comparison to 1. Unknown members
    // disappear during an ordinary read-modify-write.
    private struct PriorDocument: Codable {
        struct Expectation: Codable {
            var store, generation: String
            var requireUsable, requireNoPending: Bool
            var basis: Bool?
        }
        struct Change: Codable {
            var version: Int
            var id, origin, label, category: String
            var writes, expected: [String: String]
            var deletes: [String]
            var routeDigest, storeDigest: String?
            var validateOnly: Bool?
            var telegramRemoveGuard: TelegramRemoveGuard?
            var epoch: Int
            var identity: SettingsIdentityOp?
            var subscription: SettingsSubscriptionOp?
            var subscriptionExpectations: [Expectation]
            var siwc: SIWCSettingsOp?
            var wipeAgentMailInstall: Bool
            var webBackendMirror, reply: String?
            var acceptPending: Bool
            var requestDigest: String?
        }
        struct Staged: Codable { var ticket: String; var change: Change; var stagedAt: Date }
        struct Active: Codable { var ticket, attempt: String; var change: Change; var state: String; var claimedAt: Date }
        struct Slot: Codable { var staged: Staged?; var active: Active? }
        var version: Int
        var slots: [String: Slot]
        var attempts: [String: SettingsPendingStore.Attempt]
        var lastResults: [SettingsPendingStore.Result]
        var callerRequests: [SettingsPendingStore.CallerRecord]?
    }

    static func downgradeCases(_ log: HostCheckLog, _ legacy: Store, _ login: SubscriptionAuthStore,
                               _ writer: SettingsWriter, _ host: FakeSettingsOwner) async throws {
        try install(legacy)
        try ProviderProfiles.activate(.openai)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        decoder.dateDecodingStrategy = .iso8601
        encoder.dateEncodingStrategy = .iso8601
        func priorRewrite() throws -> Data {
            let bytes = try Data(contentsOf: SettingsPendingStore.url)
            let old = try decoder.decode(PriorDocument.self, from: bytes)
            return try encoder.encode(old)
        }
        var ordinary = PreparedChange(origin: "setup-api", label: "ordinary", epoch: try ReplacementEpoch.read())
        ordinary.subscriptionExpectations = [.init(store: login.directory.path, generation: "ordinary",
                                                  requireUsable: true, requireNoPending: false)]
        let oldTicket = try SettingsWriter.stage(ordinary)
        let oldBytes = try priorRewrite()
        let decoded = try decoder.decode(SettingsPendingStore.Document.self, from: oldBytes)
        log.check("RP72 ordinary staged v1 survives the prior decoder and its rewrite",
                  decoded.slots["ai"]?.staged?.change.subscriptionExpectations == ordinary.subscriptionExpectations
                  && decoded.slots["ai"]?.staged?.ticket == oldTicket)
        _ = try SettingsWriter.cancelStaged(ticket: oldTicket)

        let change = try await prepare(request("rp-downgrade-legacy", "chatgpt", target, "low", from: status()))
        let bytes = try Data(contentsOf: HostStoredState.settingsFile)
        host.busy = true
        let staged = await writer.commit(change)
        host.busy = false
        guard let ticket = staged.ticket, let original = try login.read() else {
            throw SettingsCommitError.refused("missing downgrade fixture")
        }
        var replacement = original
        replacement.credential?.account = "rp-downgrade-other"
        try login.write(replacement)
        defer { try? login.write(original) }
        let auth = try Data(contentsOf: login.file)
        var control = try JSONSerialization.jsonObject(with: change.encoded()) as? Object ?? [:]
        control["version"] = 2
        let lost = try decoder.decode(PriorDocument.Change.self, from: JSONSerialization.data(withJSONObject: control))
        let rewritten = String(decoding: try encoder.encode(lost), as: UTF8.self)
        log.check("RP73 numeric version control loses the account guard and accepts the replacement generation",
                  lost.version == 2 && !rewritten.contains("accountFingerprint") && !rewritten.contains("routePickerProvider")
                  && lost.subscriptionExpectations.contains { $0.generation == replacement.generation && $0.requireUsable && $0.requireNoPending }
                  && replacement.pendingLogin == nil && replacement.credential != nil && replacement.requiresLogin != true)

        let lease = try InstanceLease.acquire(label: "selector downgrade recovery").get()
        defer { lease.release() }
        for phase in ["staged", "active", "restaged"] {
            if phase == "active" {
                try SettingsPendingStore.update { doc in
                    guard let waiting = doc.slots["ai"]?.staged else { throw SettingsCommitError.refused("missing ticket") }
                    doc.slots["ai"] = .init(active: .init(ticket: waiting.ticket, attempt: "rp-claim", change: waiting.change,
                                                        state: "claimed", claimedAt: Date()))
                }
            } else if phase == "restaged" { try SettingsRecovery.run() }
            // A compatible ordinary writer changes another record.
            try SettingsPendingStore.update { doc in
                doc.appendResult(.init(category: "email", label: phase, state: "applied", at: Date()))
            }
            let slot = try SettingsPendingStore.read().slots["ai"]
            let saved = slot?.staged?.change ?? slot?.active?.change
            var incompatible = false
            do { _ = try priorRewrite() }
            catch DecodingError.typeMismatch(_, let context) { incompatible = context.codingPath.last?.stringValue == "version" }
            log.check("RP74 \(phase) ordinary rewrite preserves guards, prior owner cannot decode for execution or rewrite",
                      incompatible && saved?.validFormat == true && saved?.routePickerProvider == "chatgpt"
                      && saved?.subscriptionExpectations == change.subscriptionExpectations
                      && (phase == "active" ? slot?.active?.ticket : slot?.staged?.ticket) == ticket)
        }
        let refused = await writer.applyStaged(category: "ai")
        log.check("RP75 deferred activation refuses same-generation account replacement after recovery",
                  refused?.code == "conflict" && lookup(change.id)["state"] as? String == "refused"
                  && (try? Data(contentsOf: HostStoredState.settingsFile)) == bytes && (try? Data(contentsOf: login.file)) == auth)
    }

    static func migrationCases(_ log: HostCheckLog, _ official: Store, _ store: SIWCStore,
                               _ writer: SettingsWriter, _ host: FakeSettingsOwner) async throws {
        let tokens = try Data(contentsOf: store.tokenFile)
        let registrations = try Data(contentsOf: store.registrationsFile)
        let legacy = SubscriptionAuthStore().file
        let legacyBytes = try Data(contentsOf: legacy)
        let file = HostStoredState.settingsFile
        for go in [true, false] {
            let name = go ? "go" : "custom"
            let credential = go ? ProviderProfiles.opencodeApiKeyKey : ProviderProfiles.customApiKeyKey
            let model = go ? "gpt-5.6-luna" : "keyed-model"
            var fixture = official.filter { SIWCSelection.selectionKeys.contains($0.key) }
            fixture[KeychainHelper.llmProviderKey] = "openai_compatible"
            fixture[KeychainHelper.openAICompatibleModelKey] = model
            fixture[KeychainHelper.openAICompatibleBaseURLKey] = go ? OpenCodeGo.baseURL : "https://rp-keyed.invalid/v1"
            fixture[KeychainHelper.openAICompatibleApiKeyKey] = "rp-runtime-only"
            fixture[KeychainHelper.openAICompatibleReasoningEffortKey] = go ? "minimal" : "low"
            fixture[ProviderProfiles.runtimeProtocolKey] = "responses"
            let safe = RoutePicker.projectedStore(fixture)
            try install(safe)
            let eligible = status()
            let body = request("rp-eligible-\(name)", "chatgpt", target, "low", from: eligible)
            let allowed = try await prepare(body)
            var forbidden = allowed
            forbidden.writes[credential] = "rp-runtime-only"
            log.check("RP76 \(name) configured profile permits reactivation, SIWC still rejects credential writes",
                      safe[credential] == "rp-runtime-only" && !row(eligible, "chatgpt").isEmpty
                      && allowed.siwc?.kind == .reactivate && SIWCTypeBoundary.violation(allowed) == nil
                      && SIWCTypeBoundary.violation(forbidden) == SIWCTypeBoundary.message)
            for busy in [false, true] {
                try install(fixture)
                host.busy = busy
                let bytes = try Data(contentsOf: file)
                let full = API.setupAPI("status") ?? [:]
                let picker = full["route_picker"] as? Object ?? [:]
                let active = picker["active"] as? String ?? ""
                let suffix = "\(name)-\(busy)"
                let direct = request("rp-direct-\(suffix)", "chatgpt", target, "low", from: picker)
                let stale = request("rp-stale-\(suffix)", "chatgpt", target, "low", from: eligible)
                let denied = try await forwardedApply(direct)
                let outdated = try await forwardedApply(stale)
                let empty = try SettingsPendingStore.read().slots.isEmpty
                log.check("RP77 inferred \(suffix) omits only unsafe official activation, no partial migration on direct or stale tuple",
                          ordinary(full, "chatgpt")["configured"] as? Bool == true && row(picker, "chatgpt").isEmpty
                          && (go ? active == "opencode" : active.hasPrefix("server:")) && row(picker, active)["model"] as? String == model
                          && API.code(denied) == "invalid_value" && API.code(outdated) == "stale" && empty
                          && (try? Data(contentsOf: file)) == bytes)
                let other = try await prepare(request("rp-healthy-\(suffix)", active, model, "high", from: picker))
                let reply = await SettingsClient.forward(other)
                let intact = (try? Data(contentsOf: file)) == bytes
                host.busy = false
                let settled = busy ? await writer.applyStaged(category: "ai") : nil
                let saved = try KeychainHelper.strictSnapshot()
                log.check("RP78 healthy \(suffix) alternative migrates atomically and keeps both logins and the provider key",
                          (busy ? reply.state == .pending && intact && settled?.state == .applied : reply.state == .applied)
                          && saved[credential] == "rp-runtime-only" && saved[KeychainHelper.openAICompatibleApiKeyKey] == "rp-runtime-only"
                          && saved[KeychainHelper.openAICompatibleReasoningEffortKey] == "high"
                          && SIWCSelection.selectionKeys.allSatisfy { saved[$0] == fixture[$0] }
                          && (try? Data(contentsOf: legacy)) == legacyBytes && (try? Data(contentsOf: store.tokenFile)) == tokens
                          && (try? Data(contentsOf: store.registrationsFile)) == registrations && !row(status(), "chatgpt").isEmpty)
            }
        }
        try await outgoingCases(log, official, store, writer, host)
    }

    static func outgoingCases(_ log: HostCheckLog, _ official: Store, _ store: SIWCStore,
                              _ writer: SettingsWriter, _ host: FakeSettingsOwner) async throws {
        defer { host.busy = false }
        let file = HostStoredState.settingsFile
        let auth = [SubscriptionAuthStore().file, store.tokenFile, store.registrationsFile]
        let original = try auth.map { try Data(contentsOf: $0) }
        func unchangedLogin() -> Bool {
            zip(auth, original).allSatisfy { (try? Data(contentsOf: $0.0)) == $0.1 }
        }
        let slot = KeychainHelper.openAICompatibleApiKeyKey
        let endpoint = KeychainHelper.openAICompatibleBaseURLKey
        let secret = "rp-only-key-4271"
        let saved = "rp-saved-key-4271"
        let mixed = "https://OPENCODE.AI/zen/go/v1"
        let different = "https://opencode.ai/zen/v1"
        var fixture = official.filter { SIWCSelection.selectionKeys.contains($0.key) }
        fixture[KeychainHelper.llmProviderKey] = "openai_compatible"
        fixture[KeychainHelper.openAICompatibleModelKey] = "gpt-5.6-luna"
        fixture[KeychainHelper.openAICompatibleReasoningEffortKey] = "minimal"
        fixture[ProviderProfiles.runtimeProtocolKey] = "responses"
        fixture[slot] = secret
        fixture[ProviderProfiles.openaiApiKeyKey] = saved
        fixture[ProviderProfiles.openaiModelKey] = "lab-api-model"
        fixture[KeychainHelper.openRouterApiKeyKey] = "rp-router-key"
        fixture[KeychainHelper.openRouterModelKey] = custom
        var backed = fixture
        backed[endpoint] = mixed
        backed[ProviderProfiles.opencodeApiKeyKey] = secret
        backed[ProviderProfiles.opencodeModelKey] = "gpt-5.6-luna"
        try install(backed)
        let eligible = status()
        let allowed = try await prepare(request("rp-backed-mixed", "chatgpt", target, "low", from: eligible))
        let switched = await SettingsClient.forward(allowed)
        let after = try KeychainHelper.strictSnapshot()
        log.check("RP82 mixed-case Go with an exact saved key permits official activation",
                  switched.state == .applied && allowed.siwc?.kind == .reactivate && after[slot] == nil
                  && after[ProviderProfiles.opencodeApiKeyKey] == secret && unchangedLogin()
                  && row(eligible, "openai")["model"] as? String == "lab-api-model")

        for (name, url) in [("mixed", mixed), ("path", different), ("carrier", "https://outgoing.invalid/v1")] {
            var unsafe = fixture
            unsafe[endpoint] = url
            if name == "carrier" {
                unsafe[ProviderProfiles.customBaseURLKey] = "https://saved.invalid/v1"
                unsafe[ProviderProfiles.customApiKeyKey] = saved
                unsafe[ProviderProfiles.customModelKey] = "keyed-model"
            }
            try install(unsafe)
            let bytes = try Data(contentsOf: file)
            let full = API.setupAPI("status") ?? [:]
            let picker = full["route_picker"] as? Object ?? [:]
            let hidden = [secret, saved].flatMap { [$0, SettingsDigest.of($0), OpenRouterPinMap.sha256($0)] }
            func privateReply(_ reply: Object?) -> Bool {
                guard let reply, let text = PreparedChange.jsonText(reply) else { return false }
                return !hidden.contains { text.contains($0) }
            }
            log.check("RP83 \(name) discarded inference offers only the native alternative",
                      ordinary(full, "chatgpt")["configured"] as? Bool == true && picker["active"] == nil
                      && rows(picker).compactMap { $0["id"] as? String } == ["openrouter"]
                      && (name == "carrier" || SessionAffinity.isOpenCodeBaseURL(url))
                      && privateReply(picker)
                      && (try? Data(contentsOf: file)) == bytes && unchangedLogin())
            for busy in [false, true] {
                try install(unsafe)
                host.busy = busy
                let suffix = "\(name)-\(busy)"
                let before = try Data(contentsOf: file)
                let pending = try Data(contentsOf: SettingsPendingStore.url)
                func intact() -> Bool {
                    (try? Data(contentsOf: file)) == before && unchangedLogin()
                        && (try? Data(contentsOf: SettingsPendingStore.url)) == pending
                        && (try? SettingsPendingStore.read().slots.isEmpty) == true
                }
                for (id, model, effort) in [("chatgpt", target, "low"), ("openai", "lab-api-model", "default")] {
                    let direct = request("rp-direct-\(id)-\(suffix)", id, model, effort, from: picker)
                    let stale = request("rp-stale-\(id)-\(suffix)", id, model, effort, from: eligible)
                    let denied = try await forwardedApply(direct)
                    let untouched = intact()
                    let outdated = try await forwardedApply(stale)
                    log.check("RP84 \(suffix) \(id) direct and stale refusals preserve settings, logins, registration and pending bytes",
                              API.code(denied) == "invalid_value" && untouched && API.code(outdated) == "stale" && intact()
                              && privateReply(denied) && privateReply(outdated))
                }
                let change = try await prepare(request("rp-native-\(suffix)", "openrouter", custom, "high", from: picker))
                let reply = await SettingsClient.forward(change)
                let waiting = (try? Data(contentsOf: file)) == before
                host.busy = false
                let applied = busy ? await writer.applyStaged(category: "ai") : nil
                let current = try KeychainHelper.strictSnapshot()
                let next = RoutePicker.snapshot(RoutePicker.projectedStore(current), migratingFrom: current).json
                log.check("RP85 \(suffix) OpenRouter preserves the outgoing slot across the next selection",
                          (busy ? reply.state == .pending && waiting && applied?.state == .applied : reply.state == .applied)
                          && current[slot] == secret && current[endpoint] == url && unchangedLogin()
                          && current[ProviderProfiles.customApiKeyKey] == unsafe[ProviderProfiles.customApiKeyKey]
                          && current[ProviderProfiles.opencodeApiKeyKey] == nil && next["active"] as? String == "openrouter"
                          && row(next, "chatgpt").isEmpty && row(next, "openai").isEmpty)
            }
        }

        try await savedKeyCases(log, backed, writer, host)
        try await oldLoginCases(log, fixture, unchangedLogin)
    }

    /// An assistant that once used the old ChatGPT login and then took
    /// OpenRouter: the login's generation is still in the runtime slot, and
    /// no saved copy matches it any more.
    static func oldLoginCases(_ log: HostCheckLog, _ fixture: Store, _ unchangedLogin: () -> Bool) async throws {
        let slot = KeychainHelper.openAICompatibleApiKeyKey
        let endpoint = KeychainHelper.openAICompatibleBaseURLKey
        let goKey = "rp-go-key-4271"
        var chosen = fixture
        chosen[ProviderProfiles.activeProfileKey] = "openrouter"
        chosen[KeychainHelper.llmProviderKey] = LLMProvider.openRouter.rawValue
        chosen[slot] = UUID().uuidString
        chosen[endpoint] = SubscriptionEndpoint.inference
        chosen[ProviderProfiles.opencodeApiKeyKey] = goKey
        chosen[ProviderProfiles.opencodeModelKey] = "gpt-5.6-luna"
        let never = chosen.filter { !SIWCSelection.selectionKeys.contains($0.key) }
        for (name, values) in [("chosen", chosen), ("never", never)] {
            for (provider, model) in [("opencode", "gpt-5.6-luna"), ("openai", "lab-api-model")] {
                try install(values)
                let picker = status()
                log.check("RP93 \(name) \(provider) a leftover of the old login hides no other provider",
                          picker["active"] as? String == "openrouter" && !row(picker, "openrouter").isEmpty
                          && !row(picker, "opencode").isEmpty && !row(picker, "openai").isEmpty
                          && (name == "never" || !row(picker, "chatgpt").isEmpty))
                // Without the row there is nothing to prepare. That is a failed check, not the end of the group.
                let change = try? await prepare(request("rp-old-login-\(name)-\(provider)", provider, model, "default", from: picker))
                var reply: SettingsCommitResult?
                if let change { reply = await SettingsClient.forward(change) }
                let saved = try KeychainHelper.strictSnapshot()
                log.check("RP94 \(name) \(provider) can be chosen over the leftover, sign-ins stay as they were",
                          reply?.state == .applied && saved[ProviderProfiles.activeProfileKey] == provider
                          && saved[slot] == values[provider == "opencode" ? ProviderProfiles.opencodeApiKeyKey : ProviderProfiles.openaiApiKeyKey]
                          && saved[endpoint] != SubscriptionEndpoint.inference && unchangedLogin())
            }
        }
        // Anything else in the slot may be the only copy of a key.
        for (name, address, active) in [("address", "https://outgoing.invalid/v1", "openrouter"),
                                        ("profile", SubscriptionEndpoint.inference, "opencode")] {
            var unsafe = chosen
            unsafe[endpoint] = address
            unsafe[ProviderProfiles.activeProfileKey] = active
            if active == "opencode" { unsafe[KeychainHelper.llmProviderKey] = "openai_compatible" }
            try install(unsafe)
            let picker = status()
            log.check("RP95 \(name) an unsaved key elsewhere stays protected",
                      !row(picker, "openrouter").isEmpty && row(picker, "chatgpt").isEmpty && row(picker, "openai").isEmpty)
        }
    }

    static func savedKeyCases(_ log: HostCheckLog, _ backed: Store, _ writer: SettingsWriter,
                              _ host: FakeSettingsOwner) async throws {
        let slot = KeychainHelper.openAICompatibleApiKeyKey
        let endpoint = KeychainHelper.openAICompatibleBaseURLKey
        let goKey = ProviderProfiles.opencodeApiKeyKey
        let saved = "rp-other-key-4271"
        func picker(_ values: Store) -> Object {
            RoutePicker.snapshot(RoutePicker.projectedStore(values), migratingFrom: values).json
        }
        var go = backed
        go[endpoint] = OpenCodeGo.baseURL
        go[goKey] = saved
        go[KeychainHelper.openAICompatibleReasoningEffortKey] = "low"
        // Same endpoint with a different key: an effort edit is safe,
        // but activating even a different model of this profile is not.
        for explicit in [false, true] {
            var conflict = go
            if explicit { conflict[ProviderProfiles.activeProfileKey] = "opencode" }
            try install(conflict)
            let current = picker(conflict)
            let models = row(current, "opencode")["models"] as? [Object] ?? []
            let body = request("rp-go-reload-\(explicit)", "opencode", "glm-5.3-flash", "high", from: current)
            let denied = try await forwardedApply(body)
            let edit = try await prepare(request("rp-go-edit-\(explicit)", "opencode", "gpt-5.6-luna", "high", from: current))
            let reply = await SettingsClient.forward(edit)
            let after = try KeychainHelper.strictSnapshot()
            log.check("RP86 explicit=\(explicit) conflicting Go permits only the running model and preserves both keys",
                      current["active"] as? String == "opencode" && row(current, "chatgpt").isEmpty
                      && models.compactMap { $0["id"] as? String } == ["gpt-5.6-luna"]
                      && API.code(denied) == "invalid_value" && reply.state == .applied
                      && after[slot] == go[slot] && after[goKey] == saved
                      && after[KeychainHelper.openAICompatibleReasoningEffortKey] == "high")
        }
        var path = backed
        path[endpoint] = "https://opencode.ai/zen/v1"
        var api = go
        api[ProviderProfiles.activeProfileKey] = "openai"
        api[endpoint] = "https://api.openai.com/v1"
        var partial = go
        partial[ProviderProfiles.opencodeModelKey] = nil
        var exact = go
        exact[slot] = "rp-\u{e9}-only"
        exact[goKey] = "rp-e\u{301}-only"
        var carrier = go
        carrier[endpoint] = "https://keyed.invalid/v1"
        carrier[ProviderProfiles.customBaseURLKey] = carrier[endpoint]
        carrier[ProviderProfiles.customApiKeyKey] = saved
        carrier[ProviderProfiles.customModelKey] = "gpt-5.6-luna"
        carrier[ProviderProfiles.customProtocolKey] = "responses"
        let other = ProviderServers.Server(id: "srv-01234567", name: "Other", baseURL: "https://other.invalid/v1",
                                           apiKey: saved, model: "keyed-model", textOnly: false)
        carrier[ProviderServers.listKey] = ProviderServers.encode([other])
        for (name, values) in [("path", path), ("api", api), ("partial", partial), ("bytes", exact), ("carrier", carrier)] {
            let status = picker(values)
            log.check("RP87 \(name) requires an exact backup in the corresponding profile or server",
                      row(status, "chatgpt").isEmpty && row(status, "server:" + other.id).isEmpty
                      && (name == "api" ? status["active"] as? String == "openai" : row(status, "openai").isEmpty)
                      && !row(status, "openrouter").isEmpty)
        }
        var server = other
        server.apiKey = carrier[slot]
        server.baseURL = "https://keyed.invalid/v1"
        carrier[ProviderServers.listKey] = ProviderServers.encode([server])
        try install(carrier)
        let switchBody = request("rp-server-backup", "chatgpt", target, "low", from: picker(carrier))
        let activation = try await prepare(switchBody)
        let reply = await SettingsClient.forward(activation)
        let stored = try KeychainHelper.strictSnapshot()
        log.check("RP88 matching named server backs the slot despite a different carrier key",
                  reply.state == .applied && stored[slot] == nil && stored[ProviderProfiles.customApiKeyKey] == saved
                  && ProviderServers.decode(stored)?.contains(server) == true)

        for id in ["chatgpt", "openai"] {
            try install(backed)
            let body = request("rp-backup-race-\(id)", id, id == "chatgpt" ? target : "lab-api-model", "low", from: picker(backed))
            let change = try await prepare(body)
            host.busy = true
            let staged = await SettingsClient.forward(change)
            host.busy = false
            try KeychainHelper.save(key: goKey, value: saved)
            let before = try Data(contentsOf: HostStoredState.settingsFile)
            let refused = await writer.applyStaged(category: "ai")
            log.check("RP89 \(id) queued activation refuses rotation of the only backup",
                      staged.state == .pending && refused?.code == "conflict"
                      && (try? Data(contentsOf: HostStoredState.settingsFile)) == before
                      && (try? SettingsPendingStore.read().slots.isEmpty) == true)
        }

        let local = ProviderServers.Server(id: "srv-76543210", name: "Local", baseURL: "http://localhost:7123",
                                           model: "local-model", textOnly: false)
        for mirrored in [false, true] {
            var keyed = carrier
            keyed[ProviderServers.listKey] = ProviderServers.encode([local])
            if mirrored { keyed[slot] = saved }
            try install(keyed)
            let body = request("rp-local-\(mirrored)", "server:" + local.id, local.model, "default", from: picker(keyed))
            let change = try await prepare(body)
            let result = await SettingsClient.forward(change)
            let now = try KeychainHelper.strictSnapshot()
            log.check("RP90 mirrored=\(mirrored) keyless switch retires only an exact redundant custom copy",
                      result.state == .applied && ProviderServers.activeServerID(now) == local.id
                      && now[slot] == (mirrored ? nil : keyed[slot]) && now[ProviderProfiles.customApiKeyKey] == saved
                      && ProviderServers.decode(now)?.contains(where: { $0.apiKey == saved && $0.baseURL == server.baseURL }) == true)
        }
        var bound = carrier
        bound[ProviderServers.customBindingKey] = server.id
        try install(bound)
        let native = try await prepare(request("rp-bound-conflict", "openrouter", custom, "high", from: picker(bound)))
        let result = await SettingsClient.forward(native)
        let preserved = try KeychainHelper.strictSnapshot()
        log.check("RP91 native switch cannot reconcile a conflicting carrier over a saved server key",
                  result.state == .applied && preserved[ProviderServers.listKey] == bound[ProviderServers.listKey]
                  && preserved[slot] == bound[slot] && preserved[ProviderProfiles.customApiKeyKey] == saved)

        var legacy = go.filter { !SIWCSelection.selectionKeys.contains($0.key) }
        legacy[ProviderProfiles.subscriptionModelKey] = target
        legacy[ProviderProfiles.subscriptionGenerationKey] = try SubscriptionAuthStore().read()?.generation
        var safe = legacy
        safe[goKey] = safe[slot]
        try install(legacy)
        let forced = request("rp-legacy-overwrite", "chatgpt", target, "low", from: picker(legacy))
        let before = try Data(contentsOf: HostStoredState.settingsFile)
        let denied = try await forwardedApply(forced)
        log.check("RP92 legacy activation also requires the outgoing key to survive",
                  !row(picker(safe), "chatgpt").isEmpty && row(picker(legacy), "chatgpt").isEmpty
                  && API.code(denied) == "invalid_value" && (try? Data(contentsOf: HostStoredState.settingsFile)) == before)
    }

    static func displayCases(_ log: HostCheckLog, _ manager: ConversationManager) async throws {
        func displays(_ label: String) -> Bool {
            let stored = HostDiscover.reply()["display"] as? Object
            let owner = HostStatus.reply(manager: manager)["display"] as? Object
            return stored?["model"] as? String == label && owner?["model"] as? String == label
        }
        for (running, saved, label) in [("glm-5.3-flash", "gpt-5.6-luna", "GLM 5.3 Flash"),
                                        ("gpt-5.6-luna", "glm-5.3-flash", "GPT 5.6 Luna")] {
            var fixture = goRuntime
            fixture[KeychainHelper.openAICompatibleModelKey] = running
            fixture[ProviderProfiles.opencodeModelKey] = saved
            try install(fixture)
            for effort in ["high", "low"] {
                let bytes = try Data(contentsOf: HostStoredState.settingsFile)
                let full = API.setupAPI("status") ?? [:]
                let picker = full["route_picker"] as? Object ?? [:]
                let current = row(picker, "opencode")
                log.check("RP79 owner and discover show \(label) at \(effort), ordinary settings retain \(saved)",
                          displays(label) && current["model"] as? String == running && current["effort"] as? String == effort
                          && current["profile_model"] as? String == saved && ordinary(full, "opencode")["model"] as? String == saved
                          && (try? Data(contentsOf: HostStoredState.settingsFile)) == bytes)
                if effort == "high" {
                    let change = try await prepare(request("rp-display-\(running)", "opencode", running, "low", from: picker))
                    let reply = await SettingsClient.forward(change)
                    log.check("RP80 effort-only edit preserves divergent model slots \(running)", reply.state == .applied
                              && change.writes == [KeychainHelper.openAICompatibleReasoningEffortKey: "low"] && change.deletes.isEmpty)
                }
            }
        }
        for (key, value) in [(ProviderProfiles.activeProfileKey, nil as String?),
                             (KeychainHelper.openAICompatibleBaseURLKey, "https://other.invalid/v1"),
                             (KeychainHelper.openAICompatibleModelKey, "https://secret.invalid"),
                             (KeychainHelper.openAICompatibleModelKey, "bad\nlabel")] {
            var ambiguous = goRuntime
            ambiguous[key] = value
            try install(ambiguous)
            let before = try Data(contentsOf: HostStoredState.settingsFile)
            log.check("RP81 ambiguous legacy or unsafe runtime \(key) stays unknown without migration",
                      displays(HostStoredState.notKnown) && (try? Data(contentsOf: HostStoredState.settingsFile)) == before)
        }
    }
}
