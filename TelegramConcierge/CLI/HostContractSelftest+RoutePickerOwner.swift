import Foundation

extension HostContractRoutePicker {
    static func ownerCases(_ log: HostCheckLog, store: SIWCStore, client: String) async throws {
        let official = try KeychainHelper.strictSnapshot()
        let login = SubscriptionAuthStore()
        try ProviderProfiles.saveProfile(.chatgpt, apiKey: nil, baseURL: nil, model: target, effort: "high", textOnly: false)
        try ProviderProfiles.activate(.chatgpt)
        let legacy = try KeychainHelper.strictSnapshot()
        for (name, fixture) in [("legacy", legacy), ("official", official), ("openai", legacy), ("opencode", legacy)] {
            try install(fixture)
            try await divergence(log, name)
        }

        try install(official)
        let host = FakeSettingsOwner()
        let writer = SettingsWriter(host: host)
        let manager = ConversationManager()
        manager.settingsWriterStorage = writer
        let socket = AppChatSocketServer()
        socket.start(manager: manager)
        defer { socket.stop(); withExtendedLifetime(manager) {} }
        let enforcement = ProviderReadiness.enforcesRemovalForTesting
        ProviderReadiness.enforcesRemovalForTesting = true
        defer { ProviderReadiness.enforcesRemovalForTesting = enforcement }
        for (name, fixture) in [("official", official), ("legacy", legacy)] {
            try install(fixture)
            try await forwarded(log, name, writer, host, store, client, login)
        }
        try await competition(log, writer, host)
        try await results(log, writer, host)
        let beforeCorrections = try KeychainHelper.strictSnapshot()
        try await downgradeCases(log, legacy, login, writer, host)
        try await migrationCases(log, official, store, writer, host)
        try install(beforeCorrections)
        try await scopes(log, official, legacy, login)
    }

    static func divergence(_ log: HostCheckLog, _ name: String) async throws {
        let chat = name == "legacy" || name == "official"
        let id = chat ? "chatgpt" : name
        let running = name == "opencode" ? "gpt-5.6-luna" : target
        let remembered = name == "opencode" ? "glm-5.3" : retired
        if chat {
            let modelKey = name == "legacy" ? ProviderProfiles.subscriptionModelKey : ChatGPTRoute.siwcModelKey
            let effortKey = name == "legacy" ? ProviderProfiles.subscriptionEffortKey : ChatGPTRoute.siwcEffortKey
            try KeychainHelper.saveBatch([modelKey: remembered, effortKey: "medium", KeychainHelper.openAICompatibleModelKey: running,
                                          KeychainHelper.openAICompatibleReasoningEffortKey: "high"])
        } else {
            for (model, activate) in [(running, true), (remembered, false)] {
                let section: Object = ["profile": id, "activate": activate, "model": model, "effort": activate ? "high" : "medium"]
                let answer = API.setupAPI("apply", ["provider": section])
                log.check("RP42 generic \(name) save activate=\(activate)", answer?["ok"] as? Bool == true)
            }
        }
        let before = try KeychainHelper.strictSnapshot()
        let full = API.setupAPI("status") ?? [:]
        let picker = full["route_picker"] as? Object ?? [:]
        let current = row(picker, id)
        let profile = ordinary(full, id)
        let context = await OpenRouterService().executionContext(modelOverride: nil, providerOverride: nil,
                                                                 reasoningEffortOverride: nil, textOnlyOverride: nil, lane: .main)
        log.check("RP43 \(name) exposes both differences, matching the runtime and ordinary profile respectively",
                  picker["active"] as? String == id && context.model == running && context.reasoningEffort == "high"
                  && current["model"] as? String == running && current["effort"] as? String == "high"
                  && current["profile_model"] as? String == remembered && profile["model"] as? String == remembered
                  && current["profile_effort"] as? String == "medium" && profile["effort"] as? String == "medium")
        let answer = API.setupAPI("apply", request("rp-diverge-\(name)", id, running, "low", from: picker))
        var expected = before
        expected[KeychainHelper.openAICompatibleReasoningEffortKey] = "low"
        let readBack = status()
        log.check("RP44 \(name) only the running effort changes, including when its protocol differs from the profile",
                  answer?["ok"] as? Bool == true && (try? KeychainHelper.strictSnapshot()) == expected
                  && row(readBack, id)["model"] as? String == running && row(readBack, id)["effort"] as? String == "low")
        let stale = request("rp-stale-runtime-\(name)", id, running, "high", from: readBack)
        let waiting = try await prepare(stale)
        try KeychainHelper.save(key: KeychainHelper.openAICompatibleModelKey, value: remembered)
        let changed = status()
        let bytes = try Data(contentsOf: HostStoredState.settingsFile)
        let refused = await OfflineOwner.writer.commit(waiting)
        log.check("RP45 \(name) external change at readback is visible and invalidates fresh and prepared submissions",
                  row(changed, id)["model"] as? String == remembered && row(changed, id)["profile_model"] == nil
                  && row(changed, id)["profile_effort"] as? String == "medium" && refused.code == "conflict"
                  && API.code(API.setupAPI("apply", request("rp-stale-new-\(name)", id, running, "high", from: readBack))) == "stale"
                  && (try? Data(contentsOf: HostStoredState.settingsFile)) == bytes)
        try KeychainHelper.saveBatch([KeychainHelper.openAICompatibleModelKey: running,
                                      KeychainHelper.openAICompatibleReasoningEffortKey: "medium"])
        let sameLevel = row(status(), id)
        log.check("RP46 \(name) independent optional fields", sameLevel["profile_model"] as? String == remembered
                  && sameLevel["profile_effort"] == nil)
        let select = API.setupAPI("apply", request("rp-saved-\(name)", id, remembered, "high", from: status()))
        let used = status()
        log.check("RP47 \(name) remembered model can still be selected explicitly",
                  select?["ok"] as? Bool == true && row(used, id)["model"] as? String == remembered
                  && row(used, id)["effort"] as? String == "high" && row(used, id)["profile_model"] == nil)
    }

