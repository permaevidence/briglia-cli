import Foundation

/// Synthetic stores only. The child answers yes/no, never with a bearer,
/// a store dump, or a request. No provider connection is made.
private enum AccountFixture {
    static let id = "srv-00000001"
    static let base = "https://a.example.invalid/v1"
    static let router = KeychainHelper.openRouterApiKeyKey
    static let cap = KeychainHelper.openRouterToolSpendLimitDailyUSDKey
    static let slot = KeychainHelper.openAICompatibleApiKeyKey

    static func settings(_ name: String, payer: String, effort: String) throws -> [String: String] {
        var pins = OpenRouterPinMap.Map.fresh(iid: name)
        pins.models["vendor/model"] = .init(hosts: [name], by: .user, at: "2026-01-01")
        var store = [
            KeychainHelper.assistantNameKey: name,
            router: "router-" + payer, KeychainHelper.openRouterModelKey: "vendor/model",
            ProviderProfiles.openaiApiKeyKey: "api-" + payer, ProviderProfiles.openaiModelKey: "api-model",
            ProviderProfiles.opencodeApiKeyKey: "unrelated", ProviderProfiles.opencodeModelKey: "other-model",
            OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(pins), cap: name == "main" ? "10" : "2",
            KeychainHelper.userNameKey: "local-user"
        ]
        let server = ProviderServers.Server(id: id, name: "One", baseURL: base, apiKey: "server-" + payer,
                                            model: name == "work" ? "prior-work" : "model-" + name, effort: effort, textOnly: false,
                                            wireProtocol: nil, nativeToolMedia: nil)
        store[ProviderServers.listKey] = ProviderServers.encode([server])
        _ = try ProviderServers.use(id, in: &store)
        return store
    }
}

extension SharedLoginProbeCommand {
    /// The way of the iPhone and the menu, through the settings writer.
    @MainActor private static func saveRouter(_ value: String) async throws -> SettingsCommitResult {
        let host = OfflineAgentEditHost()
        let result = await SettingsWriter(host: host).commit(try routerChange(value), policy: .immediate)
        withExtendedLifetime(host) {}
        return result
    }

    private static func routerChange(_ value: String) throws -> PreparedChange {
        let raw = try ProviderAccounts.read(StoragePaths.configRoot)
        var edited = raw
        edited[AccountFixture.router] = value
        return try SettingsAgentEdit.change(SettingsAgentEdit.delta(from: raw, to: edited), label: "test")
    }

