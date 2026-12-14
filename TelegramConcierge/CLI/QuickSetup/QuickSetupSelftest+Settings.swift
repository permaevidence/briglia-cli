import Foundation

extension SelftestContext {
    @MainActor
    func browserSettings() async throws {
        // This suite shares the isolated selftest process with other sections.
        // Restore its fixture credentials, never the real user's store.
        let storeURL = StoragePaths.configRoot.appendingPathComponent("secrets.json")
        func diskStore() -> [String: String] {
            guard let data = try? Data(contentsOf: storeURL) else { return [:] }
            return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        let original = diskStore()
        defer {
            var restore = Dictionary(uniqueKeysWithValues: diskStore().keys.map { ($0, String?.none) })
            for (key, value) in original { restore[key] = value }
            do { try KeychainHelper.saveBatch(restore) }
            catch { check("settings: restore isolated fixtures", false) }
        }
        let auth = try PageAuthorizer(runner: SetupJobRunner(secrets: [:]))
        let g = await auth.generation
        var env = BrowserSettingsWorkflow.Environment()
        var probes: [[String: Any]] = []
        env.probe = { probes.append($0); return ["ok": true] }
        var available = true, gates = 0, reloads = 0
        env.beginMutation = { if available { gates += 1 }; return available }
        env.endMutation = { gates -= 1 }
        env.reload = { reloads += 1 }
        let settings = BrowserSettingsWorkflow(auth: auth, env: env)
        // The real persistence and activation path runs under the real lease.
        let lease: InstanceLease
        switch InstanceLease.acquire(label: "settings selftest") {
        case .success(let l): lease = l
        case .failure(let e): throw e
        }
        defer { lease.release() }
        try KeychainHelper.save(key: SetupWizard.completeKey, value: "true")
        try KeychainHelper.save(key: KeychainHelper.telegramBotTokenKey, value: "kept-bot")
        func req(_ model: String = "gpt-5.6-luna", key: String? = "test-api-key") -> [String: Any] {
            var v: [String: Any] = ["profile": "openai", "model": model, "effort": "high", "text_only": false, "activate": true]
            if let key { v["api_key"] = key }
            return ["section": "provider", "values": v]
        }
        let unverified = await settings.handle("save", body: req(), generation: g)
        check("settings: direct save without probe refused", unverified.0 == 409 && ProviderProfiles.activeProfile() == nil)
        let verified = await settings.handle("verify", body: req(), generation: g)
        check("settings: exact selected Responses model probed", verified.0 == 200 && probes.last?["kind"] as? String == "responses" && probes.last?["model"] as? String == "gpt-5.6-luna")
        let tampered = await settings.handle("save", body: req("gpt-5.6-sol"), generation: g)
        check("settings: edited model cannot reuse probe", tampered.0 == 409)
        available = false
        let busy = await settings.handle("save", body: req(), generation: g)
        check("settings: running work blocks save, keeps receipt", busy.0 == 409 && busy.1["error"] as? String == "agent_busy")
        let busyPoll = await settings.handle("subscription", body: ["action": "poll", "pending": "fixture"], generation: g)
        check("settings: real account poll reports agent_busy before auth transport", busyPoll.0 == 409 && busyPoll.1["error"] as? String == "agent_busy")
        available = true
        let saved = await settings.handle("save", body: req(), generation: g)
        check("settings: Responses save and activation work under owned lease", saved.0 == 200 && ProviderProfiles.activeProfile() == .openai && ProviderProfiles.configuredModel(.openai) == "gpt-5.6-luna")
        check("settings: live reload completes and gate released", reloads == 1 && gates == 0)
        check("settings: setup flag and Telegram pairing untouched", KeychainHelper.load(key: SetupWizard.completeKey) == "true" && KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey) == "kept-bot")
        check("settings: single-use verification receipt", (await settings.handle("save", body: req(), generation: g)).0 == 409)
        _ = await settings.handle("verify", body: req("gpt-5.6-sol", key: nil), generation: g)
        try KeychainHelper.save(key: ProviderProfiles.openaiApiKeyKey, value: "externally-replaced-key")
        check("settings: kept key changed by another writer invalidates proof", (await settings.handle("save", body: req("gpt-5.6-sol", key: nil), generation: g)).0 == 409)
        _ = await settings.handle("verify", body: req("gpt-5.6-sol", key: nil), generation: g)
        let keptSaved = await settings.handle("save", body: req("gpt-5.6-sol", key: nil), generation: g)
        check("settings: model-only edit retains existing key", keptSaved.0 == 200 && BrowserSettingsWorkflow.key(.openai) == "externally-replaced-key")
        // OpenRouter model change: the destination's host is decided per
        // model; the host list is read through the seam before the gate. A
        // legacy pin equal to the old default host migrates as the default
        // model's preset entry (D9) and doesn't follow the switch. A legacy
        // single pin only exists on installs from 0.2.55 or earlier, whose
        // default was the undated model (D9 is frozen to it).
        // Name the old model explicitly so this stays independent of setup.
        let legacyDefault = "deepseek/deepseek-v4.1-flash"
        let savedORKey = "opaque-browser-key-0283"
        try KeychainHelper.saveBatch([KeychainHelper.openRouterApiKeyKey: savedORKey, KeychainHelper.openRouterModelKey: legacyDefault,
                                      OpenRouterProviderPin.storageKey: "together"])
        var listedBeforeGate: [String] = []
        settings.env.openRouterListing = { store, model, _ in
            listedBeforeGate.append("\(model)|gates=\(gates)")
            guard OpenRouterProviderPin.listingNeeded(store: store, newModel: model, presetHostPin: true) else { return nil }
            return OpenRouterProviderPin.HostListing(model: model, result: .success([OpenRouterProviderPin.Endpoint(providerName: "Novita", tag: "novita/fp8", promptUSDPerM: nil,
                                                     completionUSDPerM: nil, cacheReadUSDPerM: nil, contextLength: nil, uptimeLast30m: nil, status: 0)]))
        }
        var appliedRequests: [[String: Any]] = []
        let realApply = settings.env.apply
        settings.env.apply = { req, cp in appliedRequests.append(req); return await realApply(req, cp) }
        let beforeProbes = probes.count
        for lang in ["en", "it"] {
            settings.env.language = lang
            for input in ["sk-or-misplaced-0283", savedORKey, "<\(savedORKey)>"] {
                let body: [String: Any] = ["section": "provider", "values": ["profile": "openrouter", "model": input]]
                for verb in ["verify", "save"] {
                    let (code, reply) = await settings.handle(verb, body: body, generation: g)
                    let response = String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
                    check("settings: \(verb) refuses credentials before probes or echo (\(lang))",
                          code == 400 && reply["message"] as? String == (lang == "it" ? "Sembra una chiave, non il nome di un modello." : "That looks like a key, not a model name.")
                          && !response.contains(input) && !response.contains(savedORKey)
                          && probes.count == beforeProbes && listedBeforeGate.isEmpty && appliedRequests.isEmpty)
                }
            }
        }
        let haiku = "anthropic/claude-haiku-5.5"
        let orBody: [String: Any] = ["section": "provider", "values": ["profile": "openrouter", "model": haiku, "effort": "high", "text_only": false, "activate": false]]
        _ = await settings.handle("verify", body: orBody, generation: g)
        let orSaved = await settings.handle("save", body: orBody, generation: g)
        let orMap = OpenRouterPinMap.state(KeychainHelper.loadSnapshot()).map
        check("settings: an OpenRouter switch to a preset its host doesn't serve pins nothing, says so, and the old pin stays with the old model",
              orSaved.0 == 200 && OpenRouterProviderPin.pinnedSlugs().isEmpty && (orSaved.1["message"] as? String ?? "").contains("couldn't be selected")
              && orMap?.models[legacyDefault]?.hosts == ["together"]
              && orMap?.models[legacyDefault]?.by == .preset
              && listedBeforeGate == ["\(haiku)|gates=0"], "\(orSaved) \(listedBeforeGate) \(String(describing: orMap))")
        check("settings: the OpenRouter save hands setup-api its host list (no fetch inside the gate)",
              ((appliedRequests.last?["provider"] as? [String: Any])?["host_listing"] as? [String: Any])?["model"] as? String == haiku
              && (appliedRequests.last?["provider"] as? [String: Any])?["preset_host_pin"] as? Bool == true)
        check("settings: the handed-over host list carries the basis read before it (Codex finding 1)",
              ((appliedRequests.last?["provider"] as? [String: Any])?["listing_basis"] as? [String: Any])?["model"] as? String == legacyDefault)
        // A newer explicit choice written while the list was being read is
        // never released by that older list.
        try KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: ProviderProfiles.openRouterSetupDefaultModel])
        let glm = "z-ai/glm-5.3-flash"
        settings.env.openRouterListing = { store, model, _ in
            _ = try? OpenRouterProviderPin.commitHostChoice(model: glm, choice: .pin(["deepinfra"]), listing: nil,
                                                            expected: OpenRouterPinMap.RoutingBasis.of(KeychainHelper.loadSnapshot()))
            return OpenRouterProviderPin.HostListing(model: model, result: .success([OpenRouterProviderPin.Endpoint(providerName: "Together", tag: "together", promptUSDPerM: nil,
                                                     completionUSDPerM: nil, cacheReadUSDPerM: nil, contextLength: nil, uptimeLast30m: nil, status: 0)]))
        }
        let glmBody: [String: Any] = ["section": "provider", "values": ["profile": "openrouter", "model": glm, "effort": "high", "text_only": false, "activate": false]]
        _ = await settings.handle("verify", body: glmBody, generation: g)
        let glmSaved = await settings.handle("save", body: glmBody, generation: g)
        let glmEntry = OpenRouterPinMap.state(KeychainHelper.loadSnapshot()).map?.models[glm]
        check("settings: an older host list never releases a newer user pin written during it",
              glmEntry?.hosts == ["deepinfra"] && glmEntry?.by == .user, "\(glmSaved) \(String(describing: glmEntry))")
        settings.env.apply = realApply
        // Like settings.js, submit the initial model unchanged when restoring a key.
        settings.env.openRouterListing = { _, _, _ in nil }
        func openRouterStatus() async -> [String: Any] {
            let reply = await settings.handle("status", body: [:], generation: g)
            let profiles = reply.1["profiles"] as? [[String: Any]]
            return profiles?.first { $0["id"] as? String == "openrouter" } ?? [:]
        }
        try KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: "vendor/custom", KeychainHelper.openRouterApiKeyKey: nil,
                                      ProviderProfiles.openrouterTextOnlyKey: "true"])
        let partial = await openRouterStatus()
        let initial = partial["model"] as? String ?? ""
        check("settings: a missing OpenRouter key leaves the saved model in the form",
              partial["configured"] as? Bool == false && partial["has_key"] as? Bool == false && initial == "vendor/custom")
        for model in [initial, "vendor/edited"] {
            let values: [String: Any] = ["profile": "openrouter", "model": model, "api_key": "sk-or-restored",
                                         "effort": "high", "text_only": partial["text_only"] as? Bool ?? false, "activate": false]
            let body: [String: Any] = ["section": "provider", "values": values]
            let verified = await settings.handle("verify", body: body, generation: g)
            let result = await settings.handle("save", body: body, generation: g)
            check("settings: restoring a key and explicitly editing the model both honor the displayed value \(model)",
                  verified.0 == 200 && probes.last?["model"] as? String == model && result.0 == 200
                  && ProviderProfiles.configuredModel(.openrouter) == model && BrowserSettingsWorkflow.key(.openrouter) == "sk-or-restored"
                  && ProviderProfiles.textOnly(.openrouter) == true)
        }
        try KeychainHelper.delete(key: KeychainHelper.openRouterModelKey)
        let keyOnly = await openRouterStatus()
        check("settings: a key alone defaults to the implicit Gemini model",
              keyOnly["model"] as? String == OpenRouterPinMap.implicitDefaultModel)
        try KeychainHelper.delete(key: KeychainHelper.openRouterApiKeyKey)
        let fresh = await openRouterStatus()
        check("settings: without a key or model the form offers the setup default",
              fresh["model"] as? String == ProviderProfiles.openRouterSetupDefaultModel)
        let status = settings.status()
        let text = String(data: try JSONSerialization.data(withJSONObject: status), encoding: .utf8)!
        check("settings: status includes all six providers but no keys", (status["profiles"] as? [[String: Any]])?.count == 6 && !text.contains("externally-replaced-key") && !text.contains("kept-bot"))
        let missingKey: [String: Any] = ["section": "provider", "values": ["profile": "custom", "model": "fixture", "base_url": "http://127.0.0.1:1234", "effort": "high"]]
        let missing = await settings.handle("verify", body: missingKey, generation: g)
        check("settings: missing key gives an actionable error", missing.0 == 400 && missing.1["message"] as? String == "Enter an API key.")
        var invalidEffort = missingKey["values"] as! [String: Any]
        invalidEffort["effort"] = "ultra"; invalidEffort["api_key"] = "fixture"
        check("settings: unsupported chat effort rejected", (await settings.handle("verify", body: ["section": "provider", "values": invalidEffort], generation: g)).0 == 400)
        // Fresh Quick Setup already holds its lease. Selecting a Responses
        // provider earlier in that session must not make a later apply reacquire it.
        check("settings: Responses runtime active for fresh-setup lease regression", ProviderProfiles.usesResponses)
        let priorComplete = KeychainHelper.load(key: SetupWizard.completeKey)
        try KeychainHelper.delete(key: SetupWizard.completeKey)
        let freshEnvironment = QuickSetupEnvironment()
        let freshRequest: [String: Any] = ["provider": ["profile": "opencode", "api_key": "fresh-fixture", "model": OpenCodeGo.defaultModel, "effort": "high", "activate": false]]
        let notOwner = await SetupAPICore.apply(freshRequest)
        check("settings: ordinary setup-api still refuses another owner's lease", notOwner["ok"] as? Bool == false)
        let freshApply = await freshEnvironment.apply(freshRequest, {})
        check("settings: fresh Quick Setup applies with Responses active and its own lease", freshApply["ok"] as? Bool == true && ProviderProfiles.configuredModel(.opencode) == OpenCodeGo.defaultModel && ProviderProfiles.activeProfile() == .openai && KeychainHelper.load(key: SetupWizard.completeKey) == nil)
        if let priorComplete { try KeychainHelper.save(key: SetupWizard.completeKey, value: priorComplete) }
        let tool: [String: Any] = ["section": "jina", "values": ["api_key": "new-jina"]]
        _ = await settings.handle("verify", body: tool, generation: g)
        check("settings: independent tool-key save", (await settings.handle("save", body: tool, generation: g)).0 == 200 && KeychainHelper.load(key: KeychainHelper.jinaApiKeyKey) == "new-jina" && ProviderProfiles.activeProfile() == .openai)
        var unknown = req(); unknown["mark_complete"] = true
        check("settings: arbitrary Setup API fields rejected", (await settings.handle("verify", body: unknown, generation: g)).0 == 400)
        var values = req()["values"] as! [String: Any]; values["activate"] = 1
        check("settings: numeric Boolean rejected", (await settings.handle("verify", body: ["section": "provider", "values": values], generation: g)).0 == 400)
        try await browserRecoveryChecks(settings, generation: g)
        // Revocation while the real workflow awaits a probe must not produce
        // a usable receipt, and rotation must await the operation's unwind.
        var release: CheckedContinuation<Void, Never>?
        var entered = false
        settings.env.probe = { _ in entered = true; await withCheckedContinuation { release = $0 }; return ["ok": true] }
        let task = Task { await settings.handle("verify", body: req(), generation: g) }
        while !entered { await Task.yield() }
        let rotation = Task { await auth.rotate() }
        while await auth.generation == g { await Task.yield() }
        release?.resume()
        check("settings: revoked in-flight probe returns unauthorized", (await task.value).0 == 404)
        _ = await rotation.value
        let next = await auth.generation
        check("settings: new session cannot inherit old receipt", (await settings.handle("save", body: req(), generation: next)).0 == 409)
        try KeychainHelper.delete(key: KeychainHelper.jinaApiKeyKey)
        let manager = ConversationManager()
        manager._testSetTriageLane("test", inFlight: true)
        check("settings: real manager refuses active watcher triage", !(await manager.beginBrowserSettingsMutation()))
        manager._testSetTriageLane("test", inFlight: false)
        manager._testSetBrowserSettingsPollIngress(1)
        var gateGranted = false
        let pendingGate = Task { let ok = await manager.beginBrowserSettingsMutation(); gateGranted = ok; return ok }
        while !manager.isRestoringMind { await Task.yield() }
        try await Task.sleep(nanoseconds: 100_000_000)
        check("settings: in-flight channel tick must exit before mutation", !gateGranted)
        manager._testSetBrowserSettingsPollIngress(0)
        check("settings: real idle manager grants gate after ingress drains", await pendingGate.value)
        check("settings: nested memory restore refused while saving", !manager.beginMindRestore())
        let commands = await manager.handleTerminalCommand("/model changed-mid-save")
        check("settings: commands cannot race live reload", commands?.joined().contains("Browser settings") == true)
        manager.endBrowserSettingsMutation()
        check("settings: gate released after save", !manager.isRestoringMind)
    }

    @MainActor
    private func browserRecoveryChecks(_ settings: BrowserSettingsWorkflow, generation g: Int) async throws {
        let prior = settings.env
        defer { settings.env = prior }
        for fixture in OpenRouterRecoveryFixture.cases {
            let w = MenuFakeWorld(toolMarker: tempRoot.appendingPathComponent("settings-recovery"))
            settings.env.probe = { w.probe($0) }
            let key = w.good["openrouter"]!
            let values: [String: Any] = ["profile": "openrouter", "model": fixture.model, "api_key": key,
                                         "effort": "high", "text_only": false, "activate": false]
            let body: [String: Any] = ["section": "provider", "values": values]
            let languages = fixture.outcome == .notice ? ["en", "it"] : ["en"]
            for lang in languages {
                fixture.prepare(w)
                settings.env.language = lang
                w.orProbeModels = []
                w.orProbeKeys = []
                try KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: fixture.model,
                                              KeychainHelper.openRouterApiKeyKey: nil, ProviderProfiles.openrouterTextOnlyKey: "true"])
                let before = KeychainHelper.loadSnapshot()
                let label = "settings recovery \(fixture.label) \(lang)"
                let verified = await settings.handle("verify", body: body, generation: g)
                check("\(label) verification leaves the store untouched", KeychainHelper.loadSnapshot() == before)
                let saved = await settings.handle("save", body: body, generation: g)
                check("\(label) only probes the expected models with the same key", fixture.matchesProbes(w), "\(w.orProbeModels)")
                if fixture.outcome == .notice {
                    let expected = lang == "it"
                        ? "La tua chiave funziona, ma \(fixture.model) non è più disponibile. Scegli un altro modello."
                        : "Your key works, but \(fixture.model) isn't available any more. Choose another model."
                    let rows = saved.1["openrouter_models"] as? [[String: String]]
                    check("\(label) saves the key and keeps vision with the picker",
                          verified.0 == 200 && saved.0 == 200 && saved.1["message"] as? String == expected
                          && saved.1["unavailable_model"] as? String == fixture.model
                          && rows?.compactMap { $0["id"] } == OpenRouterPresets.picker.map(\.id)
                          && BrowserSettingsWorkflow.key(.openrouter) == key && ProviderProfiles.configuredModel(.openrouter) == fixture.model
                          && ProviderProfiles.textOnly(.openrouter) == true)
                } else {
                    let message = verified.1["message"] as? String ?? ""
                    let rejected = fixture.outcome == .rejected
                    check("\(label) reports the last failure and issues no receipt",
                          verified.0 == 400 && saved.0 == 409 && KeychainHelper.loadSnapshot() == before
                          && verified.1["error"] as? String == (rejected ? "key_rejected" : "probe_failed")
                          && message.contains("Try again later.") == (fixture.outcome == .temporary)
                          && message.contains("refused this key") == rejected && (rejected || message.contains(fixture.lastError)))
                }
            }
        }
        let model = "vendor/previous"
        try KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: model, KeychainHelper.openRouterApiKeyKey: nil])
        settings.env.probe = { request in
            if request["model"] as? String == model { return ["ok": false, "reason": "endpoint returned HTTP 404"] }
            return ["ok": true]
        }
        let request: [String: Any] = ["section": "provider", "values": ["profile": "openrouter", "model": model,
                                                                      "api_key": "sk-or-restored", "text_only": false]]
        let verified = await settings.handle("verify", body: request, generation: g)
        try KeychainHelper.save(key: KeychainHelper.openRouterModelKey, value: "vendor/changed")
        let stale = await settings.handle("save", body: request, generation: g)
        check("settings recovery cannot overwrite a model changed after verification",
              verified.0 == 200 && stale.0 == 409 && BrowserSettingsWorkflow.key(.openrouter) == nil
              && KeychainHelper.load(key: KeychainHelper.openRouterModelKey) == "vendor/changed")
    }
}


