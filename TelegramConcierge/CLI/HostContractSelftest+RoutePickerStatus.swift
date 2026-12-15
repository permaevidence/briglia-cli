import Foundation

extension HostContractRoutePicker {
    typealias Store = [String: String]
    static func install(_ store: Store) throws {
        try KeychainHelper.transaction { $0 = store }
    }

    static func ordinary(_ status: Object, _ id: String) -> Object {
        let providers = status["providers"] as? Object
        return (providers?["profiles"] as? Object)?[id] as? Object ?? [:]
    }

    static func runStatus(_ log: HostCheckLog) async {
        guard checkRoots(log) else { return }
        let enforcement = ProviderReadiness.enforcesRemovalForTesting
        ProviderReadiness.enforcesRemovalForTesting = true
        defer { ProviderReadiness.enforcesRemovalForTesting = enforcement }
        do {
            // These offline applies leave caller records in the pending document RP61 reads.
            try await legacyStores(log)
            try await goEfforts(log)

            let host = FakeSettingsOwner()
            let writer = SettingsWriter(host: host)
            let manager = ConversationManager()
            manager.settingsWriterStorage = writer
            let socket = AppChatSocketServer()
            socket.start(manager: manager)
            defer { socket.stop(); withExtendedLifetime((manager, host)) {} }
            try await admissionCases(log, writer, host)
            try await recoveryCases(log, writer)
            try await displayCases(log, manager)
        } catch { log.check("RP status fixture and real settings paths", false, "\(error)") }
    }

    static func corrections(_ log: HostCheckLog, store: SIWCStore, client: String) async throws {
        let original = try KeychainHelper.strictSnapshot()
        guard let generation = original[ChatGPTRoute.siwcGenerationKey] else {
            throw SettingsCommitError.refused("missing official binding")
        }
        try SIWCSelftest.rewriteBound(store, client) { $0.requiresLogin = nil; $0.generation = generation }
        try install(original)
        try sizeBudget(log)
        try install(original)
        try await ownerCases(log, store: store, client: client)
    }