    /// A change has waited until Briglia finished its task. Just then
    /// another assistant has its own file in hand (`reader`).
    @MainActor private static func waitingChange(_ task: String, _ reader: ProfileFileLock) async throws -> Bool {
        typealias Store = SettingsPendingStore
        let router = AccountFixture.router
        guard let before = KeychainHelper.load(key: router) else { return false }
        let host = OfflineAgentEditHost()
        defer { withExtendedLifetime(host) {} }
        let writer = SettingsWriter(host: host)
        SettingsSupersede.install()
        defer { SettingsSupersede.uninstall() }
        switch task {
        case "waits":
            // A second change waits too. It ends once the key is really saved.
            var mail = PreparedChange(origin: "test", label: "mail", epoch: try ReplacementEpoch.read())
            mail.category = "email"
            mail.writes[KeychainHelper.agentMailInboxAddressKey] = "a@example.invalid"
            mail.expected[router] = SettingsDigest.of(before)
            let other = try SettingsWriter.stage(mail)
            let ticket = try SettingsWriter.stage(try routerChange("router-waits"))
            var kept = true
            Store.afterWriteForTesting = { (doc: Store.Document) in
                let slot = doc.slots["ai"]
                if slot?.staged?.ticket != ticket && slot?.active?.ticket != ticket { kept = false }
            }
            defer { Store.afterWriteForTesting = nil }
            let held = await writer.applyStaged(category: "ai")
            Store.afterWriteForTesting = nil
            let waiting = try Store.read()
            guard held == nil, kept, waiting.slots["ai"]?.staged?.ticket == ticket, waiting.slots["ai"]?.active == nil,
                  waiting.attempts.isEmpty, waiting.lastResults.isEmpty, waiting.slots["email"]?.staged?.ticket == other,
                  KeychainHelper.load(key: router) == before else { return false }
            reader.release()
            let saved = await writer.applyStaged(category: "ai")
            let done = try Store.read()
            guard saved?.state == .applied, KeychainHelper.load(key: router) == "router-waits",
                  done.slots.isEmpty, done.attempts.isEmpty,
                  done.lastResults.last(where: { $0.ticket == ticket })?.state == "applied",
                  done.lastResults.last(where: { $0.ticket == other })?.state == "dropped" else { return false }
        case "keeps-trying":
            SettingsWriter.heldUpTries = 2
            SettingsWriter.heldUpPause = 3600
            let ticket = try SettingsWriter.stage(try routerChange("router-hangs"))
            func waits() throws -> Bool {
                let doc = try Store.read()
                return doc.slots["ai"]?.staged?.ticket == ticket && doc.attempts.isEmpty && doc.lastResults.isEmpty
                    && KeychainHelper.load(key: router) == before
            }
            func told(_ lang: String, _ words: String) -> Bool {
                MenuSettings.pendingLines(lang: lang).contains { $0.contains(words) }
            }
            let english = "another assistant was using its settings", italian = "un altro assistente stava usando le sue impostazioni"
            guard !told("en", english), !told("it", italian) else { return false }
            for _ in 0..<2 {
                let tried = await writer.applyStaged(category: "ai")
                guard tried == nil, try waits(), told("en", english), told("it", italian) else { return false }
            }
            // From now on not every time: this one doesn't even begin.
            var writes = 0
            Store.afterWriteForTesting = { (_: Store.Document) in writes += 1 }
            defer { Store.afterWriteForTesting = nil }
            let skipped = await writer.applyStaged(category: "ai")
            guard skipped == nil, writes == 0, try waits() else { return false }
            // But it is never given up.
            SettingsWriter.heldUpPause = 0
            let later = await writer.applyStaged(category: "ai")
            guard later == nil, writes > 0, try waits() else { return false }
            // A newer change doesn't inherit the pause.
            SettingsWriter.heldUpPause = 3600
            _ = try SettingsWriter.stage(try routerChange("router-later"))
            reader.release()
            let saved = await writer.applyStaged(category: "ai")
            guard saved?.state == .applied, KeychainHelper.load(key: router) == "router-later" else { return false }
        case "signed-out":
            // The login is written before the settings, and only once.
            let auth = SubscriptionAuthStore()
            try auth.write(SubscriptionAuthState(generation: UUID().uuidString))
            defer { try? FileManager.default.removeItem(at: auth.file) }
            let generation = UUID().uuidString
            var change = try routerChange("router-signed-out")
            change.subscription = SettingsSubscriptionOp(kind: .logout, store: auth.directory.path, projectedGeneration: generation)
            _ = try SettingsWriter.stage(change)
            let half = await writer.applyStaged(category: "ai")
            reader.release()
            let again = await writer.applyStaged(category: "ai")
            let ended = try Store.read()
            guard half?.state == .partial, again == nil, ended.slots.isEmpty, ended.attempts.isEmpty,
                  ended.lastResults.last?.state == "partial", try auth.read()?.generation == generation,
                  KeychainHelper.load(key: router) == before else { return false }
        default: return false
        }
        // Leave everything as the next checks expect it.
        try Store.remove()
        return try await saveRouter(before).state == .applied
    }