    static func olderOwner(_ log: HostCheckLog, _ change: PreparedChange) async {
        let old = OwnerSocket.transportForTesting
        defer { OwnerSocket.transportForTesting = old }
        var sent: [String] = []
        OwnerSocket.transportForTesting = { request in
            let verb = request["type"] as? String ?? ""
            sent.append(verb)
            if ["settings_commit", "settings_commit_caller"].contains(verb) { return ["state": "applied"] }
            throw OwnerSocket.Failure.nack("unknown request type \(verb)")
        }
        let reply = await SettingsClient.forward(change)
        let unknown = API.setupAPI("result", ["request_id": change.id])
        log.check("RP48 pre-selector owner refuses \(change.id) before admission without a downgrade",
                  sent == ["settings_commit_route_picker_v1"] && reply.code == "owner_protocol_unsupported"
                  && unknown?["state"] as? String == "unknown" && unknown?["in_flight"] == nil)
    }

    static func forwardedApply(_ body: Object) async throws -> Object? {
        let lease = try InstanceLease.acquire(label: "selector owner fixture").get()
        defer { lease.release() }
        return await Task.detached { HostContractProviderOps.setupAPI("apply", body) }.value
    }

    static func forwarded(_ log: HostCheckLog, _ name: String, _ writer: SettingsWriter, _ host: FakeSettingsOwner,
                          _ store: SIWCStore, _ client: String, _ login: SubscriptionAuthStore) async throws {
        let official = name == "official"
        let file = HostStoredState.settingsFile
        try ProviderProfiles.activate(.openai)
        let before = try Data(contentsOf: file)
        let body = request("rp-socket-\(name)", "chatgpt", target, "low", from: status())
        let change = try await prepare(body)
        await olderOwner(log, change)
        let raw = try JSONSerialization.jsonObject(with: change.encoded())
        let nack = await HostContractSocket.ask(["type": "settings_commit_caller", "change": raw], reply: "nack")
        log.check("RP49 current owner also refuses the wrong verb for \(name)",
                  nack?["error"] as? String == "malformed settings change" && (try? Data(contentsOf: file)) == before)
        host.busy = true
        let staged = try await forwardedApply(body)
        let replay = await SettingsClient.forward(change)
        let ticket = staged?["ticket"] as? String
        let queued = try SettingsPendingStore.read().slots["ai"]?.staged
        log.check("RP50 real setup-api through lease, sender, socket and writer stages \(name) exactly once",
                  staged?["state"] as? String == "pending" && ticket != nil && queued?.ticket == ticket
                  && queued?.change.validRoutePickerChange == true && (queued?.change.siwc != nil) == official
                  && replay.duplicate && replay.ticket == ticket && (try? Data(contentsOf: file)) == before)

        guard let state = try login.read() else { throw SettingsCommitError.refused("missing login") }
        let tokens = try Data(contentsOf: store.tokenFile)
        if official {
            try SIWCSelftest.rewriteBound(store, client) { record in
                record.staged = SIWCStagedReplacement(replacementId: UUID().uuidString, tokens: SIWCSelftest.tokens("new"),
                    identity: record.identity!, hostFingerprint: String(repeating: "a", count: 64), generationToBe: UUID().uuidString)
            }
        } else {
            var other = state
            other.credential?.account = "different-account"
            try login.write(other)
        }
        host.busy = false
        let refused = await writer.applyStaged(category: "ai")
        let result = API.setupAPI("result", ["request_id": change.id])
        log.check("RP51 deferred \(name) replacement at unchanged generation cannot take over or switch routes",
                  refused?.code == "conflict" && result?["state"] as? String == "refused" && result?["in_flight"] == nil
                  && (try? Data(contentsOf: file)) == before)
        if official {
            _ = try PrivateStorage.writeAtomically(tokens, to: store.tokenFile, mode: 0o600)
            SIWCPlanState.mutate(store) { plan in
                plan.entries[SIWCEndpoint.registrationFingerprint(clientId: client)] = SIWCPlanEntry(state: .notAvailable)
            }
        } else { try login.write(state) }

        let fresh = try await prepare(request("rp-lock-\(name)", "chatgpt", target, "low", from: status()))
        host.busy = true
        let waiting = await SettingsClient.forward(fresh)
        host.busy = false
        let lock = official ? store.lockFile : login.lockFile
        let fm = FileManager.default
        let backup = lock.appendingPathExtension("saved")
        try fm.moveItem(at: lock, to: backup)
        try fm.createDirectory(at: lock, withIntermediateDirectories: false)
        let blocked = await writer.applyStaged(category: "ai")
        try fm.removeItem(at: lock)
        try fm.moveItem(at: backup, to: lock)
        let held = try SettingsPendingStore.read().slots["ai"]?.staged
        log.check("RP52 unavailable \(name) lock restages the same ticket without updating plan or settings",
                  waiting.state == .pending && blocked == nil && held?.ticket == waiting.ticket
                  && (try? Data(contentsOf: file)) == before
                  && (!official || SIWCPlanState.entry(store, clientId: client)?.retryAllowed == nil))
        let applied = await writer.applyStaged(category: "ai")
        let saved = try KeychainHelper.strictSnapshot()
        let slot = saved[KeychainHelper.openAICompatibleApiKeyKey]
        log.check("RP53 \(name) same ticket commits after lock recovery with the selected login only",
                  applied?.state == .applied && saved[KeychainHelper.openAICompatibleModelKey] == target
                  && saved[KeychainHelper.openAICompatibleReasoningEffortKey] == "low"
                  && (official ? slot == nil && saved[ChatGPTRoute.routeKey] == "siwc" : slot == state.generation && saved[ChatGPTRoute.routeKey] == nil)
                  && (!official || SIWCPlanState.entry(store, clientId: client)?.retryAllowed == true))
        if official { _ = try await store.beginPending(owner: nil) }
        else {
            var pending = state
            pending.startPending(UUID().uuidString)
            try login.write(pending)
        }
        let unavailable = API.setupAPI("status") ?? [:]
        let picker = unavailable["route_picker"] as? Object ?? [:]
        let authFile = official ? store.tokenFile : login.file
        let auth = try Data(contentsOf: authFile)
        let hop = API.setupAPI("apply", request("rp-alternative-\(name)", "openai", "lab-api-model", "default", from: picker))
        log.check("RP54 \(name) login pending omits only the picker active row and permits a healthy explicit switch",
                  (unavailable["providers"] as? Object)?["active"] as? String == "chatgpt"
                  && ordinary(unavailable, "chatgpt")["configured"] as? Bool == true
                  && picker["active"] == nil && row(picker, "chatgpt").isEmpty && hop?["ok"] as? Bool == true
                  && status()["active"] as? String == "openai" && (try? Data(contentsOf: authFile)) == auth)
        if official { _ = try PrivateStorage.writeAtomically(tokens, to: store.tokenFile, mode: 0o600) }
        else { try login.write(state) }
    }