    static func legacyStores(_ log: HostCheckLog) async throws {
        let router = [KeychainHelper.llmProviderKey: "openrouter", KeychainHelper.openRouterApiKeyKey: "synthetic-router",
                      KeychainHelper.textOnlyModelEnabledKey: "true"]
        let file = HostStoredState.settingsFile
        for implicit in [true, false] {
            var fixture = router
            if !implicit { fixture[KeychainHelper.openRouterModelKey] = custom }
            try install(fixture)
            let bytes = try Data(contentsOf: file)
            let picker = status()
            let model = implicit ? OpenRouterPinMap.implicitDefaultModel : custom
            let body = request("rp-before-profile-\(implicit)", "openrouter", model, "low", from: picker)
            let change = try await prepare(body)
            log.check("RP31 inferred OpenRouter, implicit model \(implicit), status and prepare are read-only",
                      picker["active"] as? String == "openrouter" && change.writes[ProviderProfiles.activeProfileKey] == "openrouter"
                      && status()["basis"] as? String == picker["basis"] as? String && (try? Data(contentsOf: file)) == bytes)
            let reply = API.setupAPI("apply", body)
            let saved = try KeychainHelper.strictSnapshot()
            log.check("RP32 activation persists inference and effort together without inventing a model",
                      reply?["ok"] as? Bool == true && saved[ProviderProfiles.activeProfileKey] == "openrouter"
                      && saved[ProviderProfiles.openrouterTextOnlyKey] == "true"
                      && saved[KeychainHelper.openRouterModelKey] == fixture[KeychainHelper.openRouterModelKey]
                      && saved[KeychainHelper.openRouterReasoningEffortKey] == "low")
        }
        try install([KeychainHelper.openRouterApiKeyKey: "synthetic-only"])
        let keyOnly = status()
        let activate = API.setupAPI("apply", request("rp-router-only", "openrouter", OpenRouterPinMap.implicitDefaultModel,
                                                      "high", from: keyOnly))
        log.check("RP32b key-only OpenRouter uses the implicit model without materializing it",
                  keyOnly["active"] == nil && activate?["ok"] as? Bool == true && status()["active"] as? String == "openrouter"
                  && KeychainHelper.load(key: KeychainHelper.openRouterModelKey) == nil)
        var both = router
        both[KeychainHelper.lmStudioBaseURLKey] = "http://localhost:7124/v1"
        both[KeychainHelper.lmStudioModelKey] = "local-lab"
        both[ProviderProfiles.customBaseURLKey] = "https://keyed.invalid/v1"
        both[ProviderProfiles.customModelKey] = "keyed-lab"
        both[ProviderProfiles.customApiKeyKey] = "synthetic-keyed"
        both[ProviderProfiles.customProtocolKey] = "responses"
        both[ProviderProfiles.customNativeMediaKey] = "false"
        try install(both)
        let bytes = try Data(contentsOf: file)
        let full = API.setupAPI("status") ?? [:]
        let picker = full["route_picker"] as? Object ?? [:]
        let servers = (full["providers"] as? Object)?["servers"] as? [Object] ?? []
        guard let local = servers.first(where: { $0["keyed"] as? Bool == false })?["id"] as? String,
              let keyed = servers.first(where: { $0["keyed"] as? Bool == true })?["id"] as? String else {
            throw SettingsCommitError.refused("missing inferred server")
        }
        let text = PreparedChange.jsonText(picker) ?? ""
        let first = request("rp-inferred-server", "server:" + keyed, "keyed-lab", "medium", from: picker)
        let prepared = try await prepare(first)
        log.check("RP33 repeated status has the same server IDs and basis, no addresses or secrets and no write",
                  !text.isEmpty && text == PreparedChange.jsonText(status()) && local != keyed
                  && !["synthetic", "localhost", "keyed.invalid", "api_key"].contains(where: { text.contains($0) })
                  && (try? Data(contentsOf: file)) == bytes)
        try KeychainHelper.save(key: ProviderProfiles.customApiKeyKey, value: "synthetic-rotated")
        let same = status()
        let rotated = try Data(contentsOf: file)
        let conflict = await OfflineOwner.writer.commit(prepared)
        log.check("RP34 carrier IDs and basis ignore keys, a stale prepared key cannot migrate",
                  same["basis"] as? String == picker["basis"] as? String && conflict.code == "conflict"
                  && (try? Data(contentsOf: file)) == rotated)
        try KeychainHelper.save(key: ProviderProfiles.customBaseURLKey, value: "https://other.invalid/v1")
        let moved = try Data(contentsOf: file)
        let rejected = API.setupAPI("apply", request("rp-before-move", "server:" + keyed, "keyed-lab", "medium", from: picker))
        log.check("RP35 changed carrier cannot take over an inferred server, stale failure preserves bytes",
                  API.code(rejected) == "stale" && row(status(), "server:" + keyed).isEmpty && (try? Data(contentsOf: file)) == moved)
        var collision = both
        let existing = ProviderServers.Server(id: keyed, name: "Existing", baseURL: "https://existing.invalid/v1",
                                              apiKey: "synthetic-existing", model: "existing", textOnly: false)
        collision[ProviderServers.listKey] = ProviderServers.encode([existing])
        try install(collision)
        let colliding = status()
        let otherID = rows(colliding).first(where: { $0["model"] as? String == "keyed-lab" })?["id"] as? String
        let unrelated = request("rp-server-collision", "openrouter", OpenRouterPinMap.implicitDefaultModel, "low", from: colliding)
        let applied = API.setupAPI("apply", unrelated)
        let merged = try KeychainHelper.strictSnapshot()
        log.check("RP35b a reserved ID cannot rebind the existing endpoint, even during an unrelated edit",
                  applied?["ok"] as? Bool == true && otherID != nil && otherID != "server:" + keyed
                  && merged[ProviderServers.customBindingKey].map({ "server:" + $0 }) == otherID
                  && ProviderServers.decode(merged)?.first(where: { $0.id == keyed }) == existing)
        try install(both)
        let use = API.setupAPI("apply", request("rp-carrier-use", "server:" + keyed, "keyed-lab", "medium", from: picker))
        let keyedStore = try KeychainHelper.strictSnapshot()
        let localRow = row(picker, "server:" + local)
        let localLevels = (localRow["models"] as? [Object])?.first?["efforts"] as? [String]
        let hop = API.setupAPI("apply", request("rp-carrier-local", "server:" + local, "local-lab", "default", from: status()))
        let localStore = try KeychainHelper.strictSnapshot()
        log.check("RP36 inferred keyed and keyless servers keep their own address, key, protocol, media and choices",
                  use?["ok"] as? Bool == true && ProviderServers.activeServerID(keyedStore) == keyed
                  && keyedStore[KeychainHelper.openAICompatibleBaseURLKey] == both[ProviderProfiles.customBaseURLKey]
                  && keyedStore[KeychainHelper.openAICompatibleApiKeyKey] == "synthetic-keyed"
                  && keyedStore[ProviderProfiles.runtimeProtocolKey] == "responses" && keyedStore[ProviderProfiles.runtimeNativeMediaKey] == "false"
                  && localLevels == ["default"] && hop?["ok"] as? Bool == true && ProviderServers.activeServerID(localStore) == local
                  && localStore[KeychainHelper.llmProviderKey] == "lmstudio" && ProviderServers.activeServer(localStore)?.keyed == false
                  && ProviderServers.decode(localStore)?.first(where: { $0.id == keyed })?.effort == "medium")
        try install([KeychainHelper.llmProviderKey: "openai_compatible", KeychainHelper.openAICompatibleModelKey: "inferred",
                     KeychainHelper.openAICompatibleApiKeyKey: "synthetic-only", KeychainHelper.openAICompatibleBaseURLKey: "https://old.invalid/v1",
                     ProviderProfiles.runtimeProtocolKey: "responses"])
        let old = status()
        let id = old["active"] as? String ?? ""
        let edit = API.setupAPI("apply", request("rp-runtime-only", id, "inferred", "high", from: old))
        log.check("RP37 pre-profile custom runtime infers a stable active Responses server",
                  id.hasPrefix("server:") && edit?["ok"] as? Bool == true && status()["active"] as? String == id
                  && ProviderServers.activeServer()?.responses == true && ProviderServers.activeServer()?.effort == "high")
        try install([KeychainHelper.llmProviderKey: "openai_compatible", KeychainHelper.openAICompatibleModelKey: "gpt-5.6-luna",
                     KeychainHelper.openAICompatibleApiKeyKey: "synthetic-go", KeychainHelper.openAICompatibleBaseURLKey: OpenCodeGo.baseURL,
                     KeychainHelper.openAICompatibleReasoningEffortKey: "minimal"])
        let legacyGo = status()
        let unchanged = try Data(contentsOf: file)
        let noop = API.setupAPI("apply", request("rp-old-go-noop", "opencode", "gpt-5.6-luna", "low", from: legacyGo))
        log.check("RP37b inferred Go is stable and a no-op cannot write the projection",
                  legacyGo["active"] as? String == "opencode" && noop?["ok"] as? Bool == true
                  && status()["basis"] as? String == legacyGo["basis"] as? String && (try? Data(contentsOf: file)) == unchanged)
    }

