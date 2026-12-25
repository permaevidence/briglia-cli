import Foundation

/// People's own AI servers and shared keys with several assistants: plain
/// addresses, one key at two addresses, a server that moves, and going back
/// to 0.2.86. Made-up keys and addresses only; nothing is ever contacted.
private enum ServerFixture {
    typealias Store = ProviderAccounts.Store
    typealias Server = ProviderServers.Server
    typealias K = KeychainHelper
    static let one = "srv-00000001"
    static let two = "srv-00000002"
    static let slot = K.openAICompatibleApiKeyKey
    static let router = K.openRouterApiKeyKey
    static let routerBase = "https://openrouter.ai/api/v1"
    static let plain = "http://gpu-box:8000/v1"

    static func at(_ host: String) -> String { "https://\(host).example.invalid/v1" }

    static func server(_ id: String, _ address: String, _ key: String?) -> Server {
        Server(id: id, name: "Server \(id.suffix(1))", baseURL: address, apiKey: key, model: "model",
               effort: key == nil ? nil : "high", textOnly: false, wireProtocol: nil, nativeToolMedia: nil)
    }

    /// A settings file as 0.2.86 writes it, with the first server in use.
    static func store(_ name: String, _ servers: [Server], _ more: Store = [:]) throws -> Store {
        var store = more
        store[K.assistantNameKey] = name
        store[K.openRouterModelKey] = "vendor/model"
        store[ProviderServers.listKey] = ProviderServers.encode(servers)
        if let first = servers.first { _ = try ProviderServers.use(first.id, in: &store) }
        return store
    }

    static func json(_ object: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    /// The same request from the menu and from `setup-api`.
    static func save(_ id: String?, _ address: String, key: String?) -> String {
        var server: [String: Any] = ["action": "save", "name": id.map { "Server \($0.suffix(1))" } ?? "Added",
                                     "base_url": address, "model": "model", "activate": true]
        if let id { server["id"] = id }
        if let key { server["api_key"] = key }
        return json(["server": server])
    }

    static func use(_ id: String) -> String { json(["server": ["action": "use", "id": id]]) }
}

extension SharedLoginProbeCommand {
    /// One step as the selected assistant: a save the way a person makes it,
    /// or what its next message would use.
    @MainActor
    static func serverAddressProbe(_ arg: String) async throws -> Bool {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        let root = executable.deletingLastPathComponent()
        guard executable.lastPathComponent == ProfileHarness.exeName, root.lastPathComponent.hasPrefix("briglia-pst-"),
              StoragePaths.configRoot.path.hasPrefix(root.path + "/"), StoragePaths.dataRoot.path.hasPrefix(root.path + "/"),
              ProviderAccounts.mainRoot.path.hasPrefix(root.path + "/") else { return false }
        let words = try JSONDecoder().decode([String].self, from: Data(arg.utf8))
        func terminal(_ address: String, _ key: String) throws {
            try ProviderProfiles.saveProfile(.custom, apiKey: key, baseURL: address, model: "model", effort: "high", textOnly: false)
            try ProviderProfiles.activate(.custom)
        }
        switch (words.first ?? "", words.count) {
        case ("chat", 3):
            guard ProviderReadiness.isReady(KeychainHelper.loadSnapshot()) else { return false }
            let context = await OpenRouterService().executionContext(modelOverride: nil, providerOverride: nil,
                reasoningEffortOverride: nil, textOnlyOverride: nil, lane: .main)
            return context.endpoint == words[1] + "/chat/completions"
                && (words[2].isEmpty ? context.provider == .lmStudio : context.authorization == "Bearer " + words[2])
        case ("unready", 1):
            let store = KeychainHelper.loadSnapshot()
            return !ProviderReadiness.isReady(store) && store[ServerFixture.slot] == nil
        case ("menu", 2):
            guard let request = try JSONSerialization.jsonObject(with: Data(words[1].utf8)) as? [String: Any] else { return false }
            return await MenuSettings.apply(request, checkpoint: {})["ok"] as? Bool == true
        case ("terminal", 3):
            try terminal(words[1], words[2])
            return true
        case ("terminal-refused", 4):
            do { try terminal(words[1], words[2]); return false }
            catch { return "\(error)" == words[3] }
        case ("save", 3):
            try KeychainHelper.save(key: words[1], value: words[2])
            return true
        case ("save-refused", 3):
            do { try KeychainHelper.save(key: words[1], value: words[2]); return false }
            catch { return error is ProviderAccounts.Failure }
        case ("edit", 4):
            // The assistant changes one field of its settings file itself.
            let raw = try ProviderAccounts.read(StoragePaths.configRoot)
            let result = await SettingsAgentEdit.commit(originalText: try ProviderAccounts.encoded(raw),
                updatedText: try ProviderAccounts.encoded(raw.merging([words[1]: words[2]]) { $1 }))
            if words[3].isEmpty { if case .applied = result { return true }; return false }
            return result == .refused(words[3])
        default: return false
        }
    }
}

extension ProfileHarness {
    private func step(_ name: String?, _ words: String...) -> Bool {
        let arg = String(decoding: (try? JSONEncoder().encode(words)) ?? Data(), as: UTF8.self)
        return sharedProbe(name, "server-addresses", arg)["ok"] as? Bool == true
    }