    static func providerAccountsProbe(_ task: String) async throws -> Bool {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        let root = executable.deletingLastPathComponent()
        guard executable.lastPathComponent == ProfileHarness.exeName,
              root.lastPathComponent.hasPrefix("briglia-pst-"),
              StoragePaths.configRoot.path.hasPrefix(root.path + "/"),
              StoragePaths.dataRoot.path.hasPrefix(root.path + "/"),
              ProviderAccounts.mainRoot.path.hasPrefix(root.path + "/") else { return false }
        let router = AccountFixture.router
        let slot = AccountFixture.slot
        let service = OpenRouterService()
        await service.configure(apiKey: "stale")
        switch task {
        case "solo":
            return !ProviderAccounts.enabled && KeychainHelper.load(key: router) == "router-old"
                && KeychainHelper.secretStorePath == MachinePaths.defaultConfigRoot().appendingPathComponent("secrets.json").path
        case "fresh":
            try await AssistantControl.create(.init(profile: "fresh", displayName: "Fresh",
                homeFolder: LandingZone.defaultExtraHome("fresh")))
            return true
        case "install":
            let baseline = try AccountFixture.settings("main", payer: "old", effort: "high")
            try KeychainHelper.transaction { $0.merge(baseline) { _, value in value } }
            return true
        case "unselected":
            let stored = try KeychainHelper.strictSnapshot()
            return !ProviderReadiness.isReady(stored) && stored[ProviderProfiles.activeProfileKey] == nil
                && stored[router] == "router-old" && stored[slot] == nil && stored[AccountFixture.cap] == nil
        case "choose":
            try ProviderServers.use(AccountFixture.id)
            return KeychainHelper.load(key: slot) == "server-old"
        case "platform":
            try KeychainHelper.save(key: ProviderProfiles.openaiModelKey, value: "private-choice")
            try ProviderProfiles.activate(.openai)
            return KeychainHelper.load(key: slot) == "api-old"
        case "platform-rotated":
            let stored = try KeychainHelper.strictSnapshot()
            return stored[slot] == "api-new" && stored[KeychainHelper.openAICompatibleModelKey] == "private-choice"
                && stored[ProviderProfiles.opencodeApiKeyKey] == "unrelated" && stored[router] == "router-new"
                && ProviderServers.list(stored)?.first?.apiKey == "server-new"
        case "interrupt", "rotate":
            guard KeychainHelper.load(key: router) == "router-old" else { return false }
            if task == "interrupt" {
                PrivateStorage.failPostRenameBarrierForTesting = { $0.hasSuffix("/work/secrets.json") }
            }
            defer { PrivateStorage.failPostRenameBarrierForTesting = nil }
            do {
                try KeychainHelper.withStoreLock { holding in
                    try holding.mutateHolding([router: "router-new", ProviderProfiles.openaiApiKeyKey: "api-new",
                                               ProviderProfiles.customApiKeyKey: "server-new"])
                }
                return task == "rotate" && KeychainHelper.load(key: router) == "router-new"
            } catch { return task == "interrupt" && KeychainHelper.load(key: router) == "router-old" }
        case "model":
            try ProviderServers.save(.init(id: AccountFixture.id, name: "One", baseURL: AccountFixture.base,
                apiKey: nil, model: "model-work", effort: "low", textOnly: false))
            return ProviderServers.activeServer()?.effort == "low"
        case "redirect":
            // The assistant's own edit of its settings file. Every other way
            // of saving has the key typed for the new address.
            let raw = try ProviderAccounts.read(StoragePaths.configRoot)
            var edited = raw
            edited[ProviderProfiles.customBaseURLKey] = "https://b.example.invalid/v1"
            let result = await SettingsAgentEdit.commit(originalText: try ProviderAccounts.encoded(raw),
                                                        updatedText: try ProviderAccounts.encoded(edited))
            return result == .refused(ProviderAccounts.endpointChange) && KeychainHelper.load(key: slot) == "server-new"
        case "stale":
            var original = try ProviderAccounts.read(StoragePaths.configRoot)
            original[router] = "router-new"
            var edited = original
            edited[router] = "stale-overwrite"
            let result = await SettingsAgentEdit.commit(originalText: try ProviderAccounts.encoded(original),
                                                        updatedText: try ProviderAccounts.encoded(edited))
            guard case .refused = result else { return false }
            return KeychainHelper.load(key: router) == "router-next"
        case "manual":
            let raw = try ProviderAccounts.read(StoragePaths.configRoot)
            var edited = raw
            edited[router] = "router-next"
            let result = await SettingsAgentEdit.commit(originalText: try ProviderAccounts.encoded(raw),
                                                        updatedText: try ProviderAccounts.encoded(edited))
            guard case .applied = result else { return false }
            return KeychainHelper.load(key: router) == "router-next"
        case "router":
            try ProviderProfiles.activate(.openrouter)
            let context = await service.executionContext(modelOverride: nil, providerOverride: nil,
                reasoningEffortOverride: nil, textOnlyOverride: nil, lane: .main)
            return context.provider == .openRouter && context.affinityKey == "router-next"
                && context.authorization == "Bearer router-next" && context.model == "vendor/model"
        case "remove":
            try ProviderProfiles.activate(.openrouter)
            try ProviderServers.remove(AccountFixture.id)
            return true
        case "gone":
            let store = KeychainHelper.loadSnapshot()
            return !ProviderReadiness.isReady(store) && store[slot] == nil
                && ProviderServers.activeServer(store) == nil && store[ProviderProfiles.customApiKeyKey] == nil
        case "broken":
            guard (try? KeychainHelper.strictSnapshot()) == nil, !ProviderReadiness.isReady(KeychainHelper.loadSnapshot()),
                  KeychainHelper.load(key: router) == nil, HostStoredState.settings().value == nil else { return false }
            do { try KeychainHelper.save(key: KeychainHelper.userNameKey, value: "lost"); return false }
            catch { return true }
        case "waits", "keeps-trying", "signed-out":
            let file = AssistantProfile.extraConfigRoot("fresh").appendingPathComponent("secrets.lock")
            guard case .acquired(let reader) = ProfileFileLock.take(file, shared: true) else { return false }
            defer { reader.release() }
            return try await waitingChange(task, reader)
        case "looked-up", "hangs":
            // Another assistant has its own file in hand: for an instant,
            // to look something up, or for good because it hangs.
            let file = AssistantProfile.extraConfigRoot("fresh").appendingPathComponent("secrets.lock")
            guard case .acquired(let reader) = ProfileFileLock.take(file, shared: true) else { return false }
            defer { reader.release() }
            guard task == "looked-up" else {
                let result = try await saveRouter("router-hangs")
                let told = await PhoneSignIn.writerCode(result, validity: PhoneRequestValidity())
                return result.state == .error && told == "busy" && KeychainHelper.load(key: router) == "router-new"
            }
            // The same lock again, given back by another thread.
            let fd = dup(reader.fd)
            guard fd >= 0 else { return false }
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.5)
                flock(fd, LOCK_UN)
                close(fd)
            }
            let saved = try await saveRouter("router-looked-up")
            guard saved.state == .applied, KeychainHelper.load(key: router) == "router-looked-up" else { return false }
            return try await saveRouter("router-new").state == .applied
        case "busy":
            return try KeychainHelper.tryTransaction { $0[router] = "must-not-land" } == .busy
        case "work", "other", "fresh-check", "main":
            let privateAccount = task == "other"
            let payer = privateAccount ? "private" : "new"
            let name = task == "fresh-check" ? "main" : task
            let effort = name == "work" ? "low" : name == "other" ? "medium" : "high"
            let view = try ProviderAccounts.view()
            let store = try KeychainHelper.strictSnapshot()
            let context = await service.executionContext(modelOverride: nil, providerOverride: nil,
                reasoningEffortOverride: nil, textOnlyOverride: nil, lane: .main)
            if task != "main" {
                let scope: ProviderAccounts.Scope = privateAccount ? .privateOverride : .shared
                guard view.scope(for: .openrouter) == scope, view.scope(for: .custom) == scope,
                      view.scope(for: .opencode) == .shared else { return false }
            }
            guard store[router] == "router-" + payer, store[ProviderProfiles.openaiApiKeyKey] == "api-" + payer,
                  store[ProviderProfiles.opencodeApiKeyKey] == "unrelated",
                  store[slot] == "server-" + payer, context.affinityKey == "server-" + payer,
                  context.endpoint == AccountFixture.base + "/chat/completions",
                  context.model == "model-" + name, context.reasoningEffort == effort else { return false }
            let cap: String? = task == "fresh-check" ? nil : name == "main" ? "10" : "2"
            return HostStoredState.settings().value?[slot] == store[slot]
                && ProviderServers.activeServer(store)?.effort == effort
                && OpenRouterPinMap.state(store).map?.models["vendor/model"]?.hosts == [name]
                && store[AccountFixture.cap] == cap
        default: return false
        }
    }
}

