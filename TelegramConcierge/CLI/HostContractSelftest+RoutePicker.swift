import Foundation

/// The route-picker and route-status groups run in separate private children. Use the actual
/// stdio interface for status, apply and replay. For races, stop between
/// capture and commit, round-trip the owner's payload and run its real writer.
@MainActor
enum HostContractRoutePicker {
    typealias API = HostContractProviderOps
    typealias Object = [String: Any]
    static let custom = "lab/custom-current"
    static let retired = ResponsesAdapter.subscriptionRetiredModels[0].id
    static let target = ResponsesAdapter.subscriptionDefaultModel

    static func status() -> Object {
        API.setupAPI("status")?["route_picker"] as? Object ?? [:]
    }

    static func rows(_ status: Object) -> [Object] { status["providers"] as? [Object] ?? [] }
    static func row(_ status: Object, _ id: String) -> Object {
        rows(status).first { $0["id"] as? String == id } ?? [:]
    }

    static func request(_ id: String, _ provider: String, _ model: String, _ effort: String, from picker: Object) -> Object {
        ["request_id": id, "accept_pending": true,
         "route_picker": ["basis": picker["basis"] as? String ?? "", "provider": provider, "model": model, "effort": effort]]
    }

    static func prepare(_ body: Object) async throws -> PreparedChange {
        let section = body.filter { $0.key == "route_picker" }
        let (prepared, _) = await SettingsCapture.prepare(origin: "setup-api", label: MenuSettings.label(section), acceptPending: true) {
            await SetupAPICore.apply(section, ownsLease: true)
        }
        guard var change = prepared, let id = body["request_id"] as? String,
              let digest = SettingsCallerRequests.digest(of: body) else { throw SettingsCommitError.refused("picker preparation failed") }
        change.id = id
        change.requestDigest = digest
        return try PreparedChange.decode(change.encoded())
    }

