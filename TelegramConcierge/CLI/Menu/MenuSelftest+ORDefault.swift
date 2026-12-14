import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Owner request 2026-10-15: new users are steered to OpenRouter (not the
/// ChatGPT subscription); the setup says the default model is DeepSeek V4.1
/// Flash 1214 with Cloudflare suggested, and a NEW OpenRouter setup is pinned to
/// `cloudflare` after the `/orprovider` host-list check. Existing installs,
/// their provider, model and any stored pin are never changed blindly.
/// Round 2 (Codex 2026-10-15): every OpenRouter save goes through ONE
/// model/pin rule (`OpenRouterProviderPin.reconcile`) committed in the same
/// locked write as the model; conditional pin writes read their condition
/// under the store lock; a default host that can't be confirmed is said.
@MainActor
extension MenuSelftestContext {

    func lastOpenRouterSection(_ w: MenuFakeWorld) -> [String: Any] {
        (w.applied.last { ($0["provider"] as? [String: Any])?["profile"] as? String == "openrouter" }?["provider"] as? [String: Any]) ?? [:]
    }

    func orEntry(_ w: MenuFakeWorld, _ model: String) -> OpenRouterPinMap.Entry? {
        OpenRouterPinMap.state(w.snap.orStore).map?.models[model]
    }

    func presetRows(_ wf: MenuWorkflow) -> [[String: Any]] { ai(wf)["openrouter_presets"] as? [[String: Any]] ?? [] }

    /// Seed a configured, active OpenRouter lane on `model`.
    func orLane(_ w: MenuFakeWorld, model: String = MenuWorkflow.openRouterDefaultModel) {
        w.snap.providers["openrouter"] = MenuSnapshot.Provider(configured: true, model: model, effort: "high", keyMasked: "sk-or…cdef")
        w.snap.activeProfile = "openrouter"
        w.syncOR()
    }

    func openRouterDefault() async {
        let haiku = "anthropic/claude-haiku-5.5", luna = "openai/gpt-6-luna", ds1214 = "deepseek/deepseek-v4.1-flash-1214", ds1017 = "deepseek/deepseek-v4.1-flash-1017"
        let plain = "deepseek/deepseek-v4.1-flash"
        // 1. Fresh install: OpenRouter recommended; the picker lists the presets in order with their host state.
        do {
            let w = world()
            let wf = await make(w)
            let rows = presetRows(wf)
            check("or-picker: a fresh install recommends OpenRouter and names the default model and host",
                  ai(wf)["lane"] as? String == "openrouter" && ai(wf)["recommended_lane"] as? String == "openrouter"
                  && ai(wf)["openrouter_default"] as? String == ds1214
                  && ai(wf)["openrouter_default_label"] as? String == "DeepSeek V4.1 Flash 1214"
                  && ai(wf)["openrouter_default_host"] as? String == "Cloudflare"
                  && (ai(wf)["openrouter_pin"] as? [String]) == [])
            check("or-picker: only 1214 and 1017 in order, with their own hosts",
                  rows.compactMap { $0["id"] as? String } == [ds1214, ds1017]
                  && rows.compactMap { $0["label"] as? String } == ["DeepSeek V4.1 Flash 1214", "DeepSeek V4.1 Flash 1017"]
                  && rows.compactMap { $0["host_state"] as? String } == ["auto_will_pin", "auto_will_pin"]
                  && rows.compactMap { $0["hosts"] as? [String] } == [["Cloudflare"], ["Together"]], "\(rows)")
            let known = ai(wf)["openrouter_known"] as? [[String: Any]] ?? []
            check("or-picker: the browser recognizes every preset by ID, label, vision and host",
                  known.count == OpenRouterPresets.known.count && zip(known, OpenRouterPresets.known).allSatisfy { row, preset in
                      row["id"] as? String == preset.id && row["label"] as? String == preset.label
                          && row["vision"] as? Bool == true && row["auto_host"] as? String == preset.autoHostName
                  }, "\(known)")

            // 2. First setup → the default preset's host, with the host list and the page's basis.
            let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
            let sec = lastOpenRouterSection(w)
            check("or-picker: the first setup asks for the preset host, hands over the host list and the expected basis",
                  ok(r) && sec["model"] as? String == MenuWorkflow.openRouterDefaultModel && sec["preset_host_pin"] as? Bool == true
                  && (sec["expected_basis"] as? [String: Any])?["map"] as? String == "absent"
                  && (sec["host_listing"] as? [String: Any])?["model"] as? String == MenuWorkflow.openRouterDefaultModel
                  && orEntry(w, MenuWorkflow.openRouterDefaultModel) == .init(hosts: ["cloudflare"], by: .preset, at: orEntry(w, MenuWorkflow.openRouterDefaultModel)?.at ?? "")
                  && (ai(wf)["openrouter_pin"] as? [String]) == ["cloudflare"], "\(sec) \(w.snap.orStore)")
            check("or-picker: the confirmation says where it runs", msg(r).contains("on Cloudflare") && msg(r).contains("pinned automatically"))
            let orEfforts = (((ai(wf)["providers"] as? [String: Any])?["openrouter"] as? [String: Any])?["efforts"] as? [String]) ?? []
            check("or-picker D11: the menu offers max on OpenRouter", orEfforts == ["low", "medium", "high", "max"], "\(orEfforts)")

            // 3. Haiku preset: Google Vertex (base slug covers the regions); presets are sent as vision.
            w.orHosts[haiku] = ["google-vertex/global", "anthropic", "google-vertex/europe"]
            var r2 = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": haiku, "text_only": true])
            check("or-picker: picking Claude Haiku 5.5 pins google-vertex automatically (all regions) and sends it as a vision model",
                  ok(r2) && orEntry(w, haiku)?.hosts == ["google-vertex"] && orEntry(w, haiku)?.by == .preset
                  && lastOpenRouterSection(w)["text_only"] as? Bool == false && msg(r2).contains("Google Vertex"), msg(r2))

            // 4. Per-model memory: Haiku → automatic (toggle), switch to DeepSeek (Cloudflare kept), back → still automatic.
            r2 = await act(wf, ["action": "provider_host", "model": haiku, "choice": "automatic"])
            check("or-picker: the menu toggle records 'let OpenRouter choose' for Haiku",
                  ok(r2) && orEntry(w, haiku)?.hosts == [] && orEntry(w, haiku)?.by == .user
                  && (w.orPinRequests.last?["expected_basis"] as? [String: Any]) != nil, msg(r2))
            w.orHostAsks = []
            r2 = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": MenuWorkflow.openRouterDefaultModel])
            check("or-picker: back on DeepSeek V4.1 Flash its own host (Cloudflare) is restored",
                  ok(r2) && (ai(wf)["openrouter_pin"] as? [String]) == ["cloudflare"], "\(w.snap.orStore)")
            w.orHostAsks = []
            r2 = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": haiku])
            check("or-picker: A→B→A — Haiku comes back with its remembered automatic choice, no host list read, no preset override",
                  ok(r2) && orEntry(w, haiku)?.hosts == [] && (ai(wf)["openrouter_pin"] as? [String]) == [] && w.orHostAsks.isEmpty
                  && (ai(wf)["openrouter_current_host"] as? [String: Any])?["host_state"] as? String == "user_automatic")
            // 5. "Briglia's host" toggle = reset to the preset.
            r2 = await act(wf, ["action": "provider_host", "model": haiku, "choice": "default"])
            check("or-picker: the 'Briglia's host' toggle re-applies Google Vertex and shows the committed outcome",
                  ok(r2) && orEntry(w, haiku)?.hosts == ["google-vertex"] && orEntry(w, haiku)?.by == .preset && msg(r2).contains("Google Vertex"), msg(r2))
            // 6. Other model: no automatic host; the vision choice is kept.
            r2 = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": "moonshotai/kimi-k3", "text_only": true])
            check("or-picker: another model gets no automatic host and keeps the page's vision choice",
                  ok(r2) && orEntry(w, "moonshotai/kimi-k3") == nil && (ai(wf)["openrouter_pin"] as? [String]) == []
                  && lastOpenRouterSection(w)["text_only"] as? Bool == true)
            // 6b. (0.2.80) A listed model's id typed under "Other" is that
            // preset, whatever vision choice the request carries (here
            // text-only): the new GPT-6.3 Astra requests its OpenAI host, as
            // the list's own choice does, and sees images. (An existing
            // preset typed the same way: step 7, GPT-6 Luna.)
            w.orHosts["openai/gpt-6.3-astra"] = ["openai", "azure"]
            r2 = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": "openai/gpt-6.3-astra", "text_only": true])
            check("or-picker: GPT-6.3 Astra typed as another model, sent text-only, is handled as its preset: the OpenAI host pinned by the preset rule, images on",
                  ok(r2) && orEntry(w, "openai/gpt-6.3-astra")?.hosts == ["openai"] && orEntry(w, "openai/gpt-6.3-astra")?.by == .preset
                  && lastOpenRouterSection(w)["text_only"] as? Bool == false, msg(r2))
            // 7. Luna: OpenAI's standard endpoint, never the flex tier (listing tier-first, no metadata → suffix rule).
            w.orHosts[luna] = ["openai/flex", "openai/fast", "azure", "openai"]
            r2 = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": luna])
            check("or-picker: GPT-6 Luna pins openai (the base slug excludes openai/flex and openai/fast)",
                  ok(r2) && orEntry(w, luna)?.hosts == ["openai"] && msg(r2).contains("OpenAI"), msg(r2))
            w.orHosts[plain] = ["deepinfra/fp8", "together"]
            r2 = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": plain])
            check("or-picker: the undated DeepSeek V4.1 Flash keeps its automatic Together host",
                  ok(r2) && orEntry(w, plain)?.hosts == ["together"] && orEntry(w, plain)?.by == .preset && (ai(wf)["openrouter_pin"] as? [String]) == ["together"], msg(r2))
        }

        do {
            let w = world()
            let saved = "opaque-browser-key-0283"
            w.good["openrouter"] = saved
            orLane(w)
            let wf = await make(w)
            for lang in ["en", "it"] {
                await act(wf, ["action": "lang", "lang": lang])
                for input in ["sk-or-misplaced-0283", saved, "<\(saved)>"] {
                    let r = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": input])
                    check("or-picker: credentials stop before any probe or echo (\(lang))",
                          !ok(r) && msg(r) == (lang == "it" ? "Sembra una chiave, non il nome di un modello." : "That looks like a key, not a model name.")
                          && !json(r).contains(input) && !json(r).contains(saved)
                          && w.probes.isEmpty && w.orHostAsks.isEmpty && w.applied.isEmpty)
                }
            }
        }

        for (model, label) in [(haiku, "Claude Haiku 5.5"), ("vendor/custom", "vendor/custom")] {
            let w = world()
            let textOnly = model == "vendor/custom"
            w.snap.providers["openrouter"] = MenuSnapshot.Provider(textOnly: textOnly)
            w.snap.orStore[KeychainHelper.openRouterModelKey] = model
            w.snap.orStore[ProviderProfiles.openrouterTextOnlyKey] = String(textOnly)
            let wf = await make(w)
            check("or-picker: a missing key leaves the stored model visible before saving",
                  aiProvider(wf, "openrouter")["configured"] as? Bool == false
                  && ai(wf)["openrouter_stored_label"] as? String == label
                  && w.snap.orStore[KeychainHelper.openRouterModelKey] == model)
            let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
            check("or-picker: adding the missing key keeps \(model) and its vision setting through activation",
                  ok(r) && lastOpenRouterSection(w)["model"] as? String == model
                  && lastOpenRouterSection(w)["text_only"] as? Bool == textOnly
                  && w.snap.orStore[KeychainHelper.openRouterModelKey] == model
                  && aiProvider(wf, "openrouter")["text_only"] as? Bool == textOnly
                  && w.snap.orStore[ProviderProfiles.openrouterTextOnlyKey] == String(textOnly)
                  && w.snap.orStore[KeychainHelper.textOnlyModelEnabledKey] == String(textOnly))
        }

        await openRouterKeyRecovery(ds1214: ds1214)
        await openRouterProbeTable()

        // 8. A preset whose host can't be confirmed: automatic, SAID (EN + IT); unreadable list too.
        for (label, configure) in [("Cloudflare no longer serves the model", { (w: MenuFakeWorld) in w.orHosts[MenuWorkflow.openRouterDefaultModel] = ["novita/fp8"] }),
                                   ("the host list can't be read", { (w: MenuFakeWorld) in w.orHostsFail = true })] {
            let w = world()
            configure(w)
            let wf = await make(w)
            let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
            check("or-picker: no pin when \(label), the confirmation says Cloudflare couldn't be selected, retry offered",
                  ok(r) && ai(wf)["active"] as? String == "openrouter" && w.snap.openRouterPin.isEmpty
                  && orEntry(w, MenuWorkflow.openRouterDefaultModel) == nil
                  && msg(r).contains("Cloudflare couldn\u{2019}t be selected") && msg(r).contains("OpenRouter chooses the host"), msg(r))
        }
        do {
            let w = world()
            w.orHostsFail = true
            let wf = await make(w)
            await act(wf, ["action": "lang", "lang": "it"])
            let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
            check("or-picker: the Italian confirmation says Cloudflare couldn't be chosen",
                  ok(r) && msg(r).contains("Non è stato possibile scegliere Cloudflare") && msg(r).contains("lo sceglie OpenRouter"))
        }

        // 9. Stale basis: another writer decides the destination's host while the page reads the list → refused, nothing written.
        do {
            let w = world()
            orLane(w)
            let wf = await make(w)
            w.orHosts[haiku] = ["google-vertex/global"]
            w.duringORListing = {
                var store = w.snap.orStore
                _ = try? OpenRouterProviderPin.applyHostChoice(&store, model: haiku, choice: .pin(["anthropic"]),
                                                               listing: nil, expected: OpenRouterPinMap.RoutingBasis.of(store), now: Date())
                w.snap.orStore = store
            }
            let before = w.snap.orStore
            let r = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": haiku])
            w.duringORListing = nil
            check("or-picker: a host decision written elsewhere during the page's host check makes the save stale; the newer choice stays",
                  !ok(r) && msg(r) == wf.staleMessage && orEntry(w, haiku)?.hosts == ["anthropic"]
                  && w.snap.providers["openrouter"]?.model == MenuWorkflow.openRouterDefaultModel && before != w.snap.orStore, msg(r))
        }

        // 10. Unreadable map: model save works with the warning; with an old pin pending, a model change is refused.
        do {
            let w = world()
            orLane(w)
            w.snap.orStore[OpenRouterPinMap.storageKey] = "{broken"
            let wf = await make(w)
            check("or-picker: an unreadable map shows the 'corrupt' host state", (ai(wf)["openrouter_current_host"] as? [String: Any])?["host_state"] as? String == "corrupt")
            let r = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": haiku])
            check("or-picker: a model save with unreadable hosts still works and says routing is automatic",
                  ok(r) && msg(r).contains("unreadable") && w.snap.orStore[OpenRouterPinMap.storageKey] == "{broken", msg(r))
        }
        do {
            let w = world()
            orLane(w)
            w.snap.orStore[OpenRouterPinMap.storageKey] = "{broken"
            w.snap.orStore[OpenRouterPinMap.legacyKey] = "together"
            let wf = await make(w)
            let r = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": haiku])
            check("or-picker: with an old pin that couldn't be migrated, switching model is refused with guidance (EN)",
                  !ok(r) && msg(r).contains("old host pin") && w.snap.providers["openrouter"]?.model == MenuWorkflow.openRouterDefaultModel, msg(r))
        }

        // 11. Every OpenRouter save carries host_listing (list or skip) and the expected basis.
        do {
            let w = world()
            let wf = await make(w)
            _ = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
            _ = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": haiku])
            _ = await act(wf, ["action": "effort", "effort": "medium"])
            _ = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]! + "-alt"])
            let sections = w.applied.compactMap { $0["provider"] as? [String: Any] }.filter { $0["profile"] as? String == "openrouter" }
            check("or-picker: every menu OpenRouter save (key, model, effort) carries host_listing and expected_basis",
                  sections.count == 4 && sections.allSatisfy { $0["host_listing"] is [String: Any] && $0["expected_basis"] is [String: Any] },
                  "\(sections.map { ($0["host_listing"] != nil, $0["expected_basis"] != nil) })")
        }
        do {
            let w = world()
            orLane(w, model: plain)
            w.snap.providers["opencode"] = MenuSnapshot.Provider(configured: true, model: OpenCodeGo.defaultModel, effort: "high", keyMasked: "oc…cdef")
            w.snap.activeProfile = "opencode"
            w.snap.openAIMasked = "sk-…ghij"
            w.syncOR()
            var store = w.snap.orStore
            _ = try? OpenRouterProviderPin.applyHostChoice(&store, model: plain, choice: .pin(["together"]), listing: nil,
                                                           expected: OpenRouterPinMap.RoutingBasis.of(store), now: Date())
            w.snap.orStore = store
            let wf = await make(w)
            func showsSavedChoice() -> Bool {
                let rows = presetRows(wf)
                return rows.compactMap { $0["id"] as? String } == [ds1214, ds1017, plain]
                    && rows.last?["label"] as? String == "DeepSeek V4.1 Flash"
                    && rows.last?["hosts"] as? [String] == ["Together"] && rows.last?["host_state"] as? String == "user_host"
                    && (ai(wf)["openrouter_current_host"] as? [String: Any])?["model"] as? String == plain
            }
            check("or-picker: the saved retired model and its host are shown while OpenCode is active",
                  ai(wf)["active"] as? String == "opencode" && showsSavedChoice())
            let r = await act(wf, ["action": "provider_use", "profile": "openrouter"])
            check("or-picker: returning to OpenRouter keeps the selected retired model and host",
                  ai(wf)["active"] as? String == "openrouter" && showsSavedChoice())
            let sec = lastOpenRouterSection(w)
            check("or-picker: switching to the saved OpenRouter lane hands setup-api an explicit skip, the model's host kept",
                  ok(r) && (sec["host_listing"] as? [String: Any])?["skip"] as? Bool == true && w.snap.openRouterPin == ["together"] && w.orHostAsks.isEmpty, "\(sec)")
        }
        // 0.2.65: an existing install on the undated V4.1 Flash (0.2.54–0.2.64 default) is not moved to 1017.
        do {
            let w = world()
            orLane(w, model: plain)
            var store = w.snap.orStore
            _ = try? OpenRouterProviderPin.applyHostChoice(&store, model: plain, choice: .pin(["together"]), listing: nil,
                                                           expected: OpenRouterPinMap.RoutingBasis.of(store), now: Date())
            w.snap.orStore = store
            let before = w.snap.orStore
            let wf = await make(w)
            let opened = w.applied.isEmpty && w.orHostAsks.isEmpty && w.snap.orStore == before
            // Even a client resending the setup default on key replacement
            // must keep the profile's model.
            let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]! + "-alt", "model": ds1214])
            let sec = lastOpenRouterSection(w)
            check("or-default 0.2.65: an existing install on the undated V4.1 Flash keeps model and Together pin (menu opened, key replaced)",
                  opened && ok(r) && sec["model"] as? String == plain && w.snap.providers["openrouter"]?.model == plain
                  && orEntry(w, plain)?.hosts == ["together"] && orEntry(w, ds1017) == nil && orEntry(w, ds1214) == nil
                  && (ai(wf)["openrouter_pin"] as? [String]) == ["together"], "\(sec) \(w.snap.orStore)")
        }
        // Existing installs on other providers are untouched.
        do {
            let w = world()
            w.snap.chatgpt = .signedIn(active: true, model: "gpt-6.1-sol", effort: "high", generation: "g1")
            w.snap.activeProfile = "chatgpt"
            let wf = await make(w)
            check("or-picker: an install on ChatGPT stays on ChatGPT, nothing written", ai(wf)["lane"] as? String == "chatgpt"
                  && ai(wf)["active"] as? String == "chatgpt" && w.applied.isEmpty && w.orHostAsks.isEmpty)
        }

        // 8. (The browser Quick Setup's request parser and save plan were retired in
        // 0.2.67; the terminal quick setup drives this same menu flow — see
        // __quicksetup-selftest section 19.)

        // 9. The real setup-api path (isolated XDG roots set by the battery).
        await typedOpenRouterPresets()
        await setupAPIPinChecks()
    }

    private func openRouterKeyRecovery(ds1214: String) async {
        for (model, lang) in [("nobody/nothing", "en"), ("nobody/nothing", "it"),
                              ("vendor/monkey", "en"), ("vendor/keyword", "en"),
                              ("vendor/retired", "en"), ("vendor/gone", "en"),
                              ("vendor/metadata", "en"), ("vendor/cut", "en")] {
            let w = world()
            w.snap.orStore[KeychainHelper.openRouterModelKey] = model
            w.snap.providers["openrouter"] = MenuSnapshot.Provider(textOnly: true)
            w.snap.orStore[ProviderProfiles.openrouterTextOnlyKey] = "true"
            let wf = await make(w)
            await act(wf, ["action": "lang", "lang": lang])
            let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": w.good["openrouter"]!])
            let expected = lang == "it" ? "La tua chiave funziona, ma \(model) non è più disponibile. Scegli un altro modello."
                                        : "Your key works, but \(model) isn't available any more. Choose another model."
            let section = lastOpenRouterSection(w)
            check("or-picker: a retired model leaves the restored key and picker available (\(model), \(lang))",
                  ok(r) && msg(r) == expected && r["unavailable_model"] as? String == model
                  && w.orProbeModels == [model, ds1214] && section["api_key"] as? String == w.good["openrouter"]
                  && section["model"] as? String == model && section["text_only"] as? Bool == true
                  && OpenRouterPinMap.effectiveORModel(w.snap.orStore) == model && w.orHostAsks.isEmpty
                  && aiProvider(wf, "openrouter")["configured"] as? Bool == true && !presetRows(wf).isEmpty)
            let change = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": ds1214])
            check("or-picker: an explicit choice after recovery switches models", ok(change) && OpenRouterPinMap.effectiveORModel(w.snap.orStore) == ds1214)
        }
        for model in ["vendor/custom", "vendor/monkey", "vendor/keyword", "vendor/retired",
                      "vendor/body-auth", "vendor/json-auth"] {
            let w = world()
            w.snap.orStore[KeychainHelper.openRouterModelKey] = model
            let wf = await make(w)
            let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": "bad-key"])
            check("or-picker: rejection on the saved or fallback model never saves a key (\(model))",
                  !ok(r) && msg(r).contains("refused this key") && r["unavailable_model"] == nil
                  && w.orProbeModels == (model == "vendor/retired" ? [model, ds1214] : [model])
                  && w.applied.isEmpty && OpenRouterPinMap.effectiveORModel(w.snap.orStore) == model)
        }
    }

    private func openRouterProbeTable() async {
        typealias Failure = MenuWorkflow.OpenRouterProbeFailure
        let statuses: [(Int, Failure)] = [
            (400, .other), (401, .keyError), (402, .other), (403, .keyError),
            (404, .modelUnavailable), (408, .other), (410, .modelUnavailable), (422, .other),
            (429, .other), (500, .other), (502, .other), (503, .other)
        ]
        let model = "vendor/flash", monkey = "vendor/monkey"
        for (status, expected) in statuses {
            let response = HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: status,
                                           httpVersion: nil, headerFields: nil)!
            func classify(_ prefix: Substring, model: String) -> (String, Failure)? {
                guard let reason = Probes.httpFailure(data: Data(prefix.utf8), response: response,
                                                      service: "endpoint", secret: "fixture-key") else { return nil }
                return (reason, MenuWorkflow.openRouterProbeFailure(reason, model: model))
            }
            func body(_ message: String, raw: String? = nil, userID: String? = nil) -> String {
                var error: [String: Any] = ["message": message, "code": status]
                if let raw { error["metadata"] = ["raw": raw] }
                var response: [String: Any] = ["error": error]
                if let userID { response["user_id"] = userID }
                return json(response)
            }
            var variants: [(name: String, model: String, body: String, expected: Failure, checkMenu: Bool)] = [
                ("plain", model, body("Invalid request format"), expected, false),
                ("incidental key", model, body("Unexpected key in request body"), expected, false),
                ("metadata 401", model, body("Provider returned error", raw: "HTTP 401"), expected, false),
                ("metadata 403", model, body("Provider returned error", raw: "HTTP 403"), expected, false),
                ("echoed model", model, body("Request failed for model \(model)"), expected, false),
                ("echoed model containing key", monkey, body("Request failed for model \(monkey)"), expected, false),
                ("user_id", model, body("Request failed", userID: "user_a401b403"), expected, false)
            ]
            if status == 400 || status == 422 {
                let retired = "vendor/retired-instruct-70b-2025-01-15"
                func longBody(_ message: String) -> String {
                    // The production excerpt cuts only the closing quote and brace of user_id.
                    let full = #"{"error":{"code":\#(status),"message":"\#(message)"},"user_id":"user_abcdefghijklmnopqrstuvwxyz0"}"#
                    check("or-picker R12 HTTP \(status) 142-character body for \(message)", full.count == 142)
                    return full
                }
                variants += [
                    ("invalid API key", model, body("Invalid API key"), .keyError, false),
                    ("no auth credentials", model, body("No auth credentials found"), .keyError, status == 422),
                    ("invalid model ID", monkey, body("\(monkey) is not a valid model ID"), .modelUnavailable, false),
                    ("no endpoints", model, body("No endpoints found for \(model)"), .modelUnavailable, status == 422),
                    ("truncated model error", retired, longBody("\(retired) is not a valid model ID"), .modelUnavailable, status == 400),
                    ("truncated auth error", retired, longBody("Missing authentication: \(retired)"), .keyError, false)
                ]
            }
            switch status {
            case 400:
                // Include a literal auth match so this fails if model stripping is removed.
                let echoed = "vendor/authentication-failed-unauthorized"
                variants.append(("echoed auth wording", echoed, "Request failed for model \(echoed)", .other, false))
            case 401:
                variants.append(("model wording", model, body("\(model) is not a valid model"), .keyError, false))
            case 404:
                variants.append(("auth wording", model, body("Invalid API key"), .modelUnavailable, false))
            case 503:
                variants.append(("no endpoints", model, body("No endpoints found"), .other, false))
            default: break
            }
            for variant in variants {
                let label = "or-picker R12 HTTP \(status) \(variant.name)"
                let count = variant.body.count
                guard let (reason, full) = classify(variant.body[...], model: variant.model) else {
                    check("\(label) length \(count) missing HTTP failure", false)
                    continue
                }
                check("\(label) → \(variant.expected.rawValue) at length \(count)",
                      count > 0 && full == variant.expected && reason.hasSuffix(String(variant.body.prefix(140))),
                      "got \(full.rawValue) for \(reason)")

                let lengths = Set(stride(from: 0, through: count, by: count > 300 ? 10 : 1)).union([140, count])
                // Only 400/422 can start with .other before the decisive phrase arrives.
                var mustMatchFull = status != 400 && status != 422
                var failures: [String] = []
                for length in lengths.sorted() {
                    guard let (_, result) = classify(variant.body.prefix(length), model: variant.model) else {
                        failures.append("length \(length) missing HTTP failure")
                        continue
                    }
                    if result == full {
                        mustMatchFull = true
                    } else if mustMatchFull || result != .other {
                        failures.append("length \(length) got \(result.rawValue), full body \(full.rawValue)")
                    }
                }
                check("\(label) truncation sweep (\(lengths.count) lengths)", failures.isEmpty,
                      failures.joined(separator: ", "))

                if variant.checkMenu {
                    let w = world()
                    w.snap.orStore[KeychainHelper.openRouterModelKey] = variant.model
                    w.orProbeFailures[variant.model] = reason
                    let wf = await make(w)
                    let key = w.good["openrouter"]!
                    let r = await act(wf, ["action": "provider_key", "profile": "openrouter", "key": key])
                    if variant.expected == .modelUnavailable {
                        check("\(label) probes the default and saves the key for the original model",
                              ok(r) && r["unavailable_model"] as? String == variant.model
                              && w.orProbeModels == [variant.model, MenuWorkflow.openRouterDefaultModel]
                              && lastOpenRouterSection(w)["api_key"] as? String == key
                              && w.snap.orStore[KeychainHelper.openRouterApiKeyKey] == "set"
                              && OpenRouterPinMap.effectiveORModel(w.snap.orStore) == variant.model)
                    } else {
                        check("\(label) refuses the key without a fallback or a write",
                              !ok(r) && msg(r).contains("refused this key") && w.orProbeModels == [variant.model]
                              && w.applied.isEmpty && w.snap.orStore[KeychainHelper.openRouterApiKeyKey] == nil)
                    }
                    await wf.shutdown()
                }
            }
        }
    }

    private func typedOpenRouterPresets() async {
        let w = world()
        orLane(w)
        let wf = await make(w)
        let picker = OpenRouterPresets.picker
        for preset in OpenRouterPresets.known where !picker.contains(preset) {
            guard let slug = preset.autoHost, let name = preset.autoHostName else {
                check("or-picker: missing suggested host for \(preset.id)", false)
                continue
            }
            w.orHosts[preset.id] = [slug]
            let reply = await act(wf, ["action": "provider_model", "profile": "openrouter", "model": preset.id, "text_only": true])
            let rows = presetRows(wf)
            let entry = orEntry(w, preset.id)
            check("or-picker: typing \(preset.id) keeps vision and pins \(name)",
                  ok(reply) && lastOpenRouterSection(w)["text_only"] as? Bool == false
                  && entry?.by == .preset && entry?.hosts == [slug], msg(reply))
            check("or-picker: only the saved retired choice is appended with its host",
                  rows.compactMap { $0["id"] as? String } == picker.map(\.id) + [preset.id]
                  && rows.last?["label"] as? String == preset.label && rows.last?["host_state"] as? String == "auto_pinned"
                  && rows.last?["hosts"] as? [String] == [name], "\(rows)")
        }
        await wf.shutdown()
    }

    // MARK: setup-api, real store

    private func resetOpenRouter() {
        try? KeychainHelper.saveBatch([KeychainHelper.openRouterApiKeyKey: String?.none, KeychainHelper.openRouterModelKey: String?.none,
                                       OpenRouterProviderPin.storageKey: String?.none, OpenRouterPinMap.storageKey: String?.none,
                                       OpenRouterPinMap.corruptBackupKey: String?.none, ProviderProfiles.openrouterTextOnlyKey: String?.none])
    }

    private func setupAPIPinChecks() async {
        let model = ProviderProfiles.openRouterSetupDefaultModel
        let haiku = "anthropic/claude-haiku-5.5"
        func hostPin(_ r: [String: Any]) -> [String: Any] { r["openrouter_host_pin"] as? [String: Any] ?? [:] }
        func code(_ r: [String: Any]) -> String? { (r["error"] as? [String: Any])?["code"] as? String }
        func provider(_ m: String, key: String? = "sk-or-fixture", extra: [String: Any] = [:]) -> [String: Any] {
            var p: [String: Any] = ["profile": "openrouter", "model": m, "activate": false]
            if let key { p["api_key"] = key }
            p.merge(extra) { _, n in n }
            return ["provider": p]
        }
        func basis() -> [String: Any] { SetupAPICore.basisJSON(OpenRouterPinMap.RoutingBasis.of(KeychainHelper.loadSnapshot())) }
        func entry(_ m: String) -> OpenRouterPinMap.Entry? { OpenRouterPinMap.state(KeychainHelper.loadSnapshot()).map?.models[m] }
        let served: [String: Any] = ["model": model, "endpoints": [["tag": "novita/fp8", "service_tier": NSNull()], ["tag": "cloudflare", "service_tier": NSNull()]]]

        // New setup through setup-api (UT app payload: legacy default_host_pin).
        resetOpenRouter()
        var res = await SetupAPICore.apply(provider(model, extra: ["default_host_pin": true, "host_listing": served, "listing_basis": basis()]))
        check("or-picker api: the UT/Quick Setup payload (default_host_pin) pins Cloudflare on a new setup, legacy token kept",
              res["ok"] as? Bool == true && OpenRouterProviderPin.pinnedSlugs() == ["cloudflare"] && hostPin(res)["result"] as? String == "pinned_default"
              && entry(model)?.by == .preset && KeychainHelper.load(key: KeychainHelper.openRouterModelKey) == model, "\(res)")
        resetOpenRouter()
        res = await SetupAPICore.apply(provider(model, extra: ["preset_host_pin": true, "host_listing": ["model": model, "error": "OpenRouter answered HTTP 503"]]))
        check("or-picker api: an unreadable host list on a new setup writes no pin and warns",
              res["ok"] as? Bool == true && OpenRouterProviderPin.pinnedSlugs().isEmpty && hostPin(res)["result"] as? String == "default_skipped"
              && entry(model) == nil && ((res["warnings"] as? [String]) ?? []).contains { $0.contains("couldn't be selected") })
        res = await SetupAPICore.apply(provider(model, extra: ["preset_host_pin": true, "default_host_pin": false]))
        check("or-picker api: preset_host_pin and default_host_pin disagreeing is refused", code(res) == "invalid_value")
        res = await SetupAPICore.apply(provider(model, extra: ["preset_host_pin": "true"]))
        check("or-picker api: a non-boolean preset_host_pin is refused", code(res) == "invalid_value")

        let ds1017 = "deepseek/deepseek-v4.1-flash-1017"
        for (tag, result) in [("together", "pinned_preset"), ("novita", "preset_skipped")] {
            resetOpenRouter()
            let listing: [String: Any] = ["model": ds1017, "endpoints": [["tag": tag]]]
            res = await SetupAPICore.apply(provider(ds1017, extra: ["preset_host_pin": true, "host_listing": listing, "listing_basis": basis()]))
            check("or-picker api: 1017 reports \(result) with \(tag) listed",
                  res["ok"] as? Bool == true && hostPin(res)["result"] as? String == result
                  && hostPin(res)["host_name"] as? String == "Together", "\(res)")
        }

        // Per-model memory through setup-api, with the host list read by setup-api itself (seam).
        resetOpenRouter()
        var asked: [String] = []
        OpenRouterProviderPin.fetchOverride = { m, _ in
            asked.append(m)
            let tags: [[String: Any]] = m == model ? [["tag": "novita/fp8"], ["tag": "cloudflare"]]
                : m == haiku ? [["tag": "google-vertex/global", "service_tier": NSNull()], ["tag": "anthropic"]] : [["tag": "novita/fp8"]]
            return try JSONSerialization.data(withJSONObject: ["data": ["endpoints": tags.map { $0.merging(["provider_name": $0["tag"]!]) { a, _ in a } }]])
        }
        defer { OpenRouterProviderPin.fetchOverride = nil }
        res = await SetupAPICore.apply(provider(model, extra: ["preset_host_pin": true]))
        res = await SetupAPICore.apply(provider(haiku, key: nil, extra: ["preset_host_pin": true]))
        check("or-picker api: a model change to a preset with no decision pins its own host (Vertex), the first model keeps Cloudflare",
              res["ok"] as? Bool == true && entry(haiku)?.hosts == ["google-vertex"] && entry(model)?.hosts == ["cloudflare"], "\(res)")
        res = await SetupAPICore.apply(["openrouter_pin": ["model": haiku, "choice": "automatic", "expected_basis": basis()]])
        check("or-picker api: openrouter_pin automatic records the explicit choice for that model",
              res["ok"] as? Bool == true && entry(haiku)?.hosts == [] && entry(haiku)?.by == .user && res["openrouter_pin_written"] as? Bool == true)
        _ = await SetupAPICore.apply(provider(model, key: nil, extra: ["preset_host_pin": true]))
        asked = []
        res = await SetupAPICore.apply(provider(haiku, key: nil, extra: ["preset_host_pin": true]))
        check("or-picker api: A→B→A keeps Haiku automatic (no list read, no preset override)",
              res["ok"] as? Bool == true && entry(haiku)?.hosts == [] && OpenRouterProviderPin.pinnedSlugs().isEmpty && asked.isEmpty, "\(asked)")
        // (0.2.80, H.3) openrouter_pin reset_default for a model that is now
        // a preset: with a listing that has the standard OpenAI host, it pins
        // OpenAI; with a listing that fails, no pin.
        for (label, listing) in [("a listing with OpenAI's standard host", ["model": "openai/gpt-6.3-astra", "endpoints": [["tag": "openai", "service_tier": NSNull()], ["tag": "azure", "service_tier": NSNull()]]] as [String: Any]),
                                 ("a listing that failed", ["model": "openai/gpt-6.3-astra", "error": "OpenRouter answered HTTP 503"] as [String: Any])] {
            res = await SetupAPICore.apply(["openrouter_pin": ["model": "openai/gpt-6.3-astra", "choice": "reset_default", "expected_basis": basis(), "host_listing": listing]])
            let pinned = entry("openai/gpt-6.3-astra")?.hosts ?? []
            check("or-picker api (0.2.80): openrouter_pin reset_default for GPT-6.3 Astra with \(label) → \(label.hasPrefix("a listing with") ? "OpenAI pinned by the preset rule" : "no pin")",
                  res["ok"] as? Bool == true && (label.hasPrefix("a listing with") ? pinned == ["openai"] && entry("openai/gpt-6.3-astra")?.by == .preset : pinned.isEmpty),
                  "\(res) \(pinned)")
        }

        // Stale basis on openrouter_pin: refused, nothing written.
        let stale = basis()
        try? OpenRouterProviderPin._testSetPin(["anthropic"])
        let writes = KeychainHelper._testWriteCount
        res = await SetupAPICore.apply(["openrouter_pin": ["model": haiku, "choice": "automatic", "expected_basis": stale]])
        check("or-picker api: an openrouter_pin with an outdated basis is refused as stale; the newer pin stays; no store write",
              code(res) == "stale" && entry(haiku)?.hosts == ["anthropic"] && KeychainHelper._testWriteCount == writes, "\(res)")
        res = await SetupAPICore.apply(["openrouter_pin": ["set_if_unset": ["together"]]])
        check("or-picker api: the old set_if_unset/release_if forms are refused", res["ok"] as? Bool != true)
        res = await SetupAPICore.apply(["openrouter_pin": ["model": haiku, "choice": "pin", "hosts": ["two words"], "expected_basis": basis()]])
        check("or-picker api: a malformed slug is refused", res["ok"] as? Bool != true)
        res = await SetupAPICore.apply(["openrouter_pin": ["model": haiku, "choice": "automatic"]])
        check("or-picker api: openrouter_pin without expected_basis is refused", code(res) == "missing_field")
        // Stale provider save (menu basis) refused.
        res = await SetupAPICore.apply(provider(model, key: nil, extra: ["expected_basis": stale]))
        check("or-picker api: a provider save with an outdated expected_basis is refused as stale", code(res) == "stale")
        // Removal clears map, legacy and backup in the same write.
        try? KeychainHelper.saveBatch([OpenRouterPinMap.legacyKey: "novita", OpenRouterPinMap.corruptBackupKey: "{x"])
        _ = try? ProviderProfiles.activate(.opencode)
        res = await SetupAPICore.apply(["provider": ["profile": "openrouter", "remove": true]])
        let after = KeychainHelper.loadSnapshot()
        check("or-picker api: removing the OpenRouter profile clears the per-model hosts, the legacy pin and the backup",
              res["ok"] as? Bool == true && after[OpenRouterPinMap.storageKey] == nil && after[OpenRouterPinMap.legacyKey] == nil
              && after[OpenRouterPinMap.corruptBackupKey] == nil, "\(res)")
        // Computed activation joins the save: first setup with activate omitted.
        resetOpenRouter()
        try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: String?.none, KeychainHelper.llmProviderKey: String?.none])
        res = await SetupAPICore.apply(["provider": ["profile": "openrouter", "api_key": "sk-or-fixture", "model": model, "preset_host_pin": true,
                                                     "host_listing": served, "listing_basis": basis()]])
        check("or-picker api: first setup with activate omitted activates OpenRouter in the same write as the model and the pin",
              res["ok"] as? Bool == true && ProviderProfiles.activeProfile() == .openrouter
              && KeychainHelper.load(key: KeychainHelper.llmProviderKey) == LLMProvider.openRouter.rawValue && OpenRouterProviderPin.pinnedSlugs() == ["cloudflare"], "\(res)")
        res = await SetupAPICore.apply(["provider": ["profile": "opencode", "api_key": "oc", "model": OpenCodeGo.defaultModel, "preset_host_pin": true, "activate": false]])
        check("or-picker api: preset_host_pin on another profile is refused", res["ok"] as? Bool != true)
        resetOpenRouter()
    }
}