    static func competition(_ log: HostCheckLog, _ writer: SettingsWriter, _ host: FakeSettingsOwner) async throws {
        let picker = status()
        let busy = try await prepare(request("rp-race-busy", "chatgpt", target, "high", from: picker))
        let idle = try await prepare(request("rp-race-idle", "chatgpt", target, "low", from: picker))
        let other: Object = ["provider": ["profile": "openai", "model": "other", "activate": true] as Object]
        let (ordinary, _) = await SettingsCapture.prepare(origin: "setup-api", label: "AI model", acceptPending: true) {
            await SetupAPICore.apply(other, ownsLease: true)
        }
        guard let ordinary else { throw SettingsCommitError.refused("competing change") }
        let bytes = try Data(contentsOf: HostStoredState.settingsFile)
        host.busy = true
        let first = await writer.commit(ordinary)
        let prep = API.setupAPI("apply", request("rp-race-prep", "chatgpt", target, "high", from: picker))
        let second = await SettingsClient.forward(busy)
        let direct = try? SettingsWriter.stage(busy)
        host.busy = false
        let third = await SettingsClient.forward(idle)
        let replay = await SettingsClient.forward(busy)
        let kept = try SettingsPendingStore.read().slots["ai"]?.staged
        let wrong = API.setupAPI("cancel", ["ticket": busy.id])
        let cancelled = API.setupAPI("cancel", ["ticket": first.ticket ?? ""])
        log.check("RP55 a competing ordinary ticket survives preparation, busy, final stage and idle races",
                  first.state == .pending && API.code(prep) == "conflict" && second.code == "conflict" && direct == nil
                  && third.code == "conflict" && replay.duplicate && replay.state == .refused && kept?.ticket == first.ticket
                  && kept?.change.id == ordinary.id && API.code(wrong) == "not_found" && cancelled?["state"] as? String == "cancelled"
                  && (try? Data(contentsOf: HostStoredState.settingsFile)) == bytes)
    }