    static func goEfforts(_ log: HostCheckLog) async throws {
        let service = OpenRouterService()
        for (model, raw, effective) in [("gpt-5.6-luna", "minimal", "low"), ("glm-5.3", "medium", "high")] {
            try install([KeychainHelper.llmProviderKey: "openrouter", ProviderProfiles.activeProfileKey: "openrouter",
                         KeychainHelper.openRouterApiKeyKey: "synthetic-router", ProviderProfiles.opencodeApiKeyKey: "synthetic-go",
                         ProviderProfiles.opencodeModelKey: model, ProviderProfiles.opencodeReasoningEffortKey: raw,
                         ProviderProfiles.opencodeTextOnlyKey: "true"])
            let full = API.setupAPI("status") ?? [:]
            let picker = full["route_picker"] as? Object ?? [:]
            let go = row(picker, "opencode")
            let models = go["models"] as? [Object] ?? []
            log.check("RP38 inactive \(model) keeps \(raw) and advertises \(effective)",
                      picker["active"] as? String == "openrouter" && ordinary(full, "opencode")["effort"] as? String == raw
                      && go["profile_effort"] as? String == raw && go["profile_model"] == nil && go["effort"] as? String == effective)
            let bad = API.setupAPI("apply", request("rp-bad-\(model)", "opencode", model, raw, from: picker))
            let answer = API.setupAPI("apply", request("rp-hop-\(model)", "opencode", model, effective, from: picker))
            let saved = try KeychainHelper.strictSnapshot()
            let running = await service.executionContext(modelOverride: nil, providerOverride: nil, reasoningEffortOverride: nil,
                                                         textOnlyOverride: nil, lane: .main)
            log.check("RP39 \(model) equivalent activation keeps both stored efforts and the vision override",
                      API.code(bad) == "invalid_value" && answer?["ok"] as? Bool == true && running.model == model
                      && running.reasoningEffort == effective && saved[ProviderProfiles.opencodeReasoningEffortKey] == raw
                      && saved[KeychainHelper.openAICompatibleReasoningEffortKey] == raw && saved[KeychainHelper.textOnlyModelEnabledKey] == "true")
            var compatible = models.count >= OpenCodeGo.choices.count
            for item in models {
                guard let name = item["id"] as? String, let levels = item["efforts"] as? [String], !levels.isEmpty else {
                    compatible = false; continue
                }
                for level in levels {
                    let wanted = level == "default" ? nil : level
                    let box = SettingsCaptureBox(base: saved)
                    try box.write([KeychainHelper.openAICompatibleModelKey: name, KeychainHelper.openAICompatibleReasoningEffortKey: wanted])
                    let context = await SettingsCapture.$current.withValue(box) {
                        await service.executionContext(modelOverride: nil, providerOverride: nil, reasoningEffortOverride: nil,
                                                       textOnlyOverride: nil, lane: .main)
                    }
                    if context.model != name || context.reasoningEffort != wanted { compatible = false }
                    if context.wireProtocol == .responses {
                        _ = try ResponsesAdapter(context: context).request(input: [ResponsesAdapter.message(role: "user", text: "hi")], tools: nil)
                    }
                }
            }
            log.check("RP40 all offered Go levels round-trip through the actual execution context and Responses builder", compatible)
        }
    }