extension ProfileHarness {
    func freshProviderAccountsSection() throws {
        func probe(_ name: String?, _ task: String) -> Bool {
            sharedProbe(name, "provider-accounts", task)["ok"] as? Bool == true
        }
        let file = machineStoreDir.appendingPathComponent("secrets.json")
        check("first extra establishes an absent, unconfigured main store",
              !FileManager.default.fileExists(atPath: file.path) && probe(nil, "fresh")
              && FileManager.default.fileExists(atPath: file.path))
        check("new accounts do not choose a provider or copy spend limits",
              probe(nil, "install") && probe("fresh", "unselected"))
        check("choose the new compatible server and then the platform account",
              probe("fresh", "choose") && probe("fresh", "platform"))
        check("fresh platform mirror follows rotation without switching the main route",
              probe(nil, "rotate") && probe("fresh", "platform-rotated") && probe(nil, "main"))
        let raw = extraSecrets("fresh")
        check("fresh account keys are absent on disk", raw[AccountFixture.router] == nil
              && raw[ProviderProfiles.openaiApiKeyKey] == nil && raw[AccountFixture.slot] == nil
              && raw[ProviderServers.listKey] == nil)
    }

    func providerAccountsSection() throws {
        func probe(_ name: String?, _ task: String) -> Bool {
            sharedProbe(name, "provider-accounts", task)["ok"] as? Bool == true
        }
        let file = machineStoreDir.appendingPathComponent("secrets.json")
        var seed = try AccountFixture.settings("main", payer: "old", effort: "high")
        seed[KeychainHelper.agentMailApiKeyKey] = "private-mail"
        seed[KeychainHelper.phoneLinkKeyKey] = "private-link"
        seed[KeychainHelper.telegramBotTokenKey] = ProfileHarness.defaultToken
        try writeDefaultSecrets(seed)
        var conflict = seed
        var accounts = try ProviderAccounts.servers(seed)
        let different = try AccountFixture.settings("other", payer: "private", effort: "medium")
        var second = try ProviderAccounts.servers(different)[0]
        second.id = "srv-00000002"
        accounts.append(second)
        conflict[ProviderServers.listKey] = ProviderServers.encode(accounts)
        let isolated = try ProviderAccounts.extra(different, main: conflict)
        check("a matching second server cannot take over a different account", isolated.scope(for: .custom) == .privateOverride)
        let saved = try ProviderAccounts.compact(isolated.store, main: different, previous: isolated.bindings)
        let rotated = try ProviderAccounts.extra(saved, main: seed)
        check("private overrides survive a temporarily equal key", rotated.scope(for: .custom) == .privateOverride
              && rotated.scope(for: .openrouter) == .privateOverride && rotated.store[AccountFixture.slot] == "server-private")
        let equal = try ProviderAccounts.compact(seed, main: seed)
        var replacement = try ProviderAccounts.servers(seed)[0]
        replacement.baseURL = "https://b.example.invalid/v1"
        replacement.apiKey = "other-address"
        let replaced = try ProviderAccounts.extra(equal, main: [ProviderServers.listKey: ProviderServers.encode([replacement])])
        // Address and key are both different here, so it is another server.
        // Before, a different address alone was enough: a server that only
        // moved was taken away from the other assistants without a word.
        check("a different server under the same id cannot take over an active route",
              !ProviderReadiness.isReady(replaced.store) && replaced.store[AccountFixture.slot] == nil)
        replacement.apiKey = "server-old"
        let moved = try ProviderAccounts.extra(equal, main: [ProviderServers.listKey: ProviderServers.encode([replacement])])
        check("a server that only moved is followed", moved.store[AccountFixture.slot] == "server-old"
              && moved.store[KeychainHelper.openAICompatibleBaseURLKey] == replacement.baseURL)
        let original = try Data(contentsOf: file)
        check("solo still reads the original file", probe(nil, "solo") && registryDoc() == nil)
        check("solo read leaves the same bytes", (try Data(contentsOf: file)) == original)
        guard ensureExtra("work", display: "Work"), ensureExtra("other", display: "Other") else {
            check("legacy profiles", false); return
        }
        // Replace the two provisioned files with pre-upgrade layouts.
        for (name, payer, effort) in [("work", "old", "high"), ("other", "private", "medium")] {
            let raw = try AccountFixture.settings(name, payer: payer, effort: effort)
            let url = AssistantProfile.extraConfigRoot(name, environment: env).appendingPathComponent("secrets.json")
            try PrivateStorage.writeAtomically(JSONEncoder().encode(raw), to: url, mode: 0o600)
        }
        check("interrupted peer sync leaves the old main authoritative", probe(nil, "interrupt")
              && extraSecrets("work")[ProviderAccounts.bindingKey] != nil)
        check("resume from mixed old and converted files", probe(nil, "rotate"))
        let work = extraSecrets("work")
        check("offline equal copies were discarded", work[AccountFixture.router] == nil
              && work[AccountFixture.slot] == nil && work[ProviderProfiles.customApiKeyKey] == nil
              && work[ProviderServers.listKey] == nil && work[ProviderProfiles.customBaseURLKey] == nil)
        check("model and effort save is local", probe("work", "model") && probe("work", "work") && probe(nil, "main"))
        check("different billing, model, effort, pin and limit survive", probe("other", "other"))
        check("fresh creation uses bindings", probe(nil, "fresh") && probe("fresh", "fresh-check"))
        let fresh = extraSecrets("fresh")
        check("no copied provider, mail, link, token or cap", fresh[ProviderAccounts.bindingKey] != nil
              && fresh[AccountFixture.router] == nil && fresh[KeychainHelper.agentMailApiKeyKey] == nil
              && fresh[KeychainHelper.phoneLinkKeyKey] == nil && fresh[KeychainHelper.telegramBotTokenKey] == nil
              && fresh[AccountFixture.cap] == nil)
        if case .acquired(let held) = ProfileFileLock.take(machineStoreDir.appendingPathComponent("secrets.lock")) {
            check("nonblocking extra writer respects main lock", probe("work", "busy"))
            held.release()
        } else { check("main lock acquired", false) }
        check("a new key is saved although another assistant looks something up just then", probe(nil, "looked-up") && probe("fresh", "fresh-check"))
        check("while another assistant hangs a new key is not saved, and the iPhone hears that Briglia is busy", probe(nil, "hangs") && probe(nil, "main"))
        check("a waiting key goes on waiting while another assistant has its settings in hand, drops nothing else for it, and is saved afterwards",
              probe(nil, "waits") && probe(nil, "main"))
        check("while another assistant hangs a waiting key is never given up, only tried less often, and the menu says what it waits for",
              probe(nil, "keeps-trying") && probe(nil, "main"))
        check("a waiting change whose sign-out was already written isn't repeated", probe(nil, "signed-out") && probe(nil, "main"))
        check("a changed address cannot take an existing key", probe("work", "redirect"))
        let before = try Data(contentsOf: file)
        let fm = FileManager.default
        try fm.removeItem(at: file)
        check("missing main refuses reads and writes", probe("other", "broken") && probe(nil, "broken")
              && !fm.fileExists(atPath: file.path))
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
        check("unreadable main refuses private fallback", probe("other", "broken"))
        try fm.removeItem(at: file)
        for malformed in ["{", #"{"a":1}"#, #"{"a":"1","a":"2"}"#, #"{"provider_servers":"broken"}"#] {
            let data = Data(malformed.utf8)
            try data.write(to: file)
            check("damaged main fails closed", probe("work", "broken") && probe(nil, "broken"))
            check("bad bytes survive", (try Data(contentsOf: file)) == data)
        }
        try before.write(to: file)
        check("manual rotation reaches fresh without changing private billing", probe(nil, "manual")
              && probe("fresh", "router") && probe("other", "other"))
        check("stale manual rotation is refused", probe(nil, "stale"))
        check("clearing an extra's login leaves computer keys available",
              sharedProbe("fresh", "wipe")["outcomeFailed"] as? Bool == false && probe("fresh", "router"))
        check("missing server cannot be rebuilt from a carrier", probe(nil, "remove")
              && probe("work", "gone") && probe("other", "other"))
        check("explicit reselection recovers with the rotated shared key", probe("work", "router"))
        check("removing an extra keeps the main key", run(["profiles", "remove", "work", "--yes", "--no-export"]).status == 0
              && probe(nil, "router") && probe("fresh", "router"))
    }
}