    static func results(_ log: HostCheckLog, _ writer: SettingsWriter, _ host: FakeSettingsOwner) async throws {
        let previous = SettingsCallerRequests.afterAdmitForTesting
        defer { SettingsCallerRequests.afterAdmitForTesting = previous }
        for state in ["pending", "refused", "applied"] {
            let body = request("rp-admitted-\(state)", "chatgpt", target, "medium", from: status())
            let change = try await prepare(body)
            host.busy = state == "pending"
            host.admission = state == "refused" ? "test admission closed" : nil
            var observed = false
            SettingsCallerRequests.afterAdmitForTesting = {
                let held = HostContractProviderOps.setupAPI("result", ["request_id": change.id])
                let retry = HostContractProviderOps.setupAPI("apply", body)
                observed = held?["state"] as? String == "uncertain" && held?["in_flight"] as? Bool == true
                    && retry?["duplicate"] as? Bool == true && retry?["state"] as? String == "uncertain"
                    && retry?["in_flight"] == nil
            }
            let answer = await SettingsClient.forward(change)
            SettingsCallerRequests.afterAdmitForTesting = previous
            log.check("RP56 held admission before \(state) is uncertain and in flight on result only", observed)
            let result = API.setupAPI("result", ["request_id": change.id])
            log.check("RP57 held admission settles as \(state) without in_flight",
                      answer.state.rawValue == state && result?["state"] as? String == state && result?["in_flight"] == nil)
            if let ticket = answer.ticket { _ = try SettingsWriter.cancelStaged(ticket: ticket) }
        }
        let unknown = try await prepare(request("rp-terminal-uncertain", "openai", "lab-api-model", "default", from: status()))
        let admitted = SettingsCallerRequests.admit(unknown)
        SettingsCallerRequests.record(unknown, .init(state: .uncertain, message: "recorded uncertainty"))
        let terminal = API.setupAPI("result", ["request_id": unknown.id])
        log.check("RP58 recorded terminal uncertainty is explicit",
                  admitted == nil && terminal?["state"] as? String == "uncertain" && terminal?["in_flight"] as? Bool == false
                  && terminal?["message"] as? String == "recorded uncertainty")
    }