    static func sizeBudget(_ log: HostCheckLog) throws {
        let serverModel = String(repeating: "m", count: 300)
        let long = String(repeating: "long-id/", count: 1024)
        try KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: serverModel, ProviderProfiles.openaiModelKey: long,
                                      ProviderProfiles.opencodeModelKey: long, ChatGPTRoute.siwcModelKey: long,
                                      ProviderServers.listKey: nil, ProviderServers.localBindingKey: nil,
                                      KeychainHelper.lmStudioBaseURLKey: nil])
        for i in 0..<ProviderServers.maxServers {
            try ProviderServers.save(.init(name: "Large \(i)", baseURL: "https://\(i).invalid/v1",
                                           apiKey: "synthetic-large", model: serverModel, textOnly: false))
        }
        let result = HostContractLab.run([HostContractLab.selfPath, "setup-api", "status"], environment: HostContractLab.childEnvironment())
        let full = HostContractLab.lastJSONLine(result.output)
        let picker = full?["route_picker"] as? Object ?? [:]
        log.check("RP41 complete encoded status with full catalogs, long saved IDs and all server slots fits the Mac limit",
                  result.status == 0 && result.output.utf8.count < 1024 * 1024 && rows(picker).count == 4 + ProviderServers.maxServers
                  && (row(picker, "opencode")["models"] as? [Object])?.count == OpenCodeGo.choices.count + 1
                  && (row(picker, "chatgpt")["models"] as? [Object])?.count == ResponsesAdapter.subscriptionModelChoices.count + 1)
    }
}
