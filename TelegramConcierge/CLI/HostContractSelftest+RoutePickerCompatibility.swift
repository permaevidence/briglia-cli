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