    static func scopes(_ log: HostCheckLog, _ official: Store, _ legacy: Store, _ login: SubscriptionAuthStore) async throws {
        let name = "picker-extra"
        let extra = try ProfileProvisioning.beginAdd(name: name, displayName: "Picker Lab",
                                                     homeFolder: StoragePaths.dataRoot.appendingPathComponent("picker-home"))
        try extra.activate(autostart: false)
        let root = AssistantProfile.extraConfigRoot(name)
        let file = root.appendingPathComponent("secrets.json")
        let env = [AssistantProfile.experimentalKey: "1", AssistantProfile.environmentKey: name]
        let own = SubscriptionAuthStore(directory: root)
        guard var separate = try login.read() else { throw SettingsCommitError.refused("missing login") }
        separate.generation = UUID().uuidString
        separate.credential?.account = "own-lab"
        try own.write(separate)
        let ownOfficial = SIWCStore(directory: root)
        let client = "oaiappPickerOwn"
        let paths = SIWCSelftest.hostPaths(AssistantProfile.extraDataRoot(name), stores: [root])
        let signIn = try await SIWCSelftest.signIn(ownOfficial, paths, clientId: client, new: true, tokens: SIWCSelftest.tokens("own"))
        guard case .saved(_, let generation) = signIn else { throw SettingsCommitError.refused("missing own sign-in") }
        _ = try await ownOfficial.activate(.init(clientId: client, generation: generation, replacementId: nil))
        let defaultBytes = try Data(contentsOf: HostStoredState.settingsFile)
        for route in ["legacy", "official"] {
            for scope in ["shared", "own"] {
                var fixture = route == "official" ? official : legacy
                fixture[SubscriptionSharing.scopeKey] = scope
                if scope == "own", route == "official" {
                    let choice = SIWCSelection.Choice(clientId: client, sub: "user-sub-A", generation: generation,
                                                      model: target, effort: "high", textOnly: false)
                    for (key, value) in SIWCSelection.activationDelta(choice) { fixture[key] = value }
                } else if scope == "own" {
                    fixture[ProviderProfiles.subscriptionGenerationKey] = separate.generation
                    fixture[KeychainHelper.openAICompatibleApiKeyKey] = separate.generation
                    fixture[SubscriptionSharing.accountFingerprintKey] = SubscriptionSharing.fingerprint("own-lab")
                }
                _ = try PrivateStorage.writeAtomically(try JSONEncoder().encode(fixture), to: file, mode: 0o600)
                let full = API.setupAPI("status", environment: env)
                let picker = full?["route_picker"] as? Object ?? [:]
                let body = request("rp-extra-\(route)-\(scope)", "chatgpt", target, "medium", from: picker)
                let reply = API.setupAPI("apply", body, environment: env)
                let saved = try JSONDecoder().decode(Store.self, from: Data(contentsOf: file))
                let binding = route == "official" ? ChatGPTRoute.siwcIdentityKey : ProviderProfiles.subscriptionGenerationKey
                log.check("RP59 extra assistant \(scope) \(route) selects only its bound account",
                          picker["active"] as? String == "chatgpt" && reply?["ok"] as? Bool == true
                          && saved[binding] != nil && saved[binding] == fixture[binding]
                          && saved[KeychainHelper.openAICompatibleReasoningEffortKey] == "medium"
                          && (try? Data(contentsOf: HostStoredState.settingsFile)) == defaultBytes)
            }
        }
        try await offers(log, official, login, file, env)
    }