    private func folder(_ name: String?) -> URL {
        name.map { AssistantProfile.extraConfigRoot($0, environment: env) } ?? machineStoreDir
    }

    private func write(_ name: String?, _ store: ServerFixture.Store) throws {
        try PrivateStorage.writeAtomically(JSONEncoder().encode(store), to: folder(name).appendingPathComponent("secrets.json"), mode: 0o600)
    }

    /// What an additional assistant sees, read the way it reads it.
    private func seen(_ name: String) throws -> ServerFixture.Store {
        try ProviderAccounts.extra(extraSecrets(name), main: ProviderAccounts.read(machineStoreDir)).store
    }

    func serverAddressSection() throws {
        typealias F = ServerFixture
        typealias K = KeychainHelper
        func chat(_ name: String?, _ address: String, _ key: String) -> Bool { step(name, "chat", address, key) }
        func setup(_ name: String?, _ request: String) -> String {
            run((name.map { ["--profile", $0] } ?? []) + ["setup-api", "apply"], stdin: request).out
        }
        func saved(_ name: String?, _ request: String) -> Bool { setup(name, request).contains("\"ok\":true") }
        func bytes(_ name: String?) -> Data? {
            FileManager.default.contents(atPath: folder(name).appendingPathComponent("secrets.json").path)
        }
        func custom(_ address: String, key: String?) -> String {
            var provider: [String: Any] = ["profile": "custom", "base_url": address, "model": "model", "activate": true]
            if let key { provider["api_key"] = key }
            return F.json(["provider": provider])
        }

        // Addresses 0.2.86 accepted in the Terminal ("Keep this key anyway?").
        for address in [F.plain, "http://server.lan:8000/v1", "http://nas.fritz.box:8000/v1", "http://100.101.102.103:8000/v1",
                        "http://192.0.2.7/v1", "https://user:word@a.example.invalid/v1?x=1"] {
            let store = try F.store("First", [F.server(F.one, address, "key-a")], [F.router: "router-old"])
            let old = try ProviderAccounts.extra(store, main: store)
            let new = try ProviderAccounts.extra(ProviderAccounts.compact(store, main: store, inherit: true), main: store)
            let edited = try ProviderAccounts.prepare(store.merging([F.router: "router-new"]) { $1 }, from: store)
            // A new server couldn't be saved there.
            let refused = ProviderServers.normalizeBase(address).map(ProviderServers.keySafe) != true
            func runs(_ store: F.Store) -> Bool { store[K.openAICompatibleBaseURLKey] == address && store[F.slot] == "key-a" }
            check("a saved server stays usable at \(address)", refused && runs(old.store) && runs(new.store) && runs(edited)
                  && new.store[F.router] == "router-old" && edited[F.router] == "router-new")
        }

        // Every way of saving, with one key at several addresses.
        func everyWay(_ name: String?, _ who: String) {
            check("\(who): setup-api adds a second server with the same key",
                  saved(name, F.save(nil, F.at("b"), key: "key-a")) && chat(name, F.at("b"), "key-a"))
            check("\(who): the menu switches back", step(name, "menu", F.use(F.one)) && chat(name, F.at("a"), "key-a"))
            check("\(who): the menu moves a server when the same key is typed again",
                  step(name, "menu", F.save(F.one, F.at("c"), key: "key-a")) && chat(name, F.at("c"), "key-a"))
            check("\(who): so does the Terminal", step(name, "terminal", F.at("d"), "key-a") && chat(name, F.at("d"), "key-a"))
            check("\(who): so does the older setup-api request",
                  saved(name, custom(F.at("e"), key: "key-a")) && chat(name, F.at("e"), "key-a"))
            let before = bytes(name)
            check("\(who): a new address without its key is refused there",
                  setup(name, custom(F.at("f"), key: nil)).contains("missing_field") && bytes(name) == before)
            check("\(who): and a server moved without its key goes on without one",
                  step(name, "menu", F.save(F.one, F.at("f"), key: nil)) && chat(name, F.at("f"), ""))
        }
        try writeDefaultSecrets(F.store("First", [F.server(F.one, F.at("a"), "key-a")]))
        everyWay(nil, "one assistant")

        // A person with such a server adds a second assistant.
        try writeDefaultSecrets(F.store("First", [F.server(F.one, F.plain, "key-a")], [F.router: "router-old"]))
        check("one assistant chats at a plain address", registryDoc() == nil && chat(nil, F.plain, "key-a"))
        guard ensureExtra("work", display: "Work"), ensureExtra("other", display: "Other") else {
            check("a second assistant can be added with a plain address", false); return
        }
        check("a second assistant can be added with a plain address, and the first one chats as before", chat(nil, F.plain, "key-a"))

        // Several assistants on 0.2.86, where the server only has to be saved.
        let first = try F.store("First", [F.server(F.one, F.at("a"), "key-a"), F.server(F.two, F.plain, "key-b")], [F.router: "router-old"])
        let work = try F.store("Work", [F.server(F.two, F.plain, "key-b"), F.server(F.one, F.at("a"), "key-a")], [F.router: "router-old"])
        func reset(_ main: F.Store, _ extra: F.Store) throws {
            try write(nil, main)
            try write("work", extra)
            try write("other", F.store("Other", [], [F.router: main[F.router] ?? "router-old"]))
        }
        try reset(first, work)
        check("a blocked installation works again by itself",
              try chat(nil, F.at("a"), "key-a") && chat("work", F.plain, "key-b")
              && step(nil, "save", F.router, "router-new") && seen("work")[F.router] == "router-new"
              && step("work", "save", K.userNameKey, "Somebody") && chat("work", F.plain, "key-b"))
        check("a server with a plain address can be saved again as it is",
              step("work", "terminal", F.plain, "key-b") && chat("work", F.plain, "key-b"))
        for name in [nil, "work"] as [String?] {
            let before = bytes(name)
            check("\(name ?? "first"): a new plain address is still refused everywhere",
                  setup(name, F.save(nil, "http://server.lan:8000/v1", key: "key-c")).contains("invalid_value")
                  && setup(name, custom("http://server.lan:8000/v1", key: "key-c")).contains("insecure_address")
                  && !step(name, "menu", F.save(nil, "http://server.lan:8000/v1", key: "key-c"))
                  && step(name, "terminal-refused", "http://server.lan:8000/v1", "key-c", ProviderAccounts.unsafeAddress)
                  && step(name, "terminal-refused", "https://user:word@a.example.invalid/v1", "key-c", ProviderAccounts.badAddress)
                  && bytes(name) == before)
        }

        try reset(F.store("First", [F.server(F.one, F.at("a"), "key-a")]), F.store("Work", [F.server(F.one, F.at("a"), "key-a")]))
        everyWay("work", "another assistant")
        check("the first assistant noticed none of that", chat(nil, F.at("a"), "key-a"))
        try write("work", F.store("Work", [F.server(F.one, F.at("a"), "key-a")]))
        everyWay(nil, "the first of several")

        // The others follow a server that moves.
        let shared = try F.store("First", [F.server(F.one, F.at("a"), "key-a"), F.server(F.two, F.at("x"), "key-x")])
        let user = try F.store("Work", [F.server(F.one, F.at("a"), "key-a")])
        try reset(shared, user)
        check("the others follow a server to its new address",
              saved(nil, F.save(F.one, F.at("b"), key: "key-a")) && chat(nil, F.at("b"), "key-a") && chat("work", F.at("b"), "key-a"))
        check("a new key and later a new address are two changes, not a different server",
              saved(nil, F.save(F.one, F.at("b"), key: "key-n")) && chat("work", F.at("b"), "key-n")
              && step(nil, "menu", F.save(F.one, F.at("c"), key: "key-n")) && chat("work", F.at("c"), "key-n"))
        check("a different address and key at once is a different server",
              saved(nil, F.save(F.one, F.at("d"), key: "key-z")) && step("work", "unready")
              && step(nil, "save", F.router, "router-new"))
        check("the other assistant can enter that server itself",
              saved("work", F.save(nil, F.at("d"), key: "key-z")) && chat("work", F.at("d"), "key-z"))
        let local = "http://localhost:1234/v1", moved = "http://192.168.1.5:1234/v1"
        try reset(F.store("First", [F.server(F.one, local, nil)]), F.store("Work", [F.server(F.one, local, nil)]))
        check("the others follow a server without a key",
              chat("work", local, "") && saved(nil, F.save(F.one, moved, key: nil)) && chat(nil, moved, "") && chat("work", moved, ""))

        // An assistant that uses its own key for the shared server.
        var own = user
        own[F.slot] = "key-own"
        let unused = try F.store("First", [F.server(F.two, F.at("x"), "key-x"), F.server(F.one, F.at("a"), "key-a")])
        let remove = F.json(["server": ["action": "remove", "id": F.one]])
        for (change, main, request, address, key) in [
            ("moves", shared, F.save(F.one, F.at("b"), key: "key-a"), F.at("b"), "key-a"),
            ("removes", unused, remove, F.at("x"), "key-x")
        ] as [(String, F.Store, String, String, String)] {
            try reset(main, own)
            check("an assistant can use its own key for a shared server", chat("work", F.at("a"), "key-own"))
            check("when the first assistant \(change) it, that key stays at the old address",
                  saved(nil, request) && chat("work", F.at("a"), "key-own"))
            // The first assistant's next save writes the other one's file.
            let again = step(nil, "save", F.router, "router-new")
            let file = extraSecrets("work")
            let list = ProviderServers.decode(file) ?? []
            check("and the server is saved as that assistant's own",
                  again && list.count == 1 && list.first?.baseURL == F.at("a") && list.first?.apiKey == "key-own"
                  && file[K.openAICompatibleBaseURLKey] == F.at("a"))
            check("both go on after that", chat("work", F.at("a"), "key-own") && chat(nil, address, key))
        }

        // An assistant that edits its settings file by itself.
        try reset(shared, user)
        let elsewhere = ProviderServers.encode([F.server(F.one, F.at("a"), "key-a"), F.server(F.two, F.at("y"), "key-x")])
        let before = bytes(nil)
        check("a changed address alone never takes a saved key along",
              step(nil, "edit", ProviderProfiles.customBaseURLKey, F.at("y"), ProviderAccounts.endpointChange)
              && step(nil, "edit", K.openAICompatibleBaseURLKey, F.at("y"), ProviderAccounts.endpointChange)
              && step(nil, "edit", ProviderServers.listKey, elsewhere, ProviderAccounts.endpointChange)
              && step("work", "edit", ProviderProfiles.customBaseURLKey, F.at("y"), ProviderAccounts.endpointChange)
              && bytes(nil) == before && chat("work", F.at("a"), "key-a"))
        let retyped = ProviderServers.encode([F.server(F.one, F.at("a"), "key-a"), F.server(F.two, F.at("y"), "key-y")])
        check("with its key it can", step(nil, "edit", ProviderServers.listKey, retyped, "") && chat(nil, F.at("a"), "key-a"))

        try olderVersionRoundTrip()
    }