    static func checkRoots(_ log: HostCheckLog) -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["HOME"], home.hasPrefix("/tmp/bhc-"),
              env["XDG_CONFIG_HOME"] == home + "/c", env["XDG_DATA_HOME"] == home + "/d" else {
            log.check("RP isolated roots", false)
            return false
        }
        return true
    }

    static func run(_ log: HostCheckLog) async {
        guard checkRoots(log) else { return }
        do {
            try ProviderProfiles.saveProfile(.openrouter, apiKey: "rp-router-secret", baseURL: nil,
                                             model: custom, effort: "max", textOnly: true)
            try ProviderProfiles.saveProfile(.opencode, apiKey: "rp-go-secret", baseURL: nil,
                                             model: OpenCodeGo.retired[0].id, effort: "low", textOnly: true)
            try ProviderProfiles.saveProfile(.openai, apiKey: "rp-api-secret", baseURL: nil,
                                             model: "lab-api-model", effort: nil, textOnly: false)
            try ProviderProfiles.activate(.opencode)
            let local = try ProviderServers.save(.init(name: "Local lab", baseURL: "http://localhost:7123",
                                                        model: "lab-local", textOnly: true))
            let keyed = try ProviderServers.save(.init(name: "Keyed lab", baseURL: "https://server.invalid/v1", apiKey: "rp-server-secret",
                                                        model: "lab-keyed", effort: "medium", textOnly: false,
                                                        wireProtocol: "responses", nativeToolMedia: false))
            let login = SubscriptionAuthStore()
            let credential = SubscriptionCredential(access: "rp-access", refresh: "rp-refresh", expires: Date().addingTimeInterval(3600),
                                                    account: "rp-account")
            try login.write(SubscriptionAuthState(generation: UUID().uuidString, credential: credential))
            try ProviderProfiles.saveProfile(.chatgpt, apiKey: nil, baseURL: nil, model: retired, effort: "high", textOnly: false)
            try catalogs(log, local, keyed)
            try refusals(log)
            try await router(log)
            try await hosts(log)
            try await switches(log, local, keyed)
            try await legacy(log, login)
            try await official(log)
        } catch { log.check("RP fixture and real settings paths", false, "\(error)") }
    }

    static func catalogs(_ log: HostCheckLog, _ local: ProviderServers.Server, _ keyed: ProviderServers.Server) throws {
        let picker = status()
        let text = PreparedChange.jsonText(picker) ?? ""
        let excluded = ["rp-", "https:", "http:", "server.invalid", "localhost", "api_key", "masked_key"]
        log.check("RP1 active and saved choices, no credentials or addresses",
                  picker["active"] as? String == "opencode" && rows(picker).count == 6 && !text.isEmpty
                  && !excluded.contains(where: { text.contains($0) }) && SIWCStore.wellFormedMAC(picker["basis"] as? String ?? "")
                  && row(picker, "openrouter")["effort"] as? String == "max"
                  && row(picker, "chatgpt")["effort"] as? String == "high"
                  && row(picker, "server:" + keyed.id)["effort"] as? String == "medium"
                  && row(picker, "server:" + local.id)["effort"] as? String == "default")
        func models(_ id: String) -> [Object] { row(picker, id)["models"] as? [Object] ?? [] }
        func ids(_ id: String) -> [String] { models(id).compactMap { $0["id"] as? String } }
        log.check("RP2 curated lists in order plus saved retired and custom models",
                  ids("openrouter") == OpenRouterPresets.picker.map(\.id) + [custom]
                  && ids("opencode") == OpenCodeGo.choices.map(\.id) + [OpenCodeGo.retired[0].id]
                  && ids("chatgpt") == ResponsesAdapter.subscriptionModelChoices.map(\.id) + [retired]
                  && ids("openai") == ["lab-api-model"] && ids("server:" + keyed.id) == [keyed.model])
        for item in rows(picker) {
            let id = item["id"] as? String ?? ""
            let valid = models(id).allSatisfy { model in
                guard let name = model["id"] as? String, let label = model["label"] as? String,
                      let levels = model["efforts"] as? [String], let preferred = model["default_effort"] as? String,
                      levels.contains(preferred), !label.isEmpty, !name.isEmpty else { return false }
                if name == item["model"] as? String, !levels.contains(item["effort"] as? String ?? "") { return false }
                if id == "chatgpt" || (id == "opencode" && OpenCodeGo.usesResponses(name)) {
                    return levels == ["default"] + ResponsesAdapter.allowedEfforts(model: name)
                }
                if id == "opencode" {
                    return levels.allSatisfy { $0 == "default" || OpenRouterService.normalizedOpenCodeReasoningEffort($0, for: name) == $0 }
                }
                return true
            }
            log.check("RP3 compatible efforts and defaults for \(id)", !models(id).isEmpty && valid)
        }
        let base = try KeychainHelper.strictSnapshot()
        var other = base
        other[KeychainHelper.userNameKey] = "Unrelated"
        other[ProviderProfiles.opencodeApiKeyKey] = "rp-replacement"
        other[KeychainHelper.openRouterApiKeyKey] = "rp-replacement"
        var list = ProviderServers.decode(other) ?? []
        if let index = list.firstIndex(where: { $0.id == keyed.id }) { list[index].apiKey = "rp-replacement" }
        other[ProviderServers.listKey] = ProviderServers.encode(list)
        let basis = RoutePicker.snapshot(other).basis
        log.check("RP4 unrelated edits and key rotation do not change the public basis", basis == picker["basis"] as? String)
        if let index = list.firstIndex(where: { $0.id == keyed.id }) { list[index].baseURL = "https://moved.invalid/v1" }
        other[ProviderServers.listKey] = ProviderServers.encode(list)
        log.check("RP5 a named server moving changes the basis", basis != RoutePicker.snapshot(other).basis)
    }

    static func refusals(_ log: HostCheckLog) throws {
        let picker = status()
        let original = try KeychainHelper.strictSnapshot()
        let good = request("rp-invalid-01", "chatgpt", target, "high", from: picker)
        var extra = good
        var tuple = good["route_picker"] as? Object ?? [:]
        tuple["api_key"] = "not-allowed"
        extra["route_picker"] = tuple
        let invalid = [
            extra, good.merging(["identity": ["user_name": "Do not save"]]) { _, b in b },
            good.filter { $0.key != "request_id" }, good.filter { $0.key != "accept_pending" },
            good.merging(["accept_pending": 1]) { _, b in b },
            request("rp-invalid-02", "chatgpt", target, "minimal", from: picker),
            request("rp-invalid-03", "opencode", "not-on-offer", "low", from: picker),
            request("rp-invalid-04", "openrouter", custom, "default", from: picker),
            request("rp-invalid-05", "server:missing", "lab", "default", from: picker)
        ]
        for (index, body) in invalid.enumerated() {
            let reply = API.setupAPI("apply", body)
            log.check("RP6 invalid shape or tuple \(index) refused without any edit",
                      API.code(reply) == "invalid_value" && (try? KeychainHelper.strictSnapshot()) == original)
        }
        let duplicate = #"{"request_id":"rp-duplicate","accept_pending":true,"route_picker":{"basis":"\#(picker["basis"] as? String ?? "")","provider":"chatgpt","model":"\#(target)","effort":"low","effort":"high"}}"#
        log.check("RP6 duplicate tuple member is refused",
                  API.code(API.setupAPI("apply", rawInput: duplicate)) == "invalid_value" && (try? KeychainHelper.strictSnapshot()) == original)
        let generic = API.setupAPI("apply", ["provider": ["profile": "chatgpt", "model": target]])
        log.check("RP7 generic ChatGPT editing is still refused", API.code(generic) == "native_login_required")
        try KeychainHelper.save(key: ProviderProfiles.subscriptionEffortKey, value: "low")
        let current = try KeychainHelper.strictSnapshot()
        log.check("RP8 stale inactive effort refuses the entire change",
                  API.code(API.setupAPI("apply", good)) == "stale" && (try? KeychainHelper.strictSnapshot()) == current)
    }

    static func router(_ log: HostCheckLog) async throws {
        guard let preset = OpenRouterPresets.picker.first, let host = preset.autoHost,
              let second = OpenRouterPresets.picker.dropFirst().first else {
            throw SettingsCommitError.refused("missing preset fixtures")
        }
        let original = status()
        var pins = OpenRouterPinMap.Map.fresh(iid: UUID().uuidString)
        pins.models[custom] = .init(hosts: ["lab-host"], by: .user, at: "lab")
        pins.models[second.id] = .init(hosts: [], by: .user, at: "lab")
        try KeychainHelper.transaction { try OpenRouterPinMap.store(pins, into: &$0) }
        let map = KeychainHelper.load(key: OpenRouterPinMap.storageKey)
        let stale = request("rp-stale-pin", "openrouter", custom, "high", from: original)
        log.check("RP9 changed host state makes a prior selection stale", API.code(API.setupAPI("apply", stale)) == "stale")
        var listings = [String]()
        let savedFetch = OpenRouterProviderPin.fetchOverride
        defer { OpenRouterProviderPin.fetchOverride = savedFetch }
        OpenRouterProviderPin.fetchOverride = { model, key in
            listings.append(model)
            guard key == "rp-router-secret" else { throw CancellationError() }
            return try JSONSerialization.data(withJSONObject: ["data": ["endpoints": [["tag": host]]]])
        }
        let before = try KeychainHelper.strictSnapshot()
        let edit = try await prepare(request("rp-router-edit", "openrouter", custom, "high", from: status()))
        log.check("RP10 preparing a switch writes nothing", (try? KeychainHelper.strictSnapshot()) == before)
        let writer = OfflineOwner.writer
        let first = await writer.commit(edit)
        let changed = try KeychainHelper.strictSnapshot()
        log.check("RP11 same-model activation preserves the host map and text-only choice without a listing",
                  first.state == .applied && changed[OpenRouterPinMap.storageKey] == map && listings.isEmpty
                  && changed[KeychainHelper.textOnlyModelEnabledKey] == "true" && changed[KeychainHelper.openRouterReasoningEffortKey] == "high")
        let switchModel = try await prepare(request("rp-router-preset", "openrouter", preset.id, "max", from: status()))
        let committed = await writer.commit(switchModel)
        let after = try KeychainHelper.strictSnapshot()
        let entries = OpenRouterPinMap.state(after).map?.models
        log.check("RP12 a new preset uses its catalog host and vision, keeps other pins, keys and effort slots",
                  committed.state == .applied && listings == [preset.id] && entries?[preset.id]?.hosts == [host]
                  && entries?[custom] == pins.models[custom] && after[KeychainHelper.textOnlyModelEnabledKey] == "false"
                  && after[KeychainHelper.openRouterApiKeyKey] == before[KeychainHelper.openRouterApiKeyKey]
                  && after[ProviderProfiles.opencodeReasoningEffortKey] == "low"
                  && after[KeychainHelper.userNameKey] == before[KeychainHelper.userNameKey])
        let automatic = try await prepare(request("rp-router-auto", "openrouter", second.id, "low", from: status()))
        let saved = await writer.commit(automatic)
        let now = try KeychainHelper.strictSnapshot()
        log.check("RP13 a saved automatic decision wins over the preset", saved.state == .applied && listings == [preset.id]
                  && OpenRouterPinMap.state(now).map?.models[second.id] == pins.models[second.id])
        OpenRouterProviderPin.fetchOverride = { _, _ in throw OpenRouterProviderPin.FetchError(description: "missing", kind: .noModel) }
        let unavailable = request("rp-router-missing", "openrouter", preset.id, "high", from: status())
        let refused = await SettingsCapture.prepare(origin: "setup-api", label: "AI model") {
            await SetupAPICore.apply(unavailable.filter { $0.key == "route_picker" }, ownsLease: true)
        }
        log.check("RP14 unavailable model leaves route and pins intact", refused.change == nil && API.code(refused.reply) == "no_model"
                  && (try? KeychainHelper.strictSnapshot()) == now)
        try KeychainHelper.transaction { store in
            guard var map = OpenRouterPinMap.state(store).map else { throw SettingsCommitError.refused("missing host map") }
            map.models[preset.id] = .init(hosts: ["lab-choice"], by: .user, at: "lab")
            try OpenRouterPinMap.store(map, into: &store)
        }
        OpenRouterProviderPin.fetchOverride = { _, _ in
            try JSONSerialization.data(withJSONObject: ["data": ["endpoints": [["tag": host], ["tag": "lab-choice"]]]])
        }
        let restore = try await prepare(request("rp-router-restore", "openrouter", preset.id, "medium", from: status()))
        let restored = await writer.commit(restore)
        let selected = OpenRouterPinMap.state(try KeychainHelper.strictSnapshot()).map?.models[preset.id]
        log.check("RP14b the destination's saved host takes priority over its preset",
                  restored.state == .applied && selected?.hosts == ["lab-choice"] && selected?.by == .user)
    }

    /// Choosing the company that runs an OpenRouter model, for one assistant.
    static func hosts(_ log: HostCheckLog) async throws {
        guard let preset = OpenRouterPresets.picker.first, let usual = preset.autoHost,
              let second = OpenRouterPresets.picker.dropFirst().first else {
            throw SettingsCommitError.refused("missing preset fixtures")
        }
        let original = try KeychainHelper.strictSnapshot()
        // A model outside the catalog is on offer only while it is the saved one.
        func own() throws {
            try ProviderProfiles.saveProfile(.openrouter, apiKey: "rp-router-secret", baseURL: nil,
                                             model: custom, effort: "max", textOnly: true)
            try ProviderProfiles.activate(.openrouter)
        }
        try own()
        let start = try KeychainHelper.strictSnapshot()
        let savedFetch = OpenRouterProviderPin.fetchOverride
        defer { OpenRouterProviderPin.fetchOverride = savedFetch }
        var asked = [String]()
        func serve(_ list: [Object]) {
            OpenRouterProviderPin.fetchOverride = { model, _ in
                asked.append(model)
                return try JSONSerialization.data(withJSONObject: ["data": ["endpoints": list]])
            }
        }
        let companies: [Object] = [["tag": usual, "provider_name": "Usual", "pricing": ["prompt": "0.000001"]],
                                   ["tag": "lab-choice/fp8", "provider_name": "Lab Choice"],
                                   ["tag": "lab-slow", "provider_name": "Lab Slow", "status": -2]]
        serve(companies)
        func pins() throws -> [String: OpenRouterPinMap.Entry] {
            OpenRouterPinMap.state(try KeychainHelper.strictSnapshot()).map?.models ?? [:]
        }
        func saved(_ model: String) -> Object { (status()["hosts"] as? [String: Object])?[model] ?? [:] }
        func choose(_ id: String, _ host: String, provider: String = "openrouter", model: String? = nil,
                    effort: String = "high") async throws -> SettingsCommitResult {
            var body = request(id, provider, model ?? preset.id, effort, from: status())
            var fields = body["route_picker"] as? Object ?? [:]
            fields["host"] = host
            body["route_picker"] = fields
            return await OfflineOwner.writer.commit(try await prepare(body))
        }
        func refusal(_ host: String, provider: String = "openrouter", model: String? = nil) async throws -> String? {
            var fields = request("rp-host-no", provider, model ?? preset.id, "high", from: status())["route_picker"] as? Object ?? [:]
            fields["host"] = host
            let before = try KeychainHelper.strictSnapshot()
            let result = await SettingsCapture.prepare(origin: "setup-api", label: "AI model") {
                await SetupAPICore.apply(["route_picker": fields], ownsLease: true)
            }
            guard result.change == nil, try KeychainHelper.strictSnapshot() == before else { return nil }
            return API.code(result.reply)
        }

        log.check("RPH1 the status names who runs each OpenRouter model",
                  saved(custom)["host"] as? String == "lab-host" && saved(custom)["preset"] == nil
                  && saved(preset.id)["host"] as? String == "lab-choice" && saved(preset.id)["preset"] as? String == usual
                  && saved(second.id)["host"] as? String == "automatic"
                  && Set((status()["hosts"] as? Object ?? [:]).keys)
                    == Set((row(status(), "openrouter")["models"] as? [Object] ?? []).compactMap { $0["id"] as? String }))
        let list = await SetupAPICore.probe(["kind": "route_hosts", "model": preset.id])
        let rows = list["rows"] as? [Object] ?? []
        let text = PreparedChange.jsonText(list) ?? "rp-"
        log.check("RPH2 the list has every company once, without prices or the key, and writes nothing",
                  list["ok"] as? Bool == true && list["model"] as? String == preset.id
                  && list["basis"] as? String == status()["basis"] as? String
                  && rows.compactMap { $0["slug"] as? String } == [usual, "lab-choice", "lab-slow"]
                  && rows.compactMap { $0["name"] as? String } == ["Usual", "Lab Choice", "Lab Slow"]
                  && rows.compactMap { $0["degraded"] as? Bool } == [false, false, true]
                  && rows.allSatisfy { $0.count == 3 } && !text.contains("rp-") && !text.contains("pric")
                  && (try? KeychainHelper.strictSnapshot()) == start)
        asked = []
        let unknown = await SetupAPICore.probe(["kind": "route_hosts", "model": "lab/not-offered"])
        log.check("RPH3 a model that is not in the list is not looked up", API.code(unknown) == "invalid_value" && asked.isEmpty)

        let others = try pins().filter { $0.key != preset.id }
        let slow = try await choose("rp-host-company", "lab-slow", effort: "low")
        let chosen = try pins()
        log.check("RPH4 a chosen company is saved for this model only, with the effort",
                  slow.state == .applied && chosen[preset.id]?.hosts == ["lab-slow"] && chosen[preset.id]?.by == .user
                  && chosen.filter { $0.key != preset.id } == others && saved(preset.id)["host"] as? String == "lab-slow"
                  && KeychainHelper.load(key: KeychainHelper.openRouterReasoningEffortKey) == "low")
        let auto = try await choose("rp-host-auto", "automatic")
        let released = try pins()[preset.id]
        log.check("RPH5 automatic leaves the choice to OpenRouter", auto.state == .applied && released?.hosts == []
                  && released?.by == .user && saved(preset.id)["host"] as? String == "automatic")
        let back = try await choose("rp-host-default", "default")
        let pinned = OpenRouterPinMap.effectivePin(try KeychainHelper.strictSnapshot(), model: preset.id)
        log.check("RPH6 the recommended company can be chosen again", back.state == .applied
                  && saved(preset.id)["host"] as? String == "default" && pinned == [usual])
        try own()
        let other = try await choose("rp-host-own", "lab-choice", model: custom)
        let kept = try KeychainHelper.strictSnapshot()
        log.check("RPH7 a model outside the catalog gets the chosen company too, and stays text-only", other.state == .applied
                  && row(status(), "openrouter")["model"] as? String == custom && saved(custom)["host"] as? String == "lab-choice"
                  && kept[KeychainHelper.textOnlyModelEnabledKey] == "true" && kept[ProviderProfiles.openrouterTextOnlyKey] == "true")

        log.check("RPH8 a company that does not run the model is refused", try await refusal("lab-gone") == "host_unavailable")
        let uncatalogued = try await refusal("default", model: custom)
        log.check("RPH9 no recommended company for a model outside the catalog",
                  saved(custom)["host"] != nil && uncatalogued == "invalid_value")
        asked = []
        let words = try await [refusal("off"), refusal("Lab-Choice"), refusal(""), refusal("lab-choice", provider: "opencode"),
                               refusal("lab-choice", model: "lab/not-offered")]
        log.check("RPH10 a word that is no company, another provider or model never asks OpenRouter",
                  words.allSatisfy { $0 == "invalid_value" } && asked.isEmpty)
        serve([])
        log.check("RPH11 an empty list saves nothing", try await refusal("lab-choice") == "listing_failed")
        OpenRouterProviderPin.fetchOverride = { _, _ in throw OpenRouterProviderPin.FetchError(description: "down", kind: .network) }
        let failed = await SetupAPICore.probe(["kind": "route_hosts", "model": preset.id])
        log.check("RPH12 without an answer nothing is saved", try await refusal("automatic") == "listing_failed"
                  && API.code(failed) == "listing_failed")
        serve([["tag": usual, "provider_name": start[KeychainHelper.openRouterApiKeyKey] ?? ""]])
        log.check("RPH13 a name that repeats a saved key is not shown",
                  API.code(await SetupAPICore.probe(["kind": "route_hosts", "model": preset.id])) == "host_unavailable")
        serve(companies)
        let both = try await choose("rp-host-model", "lab-slow", model: second.id)
        let moved = try KeychainHelper.strictSnapshot()
        let hosts = try pins()
        log.check("RPH14 model and company change together, and the other model keeps its company", both.state == .applied
                  && row(status(), "openrouter")["model"] as? String == second.id && saved(second.id)["host"] as? String == "lab-slow"
                  && hosts[custom]?.hosts == ["lab-choice"] && moved[KeychainHelper.textOnlyModelEnabledKey] == "false")
        // A saved name that the list shows, but that would lead to another address at OpenRouter.
        try ProviderProfiles.saveProfile(.openrouter, apiKey: "rp-router-secret", baseURL: nil,
                                         model: "lab/..", effort: "high", textOnly: false)
        try ProviderProfiles.activate(.openrouter)
        asked = []
        let odd = try await refusal("lab-choice", model: "lab/..")
        log.check("RPH15 a saved model with no company of its own is not looked up", row(status(), "openrouter")["model"] as? String == "lab/.."
                  && saved("lab/..").isEmpty && odd == "invalid_value" && asked.isEmpty)
        // Somebody pasted a key into the model's name.
        for (name, model) in [("alone", "lab/rp-router-secret"), ("inside a longer name", "lab/x-rp-router-secret-y")] {
            try ProviderProfiles.saveProfile(.openrouter, apiKey: "rp-router-secret", baseURL: nil,
                                             model: model, effort: "high", textOnly: false)
            try ProviderProfiles.activate(.openrouter)
            asked = []
            let looked = await SetupAPICore.probe(["kind": "route_hosts", "model": model])
            let refused = try await refusal("lab-choice", model: model)
            log.check("RPH16 a saved key in the model's name (\(name)) never leaves in a request to OpenRouter",
                      saved(model).isEmpty && looked["ok"] as? Bool != true && refused != nil && asked.isEmpty)
        }
        try KeychainHelper.transaction { $0 = original }
    }

    static func switches(_ log: HostCheckLog, _ local: ProviderServers.Server, _ keyed: ProviderServers.Server) async throws {
        let api = request("rp-use-openai", "openai", "lab-api-model", "default", from: status())
        let ok = API.setupAPI("apply", api)
        let initial = try KeychainHelper.strictSnapshot()
        log.check("RP15 saved API profile can use endpoint default", ok?["ok"] as? Bool == true
                  && initial[KeychainHelper.openAICompatibleApiKeyKey] == "rp-api-secret"
                  && initial[KeychainHelper.openAICompatibleReasoningEffortKey] == nil)
        let named = "server:" + keyed.id
        let use = API.setupAPI("apply", request("rp-use-keyed", named, keyed.model, "low", from: status()))
        let current = try KeychainHelper.strictSnapshot()
        log.check("RP16 stable server id with matching endpoint, key, protocol, media and effort",
                  use?["ok"] as? Bool == true && status()["active"] as? String == named
                  && current[KeychainHelper.openAICompatibleBaseURLKey] == keyed.baseURL
                  && current[KeychainHelper.openAICompatibleApiKeyKey] == keyed.apiKey
                  && current[ProviderProfiles.runtimeProtocolKey] == "responses"
                  && current[ProviderProfiles.runtimeNativeMediaKey] == "false"
                  && ProviderServers.activeServer(current)?.effort == "low")
        let localID = "server:" + local.id
        let keyless = API.setupAPI("apply", request("rp-use-local", localID, local.model, "default", from: status()))
        log.check("RP17 keyless server has a single default", keyless?["ok"] as? Bool == true && status()["active"] as? String == localID)
        let removed = request("rp-use-removed", named, keyed.model, "high", from: status())
        let pending = try await prepare(removed)
        try ProviderServers.remove(keyed.id)
        let after = try KeychainHelper.strictSnapshot()
        let result = await OfflineOwner.writer.commit(pending)
        log.check("RP18 removed server cannot be restored by a prepared switch",
                  result.state == .refused && (try? KeychainHelper.strictSnapshot()) == after)
        guard let go = OpenCodeGo.choices.first(where: { OpenCodeGo.usesResponses($0.id) }) else {
            throw SettingsCommitError.refused("missing Go Responses fixture")
        }
        let edit = request("rp-use-go", "opencode", go.id, "default", from: status())
        let answer = API.setupAPI("apply", edit)
        let stored = try KeychainHelper.strictSnapshot()
        log.check("RP19 Go switches protocol and vision with its model and clears both effort slots",
                  answer?["ok"] as? Bool == true && stored[ProviderProfiles.opencodeModelKey] == go.id
                  && stored[ProviderProfiles.runtimeProtocolKey] == "responses"
                  && stored[KeychainHelper.openAICompatibleApiKeyKey] == "rp-go-secret"
                  && stored[KeychainHelper.textOnlyModelEnabledKey] == (go.textOnly ? "true" : "false")
                  && stored[ProviderProfiles.opencodeReasoningEffortKey] == nil && stored[KeychainHelper.openAICompatibleReasoningEffortKey] == nil)
        let owner = FakeSettingsOwner()
        let writer = SettingsWriter(host: owner)
        owner.busy = true
        let delayed = try await prepare(request("rp-key-race", "openai", "lab-api-model", "default", from: status()))
        let queued = await writer.commit(delayed)
        try KeychainHelper.save(key: ProviderProfiles.openaiApiKeyKey, value: "rp-new-api-secret")
        let rotated = try KeychainHelper.strictSnapshot()
        owner.busy = false
        let stale = await writer.applyStaged(category: "ai")
        log.check("RP19b a waiting activation cannot copy an obsolete key into the runtime slot",
                  queued.state == .pending && stale?.state == .refused && (try? KeychainHelper.strictSnapshot()) == rotated)
        owner.busy = true
        let patient = try await writer.commit(prepare(request("rp-other-saves", "openai", "lab-api-model", "default", from: status())))
        try KeychainHelper.saveBatch([KeychainHelper.structuredUserContextKey: "a new fact", KeychainHelper.jinaApiKeyKey: "rp-reader"])
        owner.busy = false
        let kept = await writer.applyStaged(category: "ai")
        let chosen = try KeychainHelper.strictSnapshot()
        log.check("RP19c a waiting choice is taken although memories and a tool's key were saved meanwhile",
                  patient.state == .pending && kept?.state == .applied && chosen[ProviderProfiles.activeProfileKey] == "openai"
                  && chosen[KeychainHelper.structuredUserContextKey] == "a new fact" && chosen[KeychainHelper.jinaApiKeyKey] == "rp-reader")
        try KeychainHelper.transaction { $0 = rotated }
    }

    static func legacy(_ log: HostCheckLog, _ login: SubscriptionAuthStore) async throws {
        let original = try Data(contentsOf: login.file)
        let generation = try login.read()?.generation
        let body = request("rp-legacy-use", "chatgpt", target, "max", from: status())
        let answer = API.setupAPI("apply", body)
        let after = try KeychainHelper.strictSnapshot()
        log.check("RP20 legacy switch binds the same login, activates and edits both model and effort slots",
                  answer?["ok"] as? Bool == true && after[ProviderProfiles.activeProfileKey] == "chatgpt"
                  && after[ProviderProfiles.subscriptionModelKey] == target && after[KeychainHelper.openAICompatibleModelKey] == target
                  && after[ProviderProfiles.subscriptionEffortKey] == "max" && after[KeychainHelper.openAICompatibleReasoningEffortKey] == "max"
                  && after[KeychainHelper.openAICompatibleApiKeyKey] == generation && after[ChatGPTRoute.routeKey] == nil
                  && (try? Data(contentsOf: login.file)) == original)
        let clear = API.setupAPI("apply", request("rp-legacy-clear", "chatgpt", target, "default", from: status()))
        let cleared = try KeychainHelper.strictSnapshot()
        let replay = API.setupAPI("apply", body)
        log.check("RP21 endpoint default and replay of the earlier request after another edit",
                  clear?["ok"] as? Bool == true && cleared[ProviderProfiles.subscriptionEffortKey] == nil
                  && cleared[KeychainHelper.openAICompatibleReasoningEffortKey] == nil && replay?["duplicate"] as? Bool == true
                  && replay?["state"] as? String == "applied" && (try? KeychainHelper.strictSnapshot()) == cleared)
        let edit = try await prepare(request("rp-legacy-race", "chatgpt", target, "low", from: status()))
        guard var state = try login.read() else { throw SettingsCommitError.refused("missing lab login") }
        state.startPending(UUID().uuidString)
        try login.write(state)
        let result = await OfflineOwner.writer.commit(edit)
        log.check("RP22 login pending after preparation blocks an active legacy edit",
                  result.state == .refused && row(status(), "chatgpt").isEmpty && (try? KeychainHelper.strictSnapshot()) == cleared)
        state.clearPending()
        try login.write(state)
        let guarded = try await prepare(request("rp-account-race", "chatgpt", target, "high", from: status()))
        var other = state
        other.credential?.account = "rp-other-account"
        try login.write(other)
        let changed = await OfflineOwner.writer.commit(guarded)
        log.check("RP22b an account mismatch refuses even with the same generation",
                  changed.code == "conflict" && (try? KeychainHelper.strictSnapshot()) == cleared)
        try login.write(state)
    }

    static func official(_ log: HostCheckLog) async throws {
        let store = SIWCStore.resolved()
        let paths = SIWCSelftest.hostPaths(StoragePaths.dataRoot, stores: [store.directory])
        let client = "oaiappRoutePicker"
        let legacyFile = SubscriptionAuthStore().file
        let legacyBytes = try Data(contentsOf: legacyFile)
        try await SIWCSelftest.signIn(store, paths, clientId: client, new: true, tokens: SIWCSelftest.tokens("picker"))
        let setup = try SIWCSettings.prepareActivation(store: store, clientId: client, model: retired, effort: "max",
                                                        textOnly: true, origin: "selftest", acceptPending: false)
        let activated = await OfflineOwner.writer.commit(setup)
        guard activated.state == .applied else { throw SettingsCommitError.refused("official fixture activation") }
        try ProviderProfiles.activate(.openai)
        let tokens = try Data(contentsOf: store.tokenFile)
        let registrations = try Data(contentsOf: store.registrationsFile)
        let picker = status()
        let original = try KeychainHelper.strictSnapshot()
        let text = PreparedChange.jsonText(picker) ?? ""
        log.check("RP23 inactive official profile uses its own saved effort and keeps identity private",
                  row(picker, "chatgpt")["effort"] as? String == "max" && row(picker, "chatgpt")["model"] as? String == retired
                  && !text.contains("synthetic-") && !text.contains(client) && !text.contains("user-sub"))
        let owner = FakeSettingsOwner()
        let writer = SettingsWriter(host: owner)
        let oldEnforcement = ProviderReadiness.enforcesRemovalForTesting
        ProviderReadiness.enforcesRemovalForTesting = true
        defer { ProviderReadiness.enforcesRemovalForTesting = oldEnforcement }
        owner.busy = true
        let body = request("rp-official-use", "chatgpt", target, "low", from: picker)
        let edit = try await prepare(body)
        let result = await writer.commit(edit)
        let pending = try String(contentsOf: SettingsPendingStore.url, encoding: .utf8)
        let duplicate = API.setupAPI("apply", body)
        log.check("RP24 one guarded waiting change, token-free and replayable by the same ticket",
                  result.state == .pending && result.ticket != nil && edit.siwc?.kind == .reactivate
                  && !pending.contains("synthetic-") && !pending.contains("synthetic.id.") && !pending.contains("rp-new-api-secret")
                  && duplicate?["ticket"] as? String == result.ticket && duplicate?["duplicate"] as? Bool == true
                  && (try? KeychainHelper.strictSnapshot()) == original)
        owner.busy = false
        let applied = await writer.applyStaged(category: "ai")
        let current = try KeychainHelper.strictSnapshot()
        let settled = API.setupAPI("result", ["request_id": edit.id])
        log.check("RP25 idle activates only the selected account with its runtime and saved settings",
                  applied?.state == .applied && settled?["state"] as? String == "applied" && owner.reconciles.last?.routeChanged == true
                  && current[ChatGPTRoute.siwcIdentityKey] == original[ChatGPTRoute.siwcIdentityKey]
                  && current[ChatGPTRoute.siwcGenerationKey] == original[ChatGPTRoute.siwcGenerationKey]
                  && current[ChatGPTRoute.siwcModelKey] == target && current[ChatGPTRoute.siwcEffortKey] == "low"
                  && current[KeychainHelper.openAICompatibleModelKey] == target && current[KeychainHelper.openAICompatibleReasoningEffortKey] == "low"
                  && current[KeychainHelper.textOnlyModelEnabledKey] == "true" && current[KeychainHelper.openAICompatibleApiKeyKey] == nil
                  && (try? ChatGPTRoute.currentSource(stored: current))?.clientId == client)
        let clear = API.setupAPI("apply", request("rp-official-clear", "chatgpt", target, "default", from: status()))
        let cleared = try KeychainHelper.strictSnapshot()
        log.check("RP26 offline official edit clears both effort slots and leaves both sign-ins byte-identical",
                  clear?["ok"] as? Bool == true && cleared[ChatGPTRoute.siwcEffortKey] == nil
                  && cleared[KeychainHelper.openAICompatibleReasoningEffortKey] == nil
                  && SIWCSelection.legacySelectionKeys.allSatisfy { cleared[$0] == nil }
                  && (try? Data(contentsOf: legacyFile)) == legacyBytes && (try? Data(contentsOf: store.tokenFile)) == tokens
                  && (try? Data(contentsOf: store.registrationsFile)) == registrations)
        let failedEdit = try await prepare(request("rp-official-fail", "chatgpt", target, "medium", from: status()))
        let oldFailure = KeychainHelper._testFailWrites
        KeychainHelper._testFailWrites = true
        let failed = await writer.commit(failedEdit)
        KeychainHelper._testFailWrites = oldFailure
        log.check("RP27 failed settings write has no partial login or route effect",
                  failed.state == .error && (try? KeychainHelper.strictSnapshot()) == cleared
                  && (try? Data(contentsOf: store.tokenFile)) == tokens && (try? Data(contentsOf: store.registrationsFile)) == registrations)
        owner.busy = true
        let cancelEdit = try await prepare(request("rp-official-cancel", "chatgpt", target, "high", from: status()))
        let waiting = await writer.commit(cancelEdit)
        let cancelled = API.setupAPI("cancel", ["ticket": waiting.ticket ?? ""])
        log.check("RP28 cancelling a waiting edit keeps the old settings", waiting.state == .pending
                  && cancelled?["state"] as? String == "cancelled" && (try? KeychainHelper.strictSnapshot()) == cleared)
        let race = request("rp-official-race", "chatgpt", target, "high", from: status())
        let delayed = try await prepare(race)
        let staged = await writer.commit(delayed)
        try SIWCSelftest.rewriteBound(store, client) { $0.generation = UUID().uuidString }
        owner.busy = false
        let stale = await writer.applyStaged(category: "ai")
        log.check("RP29 a changed official generation invalidates a queued edit and its old basis",
                  staged.state == .pending && stale?.state == .refused && stale?.code == "conflict"
                  && RoutePicker.snapshot(cleared).basis != ((race["route_picker"] as? Object)?["basis"] as? String)
                  && (try? KeychainHelper.strictSnapshot()) == cleared)
        try SIWCSelftest.rewriteBound(store, client) { $0.requiresLogin = true }
        log.check("RP30 no fallback to the still signed-in legacy account", row(status(), "chatgpt").isEmpty)
        try await corrections(log, store: store, client: client)
    }
}