extension SelftestContext {
    @MainActor
    func browserSettingsShutdown() async throws {
        let lease: InstanceLease
        switch InstanceLease.acquire(label: "settings shutdown fixture") {
        case .success(let value): lease = value
        case .failure(let error): throw error
        }
        let host: BrowserSettingsHost
        do { host = try BrowserSettingsHost(manager: nil, lease: lease) }
        catch { lease.release(); throw error }
        var entered = false, wrote = false
        var release: CheckedContinuation<Void, Never>?
        host.settings.env.probe = { _ in ["ok": true] }
        host.settings.env.apply = { _, checkpoint in
            entered = true
            await withCheckedContinuation { release = $0 }
            do { try checkpoint(); wrote = true; return ["ok": true] }
            catch { return ["ok": false] }
        }
        let request: [String: Any] = ["section": "jina", "values": ["api_key": "shutdown-fixture"]]
        let g = await host.auth.generation
        _ = await host.settings.handle("verify", body: request, generation: g)
        let saving = Task { await host.settings.handle("save", body: request, generation: g) }
        while !entered { await Task.yield() }
        let stopping = Task { await host.stop() }
        while await host.auth.generation == g { await Task.yield() }
        check("settings: shutdown waits for the old callback", !host.stopped)
        var secondStopped = false
        let secondStop = Task { await host.stop(); secondStopped = true }
        try await Task.sleep(nanoseconds: 100_000_000)
        check("settings: overlapping shutdown callers both await settlement", !secondStopped)
        switch InstanceLease.acquire(label: "competing daemon fixture") {
        case .success(let other): check("settings: shutdown retains lease until callback exits", false); other.release()
        case .failure: check("settings: shutdown retains lease until callback exits", true)
        }
        release?.resume()
        check("settings: revoked callback cannot write during shutdown", (await saving.value).0 == 404 && !wrote)
        await stopping.value
        await secondStop.value
        check("settings: server closes after settlement", host.stopped)
        switch InstanceLease.acquire(label: "next daemon fixture") {
        case .success(let other): check("settings: next daemon can acquire lease after settlement", true); other.release()
        case .failure: check("settings: next daemon can acquire lease after settlement", false)
        }
    }
}