    /// Several assistants on this version, then some time on 0.2.86, then
    /// this version again.
    private func olderVersionRoundTrip() throws {
        typealias F = ServerFixture
        typealias K = KeychainHelper
        let services = [WebSearchBackend.secretsSelectionKey: "openai", K.webSearchOpenAIApiKeyKey: "web", K.serperApiKeyKey: "search",
                        K.voiceTranscriptionProviderKey: "openai", K.openAITranscriptionApiKeyKey: "voice",
                        K.imageGenerationProviderKey: "openai", K.openAIImageApiKeyKey: "image"]
        let main = try F.store("First", [F.server(F.one, F.at("a"), "key-a")], services.merging([F.router: "router-old"]) { $1 })
        /// `change` runs on the file as 0.2.86 leaves it after its start: it
        /// brings back its search choice, drops a server in use whose address
        /// isn't in the file, and writes an empty list. ProviderServers is
        /// the same code there.
        func older(_ change: (inout F.Store) throws -> Void) throws {
            var raw = extraSecrets("work")
            guard raw[ProviderAccounts.bindingKey] != nil else { throw EnrollmentWait.runtime }
            if raw[WebSearchBackend.secretsSelectionKey] == nil { raw[WebSearchBackend.secretsSelectionKey] = "openai" }
            try ProviderServers.reconcile(&raw)
            try change(&raw)
            try write("work", raw)
        }
        func begin() throws {
            try write(nil, main)
            try write("work", ProviderAccounts.compact(F.store("Work", [F.server(F.one, F.at("a"), "key-a")], main), main: main))
            try write("other", ProviderAccounts.compact(F.store("Other", [], [F.router: "router-old"]), main: main))
        }
        /// Before and after the first assistant saves something else, which
        /// writes the other one's file again.
        var round = 0
        func works(_ address: String, _ key: String, _ also: (F.Store) -> Bool = { _ in true }) throws -> Bool {
            round += 1
            guard step("work", "chat", address, key), also(try seen("work")), step(nil, "save", F.router, "router-\(round)"),
                  step(nil, "save", K.openAIImageApiKeyKey, "image-\(round)"), step(nil, "chat", F.at("a"), "key-a"),
                  step("work", "chat", address, key) else { return false }
            let after = try seen("work")
            return also(after) && after[K.openAIImageApiKeyKey] == "image-\(round)"
        }

        try begin()
        try older { _ in }
        check("back from 0.2.86 with nothing changed",
              try extraSecrets("work")[ProviderServers.customBindingKey] == nil && works(F.at("a"), "key-a"))
        let quiet = extraSecrets("work")
        check("and the shared keys are still shared", try seen("work")[F.router] == "router-1" && quiet[F.router] == nil
              && quiet[K.webSearchOpenAIApiKeyKey] == nil && quiet[F.slot] == nil && quiet[ProviderProfiles.customApiKeyKey] == nil)

        try begin()
        try older {
            $0[F.router] = "router-typed"
            $0[K.llmProviderKey] = LLMProvider.openRouter.rawValue
            $0[ProviderProfiles.activeProfileKey] = ProviderProfiles.Profile.openrouter.rawValue
        }
        check("a key typed on 0.2.86 is that assistant's own", try works(F.routerBase, "router-typed"))
        try older { $0[F.router] = "router-again" }
        check("and so is the one that replaces it", try works(F.routerBase, "router-again"))
        try older { $0[F.router] = nil }
        check("removing it there never brings the first assistant's key back",
              try seen("work")[F.router] == nil && step(nil, "save", F.router, "router-next") && seen("work")[F.router] == nil)

        try begin()
        try older {
            $0[ProviderProfiles.openaiApiKeyKey] = "api-typed"
            $0[ProviderProfiles.openaiModelKey] = "api-model"
            $0[ProviderProfiles.activeProfileKey] = ProviderProfiles.Profile.openai.rawValue
            $0[K.llmProviderKey] = LLMProvider.openAICompatible.rawValue
            $0[K.openAICompatibleBaseURLKey] = "https://api.openai.com/v1"
            $0[K.openAICompatibleModelKey] = "api-model"
            $0[F.slot] = "api-typed"
        }
        check("a provider chosen on 0.2.86 keeps running", try works("https://api.openai.com/v1", "api-typed") {
            $0[ProviderProfiles.openaiApiKeyKey] == "api-typed"
        })

        try begin()
        try older {
            _ = try ProviderServers.save(.init(name: "Own", baseURL: F.at("own"), apiKey: "key-own", model: "model",
                                               textOnly: false, activate: true), in: &$0)
        }
        check("a server added on 0.2.86 stays, beside the shared ones", try works(F.at("own"), "key-own") {
            Set(ProviderServers.decode($0)?.map(\.baseURL) ?? []) == [F.at("own"), F.at("a")]
        })

        try begin()
        try older {
            $0[K.serperApiKeyKey] = "search-typed"
            $0[K.openAITranscriptionApiKeyKey] = "voice-typed"
        }
        check("search and voice keys typed on 0.2.86 stay too", try works(F.at("a"), "key-a") {
            $0[K.serperApiKeyKey] == "search-typed" && $0[K.openAITranscriptionApiKeyKey] == "voice-typed"
        })

        // One file that can't be understood.
        try begin()
        var damaged = extraSecrets("work")
        damaged[ProviderAccounts.bindingKey] = "{"
        try write("work", damaged)
        check("another assistant's damaged file doesn't keep the first one from saving",
              try step(nil, "save", F.router, "router-new") && extraSecrets("work") == damaged && step("work", "unready")
              && seen("other")[F.router] == "router-new")
        let before = try ProviderAccounts.read(machineStoreDir)
        try FileManager.default.removeItem(at: folder("work").appendingPathComponent("secrets.json"))
        check("a file that can't be read right now still does",
              try step(nil, "save-refused", F.router, "router-next") && ProviderAccounts.read(machineStoreDir) == before)
        try write("work", damaged)
    }
}