    /// An additional assistant on another provider, while this computer is
    /// signed in: it never chose ChatGPT, or only the old one that is gone.
    static func offers(_ log: HostCheckLog, _ official: Store, _ login: SubscriptionAuthStore,
                       _ file: URL, _ env: [String: String]) async throws {
        let shared = SIWCStore.resolved()
        guard let active = try shared.readRegistrations()?.active, let sub = try shared.readRegistrations()?.registration(active)?.sub,
              let record = try shared.readTokens()?.record(active) else { throw SettingsCommitError.refused("missing shared sign-in") }
        let auth = [shared.tokenFile, shared.registrationsFile, login.file, HostStoredState.settingsFile]
        let before = try auth.map { try Data(contentsOf: $0) }
        func untouched() -> Bool { zip(auth, before).allSatisfy { (try? Data(contentsOf: $0.0)) == $0.1 } }
        func write(_ values: Store) throws { _ = try PrivateStorage.writeAtomically(try JSONEncoder().encode(values), to: file, mode: 0o600) }
        func read() throws -> Store { try JSONDecoder().decode(Store.self, from: Data(contentsOf: file)) }
        func list() -> Object { API.setupAPI("status", environment: env)?["route_picker"] as? Object ?? [:] }
        func chatgpt(_ picker: Object) -> [Object] { rows(picker).filter { $0["id"] as? String == "chatgpt" } }

        let chosen = Set(SIWCSelection.selectionKeys + SIWCSelection.legacySelectionKeys + [SubscriptionSharing.scopeKey])
        var fresh = official.filter { !chosen.contains($0.key) }
        fresh[ProviderProfiles.activeProfileKey] = "openrouter"
        fresh[KeychainHelper.llmProviderKey] = LLMProvider.openRouter.rawValue
        fresh[KeychainHelper.openAICompatibleApiKeyKey] = nil
        fresh[KeychainHelper.openAICompatibleBaseURLKey] = nil
        var older = fresh
        older[KeychainHelper.openAICompatibleApiKeyKey] = UUID().uuidString
        older[KeychainHelper.openAICompatibleBaseURLKey] = SubscriptionEndpoint.inference
        older[ProviderProfiles.subscriptionModelKey] = retired
        older[ProviderProfiles.subscriptionGenerationKey] = older[KeychainHelper.openAICompatibleApiKeyKey]
        var offered: Object = [:]
        for (name, values) in [("fresh", fresh), ("older", older)] {
            try write(values)
            let bytes = try Data(contentsOf: file)
            offered = list()
            log.check("RP96 \(name) additional assistant sees the shared ChatGPT account once, nothing is saved by looking",
                      chatgpt(offered).count == 1 && row(offered, "chatgpt")["model"] as? String == target
                      && row(offered, "chatgpt")["effort"] as? String == "high" && offered["active"] as? String == "openrouter"
                      && !row(offered, "openai").isEmpty && !row(offered, "opencode").isEmpty
                      && (try? Data(contentsOf: file)) == bytes && untouched())
            let other = API.setupAPI("apply", request("rp-offer-other-\(name)", "openai", "lab-api-model", "default", from: offered), environment: env)
            let elsewhere = try read()
            log.check("RP97 \(name) choosing another provider writes no ChatGPT choice",
                      other?["ok"] as? Bool == true && elsewhere[ProviderProfiles.activeProfileKey] == "openai"
                      && SIWCSelection.selectionKeys.allSatisfy { elsewhere[$0] == nil } && untouched())
            try write(values)
            let reply = API.setupAPI("apply", request("rp-offer-use-\(name)", "chatgpt", target, "medium", from: list()), environment: env)
            let saved = try read()
            // A key that equals the first assistant's is kept only there.
            let keys = try ProviderAccounts.extra(saved, main: KeychainHelper.strictSnapshot()).store
            let expected = SIWCSelection.activationDelta(.init(clientId: active, sub: sub, generation: record.generation,
                                                               model: target, effort: "medium", textOnly: false))
            log.check("RP98 \(name) choosing it saves what a sign-in would, with no new sign-in and no change for the others",
                      reply?["ok"] as? Bool == true && expected.allSatisfy { saved[$0.key] == $0.value }
                      && [ProviderProfiles.opencodeApiKeyKey, ProviderProfiles.openaiApiKeyKey, KeychainHelper.openRouterApiKeyKey]
                          .allSatisfy { keys[$0] != nil && keys[$0] == values[$0] } && untouched())
            let now = list()
            log.check("RP99 \(name) afterwards ChatGPT is in use and still there once",
                      now["active"] as? String == "chatgpt" && chatgpt(now).count == 1)
        }

        var own = fresh
        own[SubscriptionSharing.scopeKey] = "own"
        for (name, values) in [("own", own), ("ended", fresh)] {
            try write(values)
            if name == "ended" { try SIWCSelftest.rewriteBound(shared, active) { $0.requiresLogin = true } }
            let bytes = try Data(contentsOf: file)
            let picker = list()
            let late = API.setupAPI("apply", request("rp-offer-late-\(name)", "chatgpt", target, "medium", from: offered), environment: env)
            log.check("RP100 \(name) no shared ChatGPT account to offer, and an earlier list is refused",
                      chatgpt(picker).isEmpty && !row(picker, "openrouter").isEmpty && API.code(late) == "stale"
                      && (try? Data(contentsOf: file)) == bytes)
            _ = try PrivateStorage.writeAtomically(before[0], to: shared.tokenFile, mode: 0o600)
        }

        let settings = try KeychainHelper.strictSnapshot()
        try install(fresh)
        log.check("RP101 the first assistant chooses ChatGPT by signing in, not from this list", chatgpt(status()).isEmpty)
        try install(settings)
    }
}