extension SelftestContext {
    @MainActor
    func browserSettingsSignals() async throws {
        for secondSignal in [true, false] {
            var release: CheckedContinuation<Void, Never>?
            var entered = false, graceful = 0, forced = 0
            let coordinator = ShutdownSignalCoordinator(graceNanoseconds: secondSignal ? 5_000_000_000 : 30_000_000,
                settle: { entered = true; await withCheckedContinuation { release = $0 } },
                gracefulExit: { graceful += 1 }, forceExit: { forced += 1 })
            coordinator.request()
            while !entered { await Task.yield() }
            check("settings: first signal waits for callback", forced == 0 && graceful == 0)
            if secondSignal { coordinator.request() }
            else {
                // The forced-exit deadline (30 ms here) fires from a background task; a loaded
                // CI runner can schedule it late. Wait for it with a bound instead of a fixed sleep.
                let waitUntil = ProcessInfo.processInfo.systemUptime + 3
                while forced == 0 && ProcessInfo.processInfo.systemUptime < waitUntil { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            check(secondSignal ? "settings: second signal forces exit immediately" : "settings: signal settlement has a bounded deadline", forced == 1 && graceful == 0)
            release?.resume()
            for _ in 0..<20 { await Task.yield() }
            coordinator.request()
            check("settings: late callback and later signals cannot exit twice", forced == 1 && graceful == 0)
        }
        var graceful = 0, forced = 0
        let coordinator = ShutdownSignalCoordinator(graceNanoseconds: 30_000_000,
            settle: {}, gracefulExit: { graceful += 1 }, forceExit: { forced += 1 })
        coordinator.request()
        try await Task.sleep(nanoseconds: 100_000_000)
        check("settings: graceful signal cancels forced-exit deadline", graceful == 1 && forced == 0)
    }
}
