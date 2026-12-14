import BrigliaLink
import Foundation

// Stage S9a groups of `__phone-channel-selftest` (plan §3.9, §14.1 row S9a,
// §15.1 "Keys"): the phone's `key_add`, `key_replace`, `server_save` and
// `server_check` over the real `ConversationManager`, a simulated phone on a
// loopback relay, every check answered by the loopback fake provider. Every
// turn a section starts runs on the local test model.
//
// `manager-keys`: create-only and revisions (at preparation and at the
//   commit, also after waiting for idle), check-then-save, the closed reason
//   codes, applied and pending, the provider's runtime slots.
// `manager-servers`: `server_save` (new, edit, stale, the saved key only to
//   its own address), `server_check` (read-only, models scrubbed).
// `manager-keyreplay`: the request records (resend with an outcome, while in
//   progress, after a restart with "begun" only) and the request's
//   authority after every wait.

/// A request held at a seam until the section releases it.
@MainActor
final class KPHold {
    var entered = false
    var released = false
    func wait() async { entered = true; while !released { try? await Task.sleep(nanoseconds: 40_000_000) } }
}

extension PhoneManagerLab {
    // MARK: Section set-up

    /// The secret store as it was, and no waiting settings.
    func kpClean(_ saved: [String: String]) async {
        await sgRestore(saved)
        try? FileManager.default.removeItem(at: SettingsPendingStore.url)
        try? FileManager.default.removeItem(at: SettingsSupersede.tombstoneURL)
        SettingsSupersede._testForgetInMemory()
        PhoneKeys.afterCheckForTesting = nil
        PhoneKeys.beforeCommitForTesting = nil
        SettingsPendingStore.failWritesForTesting = false
        SettingsWriter.afterSecretsWriteForTesting = nil
        // As a running assistant is: its profiles migrated at its start
        // (a phone request runs the same migration first; a no-op then).
        ProviderProfiles.ensureMigrated()
    }

    /// Shared by the groups: the checks go to the fake provider only.
    func kpReady(_ label: String) -> Bool {
        let ready = fake != nil && DevProbeOverride.base == fake?.base
        log.check("\(label) every check of these sections goes to the loopback fake provider (the development probe base), the OpenRouter host listing is a fake, and no turn runs on a provider",
                  ready, "base \(DevProbeOverride.base ?? "none") fake \(fake?.base ?? "none")")
        return ready
    }

    func kpHold(_ id: String, after check: Bool = true) -> KPHold {
        let hold = KPHold()
        let seam: @MainActor (String) async -> Void = { rid in if rid == id { await hold.wait() } }
        if check { PhoneKeys.afterCheckForTesting = seam } else { PhoneKeys.beforeCommitForTesting = seam }
        return hold
    }

    func kpOpenCode(_ store: [String: String] = KeychainHelper.loadSnapshot()) -> String? { store[ProviderProfiles.opencodeApiKeyKey] }
    func kpOpenRouter(_ store: [String: String] = KeychainHelper.loadSnapshot()) -> String? { store[KeychainHelper.openRouterApiKeyKey] }

    // MARK: manager-keys

    func s9aKeys() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        PhoneKeys.environmentForTesting = { Self.kpHosts(&$0) }
        defer { PhoneKeys.environmentForTesting = nil }
        guard kpReady("K0") else { return }
        let saved = KeychainHelper.loadSnapshot()
        await kpClean(saved); await kaAdd()
        await kpClean(saved); await kaCommitRace()
        await kpClean(saved); await kaCaptureRace()
        await kpClean(saved); await kaOpenAIAndFields()
        await kpClean(saved); await kaBusy()
        await kpClean(saved); await kaBusySuperseded()
        await kpClean(saved); await krReplace(saved)
        await kpClean(saved); await erCodes()
        await kpClean(saved); await kcActivation(saved)
        await kpClean(saved); await ksOpenAIOldKey()
        await kpClean(saved)
    }

    /// KA1–KA3: a first key, a refused key, a provider that already has one.
    private func kaAdd() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KA0 a phone paired", false); return }
        let requests0 = requests
        let good = kpKey("good")
        await kpSend(phone, kpKeyAdd("ka1", "openrouter", good))
        let first = await kpAwait(phone, "ka1")
        // (The result and the link's answer about the request are two
        // messages in no fixed order: wait for the answer too.)
        let acked = await transportEventually(10) { self.kpOutcomes(phone, "ka1").last == "result" }
        let seen = kpSeen(good)
        log.check("KA1 `key_add` while Briglia is idle: the check went once to the provider with the key in its authentication header only, then the key was saved (`applied`); the provider in use did not change (adding a key never switches), no model was asked anything, and the result's state shows the last four characters and not the key",
                  first?.ok == true && first?.code == "applied" && first?.status == "applied" && kpOpenRouter() == good
                    && ProviderProfiles.activeProfile() != .openrouter && rsLocalModel() && requests == requests0
                    && seen.header == 1 && seen.elsewhere == 0
                    && (first?.state ?? "").contains("\"key_last4\":\"\(good.suffix(4))\"") && !(first?.state ?? "").contains(good)
                    && acked,
                  "outcomes \(kpOutcomes(phone, "ka1")) last4 \(first?.state?.contains("\"key_last4\":\"\(good.suffix(4))\"") == true) stored \(kpOpenRouter() == good) local \(rsLocalModel()) :: \(String(describing: first)) seen \(seen) active \(ProviderProfiles.activeProfile()?.rawValue ?? "none") requests \(requests0)→\(requests) outcomes \(kpOutcomes(phone, "ka1"))")

        // (Phone polish §3d) A FIRST OpenRouter key with no model takes the
        // setup preset; replacing the key of an install that had a key but
        // never stored a model keeps the runtime fallback, written down.
        let presetModel = KeychainHelper.load(key: KeychainHelper.openRouterModelKey)
        log.check("KA1b a first OpenRouter key sent with no model is saved with the setup preset model (as Quick Setup and the menu), not the runtime fallback",
                  presetModel == ProviderProfiles.openRouterSetupDefaultModel, presetModel ?? "nil")
        log.check("KA1b the first OpenRouter key pins Cloudflare for 1214 when listed",
                  OpenRouterPinMap.effectivePin(KeychainHelper.loadSnapshot(), model: "deepseek/deepseek-v4.1-flash-1214") == ["cloudflare"])
        try? KeychainHelper.delete(key: KeychainHelper.openRouterModelKey)
        let legacyState = await kpProviderState(phone, "ka1s", "openrouter")
        if case .string(let revision)? = legacyState["revision"] {
            await kpSend(phone, kpKeyReplace("ka1r", "openrouter", kpKey("good"), revision: revision))
            let replaced = await kpAwait(phone, "ka1r")
            let kept = KeychainHelper.load(key: KeychainHelper.openRouterModelKey)
            log.check("KA1c replacing the key of a key-only install (no stored model) keeps the model it ran, the runtime fallback, now stored; the setup preset is not applied",
                      replaced?.code == "applied" && kept == OpenRouterPinMap.implicitDefaultModel,
                      "\(String(describing: replaced)) model \(kept ?? "nil")")
        } else {
            log.check("KA1c the provider's revision", false, "\(legacyState)")
        }

        let bad = kpKey("bad")
        let store = auStore()
        await kpSend(phone, kpKeyAdd("ka2", "opencode", bad, model: OpenCodeGo.defaultModel))
        let refused = await kpAwait(phone, "ka2")
        log.check("KA2 a key the provider refuses (HTTP 401): `key_refused`, no state, and nothing is saved (the secret store and the waiting settings unchanged)",
                  refused?.ok == false && refused?.code == "key_refused" && refused?.status == nil && refused?.state == nil
                    && auStore() == store && kpOpenCode() == nil,
                  "\(String(describing: refused))")

        // (Phone polish: KA1c replaced the key; KA3 compares with the one stored now.)
        let currentKey = kpOpenRouter()
        let other = kpKey("good")
        let checks = fake?.requests.count ?? -1
        await kpSend(phone, kpKeyAdd("ka3", "openrouter", other))
        let exists = await kpAwait(phone, "ka3")
        log.check("KA3 (create-only) a `key_add` for a provider that already has a key is refused `exists` before any check: the stored key is kept and the new one was never sent anywhere",
                  exists?.ok == false && exists?.code == "exists" && kpOpenRouter() == currentKey && currentKey != nil && fake?.requests.count == checks
                    && kpSeen(other).header == 0,
                  "\(String(describing: exists)) checks \(checks)→\(fake?.requests.count ?? -1)")
    }

    /// KA9–KA10: the OpenAI API profile (a key and a model, checked over
    /// the Responses API), and a key typed into another field.
    private func kaOpenAIAndFields() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KA9 a phone paired", false); return }
        let key = kpKey("good")
        await kpSend(phone, kpKeyAdd("ka9", "openai", key, model: "gpt-6.2-sol"))
        let result = await kpAwait(phone, "ka9")
        let store = KeychainHelper.loadSnapshot()
        log.check("KA9 a key for the OpenAI API profile with its model: checked over the Responses API at the provider, saved with that model, not switched to",
                  result?.code == "applied" && store[ProviderProfiles.openaiApiKeyKey] == key && store[ProviderProfiles.openaiModelKey] == "gpt-6.2-sol"
                    && ProviderProfiles.activeProfile() != .openai
                    && fake?.requests.contains { $0.target == "/openai/v1/responses" && FakeProviderAnswers.key($0) == key } == true,
                  "\(String(describing: result))")
        let inModel = kpKey("good"), inName = kpKey("good")
        let checks = fake?.requests.count ?? -1
        let before = auStore()
        await kpSend(phone, kpKeyAdd("ka10a", "openrouter", inModel, model: "x/" + inModel))
        let first = await kpAwait(phone, "ka10a")
        await kpSend(phone, kpServerSave("ka10b", name: "n " + inName, address: (fake?.base ?? "") + "/srv-keyed/v1", key: inName))
        let second = await kpAwait(phone, "ka10b")
        log.check("KA10 a key that also appears in another field of its request (the model, a server's name) is refused `bad_request` before any check: it would be saved and shown as text",
                  first?.code == "bad_request" && second?.code == "bad_request" && fake?.requests.count == checks && auStore() == before,
                  "\(String(describing: first)) \(String(describing: second))")
    }

    /// KA4: another client adds a key for the provider between the
    /// preparation and the commit: the writer refuses, the newer key stays.
    private func kaCommitRace() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KA4 a phone paired", false); return }
        let mine = kpKey("good"), theirs = kpKey("good")
        PhoneKeys.beforeCommitForTesting = { id in
            guard id == "ka4" else { return }
            _ = await SetupAPICore.apply(["provider": ["profile": "opencode", "api_key": theirs, "model": OpenCodeGo.defaultModel,
                                                       "activate": false] as [String: Any]], ownsLease: true)
        }
        await kpSend(phone, kpKeyAdd("ka4", "opencode", mine, model: OpenCodeGo.defaultModel))
        let result = await kpAwait(phone, "ka4")
        log.check("KA4 (create-only at the commit) another client adds a key for the provider after the phone's change was prepared: the writer refuses it (`exists`) and the newer key stays",
                  result?.ok == false && result?.code == "exists" && kpOpenCode() == theirs,
                  "\(String(describing: result)) stored \(kpOpenCode() == theirs ? "theirs" : kpOpenCode() == mine ? "mine" : "none")")
    }

    /// KA8: another client adds a key for the provider after the phone's
    /// check and before the preparation captures the store: the capture
    /// sees it and refuses; the newer key stays.
    private func kaCaptureRace() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KA8 a phone paired", false); return }
        let mine = kpKey("good"), theirs = kpKey("good")
        PhoneKeys.afterCheckForTesting = { id in
            guard id == "ka8" else { return }
            _ = await SetupAPICore.apply(["provider": ["profile": "opencode", "api_key": theirs, "model": OpenCodeGo.defaultModel,
                                                       "activate": false] as [String: Any]], ownsLease: true)
        }
        await kpSend(phone, kpKeyAdd("ka8", "opencode", mine, model: OpenCodeGo.defaultModel))
        let result = await kpAwait(phone, "ka8")
        log.check("KA8 (create-only in the preparation) another client adds a key for the provider after the phone's check, before the change is prepared: the preparation, reading the very store it captures, refuses it (`exists`); the newer key stays",
                  result?.ok == false && result?.code == "exists" && kpOpenCode() == theirs,
                  "\(String(describing: result)) stored \(kpOpenCode() == theirs ? "theirs" : kpOpenCode() == mine ? "mine" : "none")")
    }

    /// KA5–KA6: a first key while a turn runs is a change of which providers
    /// exist: it waits for idle, is shown as waiting, and applies then.
    private func kaBusy() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KA5 a phone paired", false); return }
        let key = kpKey("good")
        guard await kpBusyTurn(manager, "KA5") else { log.check("KA5 the job started", false); return }
        await kpSend(phone, kpKeyAdd("ka5", "opencode", key, model: OpenCodeGo.defaultModel))
        let result = await kpAwait(phone, "ka5")
        let staged = kpOpenCode() == nil && kpPendingHolds(key)
        let state = await kpProviderState(phone, "ka5s", "opencode")
        log.check("KA5 a first key while a turn runs: `pending` (it changes which providers exist, as the menu's save does); not in the secret store yet, held in the settings writer's waiting storage (an allowed place), and `state` shows the provider as waiting without the key",
                  result?.ok == true && result?.code == "pending" && result?.status == "pending" && staged
                    && state["pending"] == .bool(true) && state["key_set"] == .bool(false),
                  "\(String(describing: result)) staged \(staged) state \(state)")
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied = await transportEventually(20) { self.kpOpenCode() == key }
        await transportPause(0.4)
        let after = await kpProviderState(phone, "ka6s", "opencode")
        log.check("KA6 at the next idle point the waiting key is applied; after that change's cleanup succeeded the waiting storage no longer holds it, and `state` shows the key set with its last four characters only",
                  applied && !kpPendingHolds(key) && after["key_set"] == .bool(true) && after["key_last4"] == .string(String(key.suffix(4)))
                    && after["pending"] == .bool(false),
                  "applied \(applied) pending holds \(kpPendingHolds(key)) state \(after)")
    }

    /// KA7: another client adds its key while the phone's `key_add` waits
    /// for idle: the waiting change is dropped and the newer key stays.
    private func kaBusySuperseded() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KA7 a phone paired", false); return }
        SettingsSupersede.install()
        defer { SettingsSupersede.uninstall() }
        let mine = kpKey("good"), theirs = kpKey("good")
        guard await kpBusyTurn(manager, "KA7", seconds: 4) else { log.check("KA7 the job started", false); return }
        await kpSend(phone, kpKeyAdd("ka7", "opencode", mine, model: OpenCodeGo.defaultModel))
        let result = await kpAwait(phone, "ka7")
        _ = await SetupAPICore.apply(["provider": ["profile": "opencode", "api_key": theirs, "model": OpenCodeGo.defaultModel,
                                                   "activate": false] as [String: Any]], ownsLease: true)
        _ = await manager._testAwaitIdle(timeout: 30)
        await transportPause(1.5)
        log.check("KA7 (create-only while waiting) another client adds a key for the provider while the phone's `key_add` waits for idle: the waiting change is dropped, the newer key stays, and the phone's key is no longer in the waiting storage",
                  result?.code == "pending" && kpOpenCode() == theirs && !kpPendingHolds(mine),
                  "\(String(describing: result)) stored \(kpOpenCode() == theirs ? "theirs" : kpOpenCode() == mine ? "mine" : "none") held \(kpPendingHolds(mine))")
    }

    /// KR1–KR4: `key_replace` names the provider's revision.
    private func krReplace(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KR0 a phone paired", false); return }
        let k1 = kpKey("good"), k2 = kpKey("good")
        let haiku = "anthropic/claude-haiku-5.5"
        await kpSend(phone, kpKeyAdd("kr0", "openrouter", k1, model: haiku))
        let added = await kpAwait(phone, "kr0")
        // A non-default host and a saved vision override make any reset observable.
        try? KeychainHelper.save(key: ProviderProfiles.openrouterTextOnlyKey, value: "true")
        _ = try? OpenRouterProviderPin.commitHostChoice(model: haiku, choice: .pin(["anthropic"]), listing: nil,
                                                        expected: OpenRouterPinMap.RoutingBasis.of(KeychainHelper.loadSnapshot()))
        let before = KeychainHelper.loadSnapshot()
        let pin = OpenRouterPinMap.state(before).map?.models[haiku]
        let state1 = await kpProviderState(phone, "kr0s", "openrouter")
        guard case .string(let r1)? = state1["revision"] else { log.check("KR0 the provider's revision", false, "\(state1)"); return }
        let checks = fake?.requests.count ?? -1
        let store = auStore()
        await kpSend(phone, kpKeyReplace("kr1", "openrouter", k2, revision: "r1-00000000000000000000000000000000"))
        let stale = await kpAwait(phone, "kr1")
        log.check("KR1 a `key_replace` whose revision is not the provider's: `stale` before any check; nothing saved and the new key sent nowhere",
                  stale?.code == "stale" && auStore() == store && fake?.requests.count == checks && kpSeen(k2).header == 0,
                  "\(String(describing: stale))")
        await kpSend(phone, kpKeyReplace("kr2", "openrouter", k2, revision: r1))
        let replaced = await kpAwait(phone, "kr2")
        let state2 = await kpProviderState(phone, "kr2s", "openrouter")
        log.check("KR2 with the provider's revision: checked, then saved (`applied`); the revision changed and `state` shows the new key's last four",
                  replaced?.code == "applied" && kpOpenRouter() == k2 && state2["revision"] != state1["revision"]
                    && state2["key_last4"] == .string(String(k2.suffix(4))) && kpSeen(k2).header == 1,
                  "\(String(describing: replaced)) state \(state2)")
        let after = KeychainHelper.loadSnapshot()
        log.check("KR2b replacing only the key keeps saved Haiku, its user pin and vision override",
                  added?.code == "applied" && kpOpenRouter(before) == k1 && replaced?.code == "applied" && kpOpenRouter(after) == k2
                    && before[KeychainHelper.openRouterModelKey] == haiku && after[KeychainHelper.openRouterModelKey] == haiku
                    && pin?.by == .user && pin?.hosts == ["anthropic"] && OpenRouterPinMap.state(after).map?.models[haiku] == pin
                    && before[ProviderProfiles.openrouterTextOnlyKey] == "true" && after[ProviderProfiles.openrouterTextOnlyKey] == "true"
                    && after[KeychainHelper.textOnlyModelEnabledKey] == before[KeychainHelper.textOnlyModelEnabledKey])
        // KR3: the entry changes between the preparation and the commit.
        guard case .string(let r2)? = state2["revision"] else { log.check("KR3 the revision", false); return }
        let k3 = kpKey("good")
        PhoneKeys.beforeCommitForTesting = { id in
            if id == "kr3" { try? KeychainHelper.save(key: KeychainHelper.openRouterReasoningEffortKey, value: "low") }
        }
        await kpSend(phone, kpKeyReplace("kr3", "openrouter", k3, revision: r2))
        let raced = await kpAwait(phone, "kr3")
        PhoneKeys.beforeCommitForTesting = nil
        log.check("KR3 the provider's entry changes after the phone's replacement was prepared (another client changed its effort): the writer refuses it as `stale`; the stored key and the other client's change stay",
                  raced?.code == "stale" && kpOpenRouter() == k2 && KeychainHelper.load(key: KeychainHelper.openRouterReasoningEffortKey) == "low",
                  "\(String(describing: raced))")
        // KR5: the entry changes after the check, before the capture.
        let state3 = await kpProviderState(phone, "kr5s", "openrouter")
        if case .string(let r3)? = state3["revision"] {
            let k6 = kpKey("good")
            PhoneKeys.afterCheckForTesting = { id in
                if id == "kr5" { try? KeychainHelper.save(key: KeychainHelper.openRouterReasoningEffortKey, value: "medium") }
            }
            await kpSend(phone, kpKeyReplace("kr5", "openrouter", k6, revision: r3))
            let captured = await kpAwait(phone, "kr5")
            PhoneKeys.afterCheckForTesting = nil
            log.check("KR5 the provider's entry changes after the phone's check and before the change is prepared: the preparation compares the revision with the very store it captures and refuses `stale`; the other client's change and the stored key stay",
                      captured?.code == "stale" && kpOpenRouter() == k2 && KeychainHelper.load(key: KeychainHelper.openRouterReasoningEffortKey) == "medium",
                      "\(String(describing: captured)) effort \(KeychainHelper.load(key: KeychainHelper.openRouterReasoningEffortKey) ?? "none")")
        } else {
            log.check("KR5 the revision", false, "\(state3)")
        }
        // KR6: the same on OpenCode Go, where nothing but the capture's own
        // comparison guards it (OpenRouter's save also compares its settings
        // digest, a second guard KR5 meets first).
        let o1 = kpKey("good"), o2 = kpKey("good")
        await kpSend(phone, kpKeyAdd("kr6a", "opencode", o1, model: OpenCodeGo.defaultModel))
        _ = await kpAwait(phone, "kr6a")
        let state6 = await kpProviderState(phone, "kr6s", "opencode")
        if case .string(let r6)? = state6["revision"] {
            PhoneKeys.afterCheckForTesting = { id in
                if id == "kr6" { try? KeychainHelper.save(key: ProviderProfiles.opencodeReasoningEffortKey, value: "medium") }
            }
            await kpSend(phone, kpKeyReplace("kr6", "opencode", o2, revision: r6, model: OpenCodeGo.defaultModel))
            let captured = await kpAwait(phone, "kr6")
            PhoneKeys.afterCheckForTesting = nil
            log.check("KR6 on OpenCode Go (no settings digest of its own): an entry changed after the check and before the preparation is refused `stale` by the capture's comparison alone; the other client's change and the stored key stay",
                      captured?.code == "stale" && kpOpenCode() == o1 && KeychainHelper.load(key: ProviderProfiles.opencodeReasoningEffortKey) == "medium",
                      "\(String(describing: captured)) effort \(KeychainHelper.load(key: ProviderProfiles.opencodeReasoningEffortKey) ?? "none")")
        } else {
            log.check("KR6 the revision", false, "\(state6)")
        }
        await sgRestore(saved)
        ProviderProfiles.ensureMigrated()
        // KR4: the provider in use takes the new key in its runtime slots.
        _ = await SetupAPICore.apply(["openai": ["api_key": kpKey("good")] as [String: Any]], ownsLease: true)
        let k4 = kpKey("good"), k5 = kpKey("good")
        await kpSend(phone, kpKeyAdd("kr4a", "opencode", k4, model: OpenCodeGo.defaultModel))
        _ = await kpAwait(phone, "kr4a")
        await sgRoute(phone, "kr4b", [.init("provider", .string("opencode"))])
        let used = await sgAwaitResult(phone, "kr4b")
        let state4 = await kpProviderState(phone, "kr4s", "opencode")
        if case .string(let r4)? = state4["revision"] {
            await kpSend(phone, kpKeyReplace("kr4c", "opencode", k5, revision: r4, model: OpenCodeGo.defaultModel))
        }
        let swapped = await kpAwait(phone, "kr4c")
        let runtime = KeychainHelper.load(key: KeychainHelper.openAICompatibleApiKeyKey)
        log.check("KR4 replacing the key of the provider in use (OpenCode, switched to with `route_set` while idle; no turn ran on it): its runtime slot holds the new key at once, as the menu's save of the lane in use does",
                  used?.code == "applied" && swapped?.code == "applied" && kpOpenCode() == k5 && runtime == k5,
                  "route \(String(describing: used)) replace \(String(describing: swapped)) runtime \(runtime == k5 ? "new" : runtime == k4 ? "old" : "other")")
        await sgRestore(saved)
    }

    /// ER1–ER3: a failed check is a closed code, never provider text.
    private func erCodes() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("ER0 a phone paired", false); return }
        let echo = kpKey("echo")
        await kpSend(phone, kpKeyAdd("er1", "openrouter", echo))
        let echoed = await kpAwait(phone, "er1")
        let shown = phone.reports.shown.map(\.text).joined(separator: "\n")
        let files = kpFilesHolding(echo)
        log.check("ER1 a provider whose error repeats the submitted key: the phone gets only `key_refused`; the key is in no text the phone was shown and in no file under the config and data roots",
                  echoed?.code == "key_refused" && !shown.contains(echo) && files.allowed.isEmpty && files.other.isEmpty
                    && kpSeen(echo).header == 1 && kpSeen(echo).elsewhere == 0,
                  "\(String(describing: echoed)) files \(files)")
        await kpSend(phone, kpKeyAdd("er2", "openrouter", kpKey("nocredit")))
        let credit = await kpAwait(phone, "er2")
        await kpSend(phone, kpKeyAdd("er3", "openrouter", kpKey("good"), model: "no-such/model"))
        let model = await kpAwait(phone, "er3")
        await kpSend(phone, kpServerCheck("er4", address: "http://127.0.0.1:1/v1"))
        let unreachable = await kpAwait(phone, "er4")
        log.check("ER2 the other closed reason codes: out of credit (HTTP 402) `no_credit`, a model the provider does not serve (HTTP 404) `model_unavailable`, an address nobody answers `unreachable`; nothing saved",
                  credit?.code == "no_credit" && model?.code == "model_unavailable" && unreachable?.code == "unreachable" && kpOpenRouter() == nil,
                  "\(String(describing: credit)) \(String(describing: model)) \(String(describing: unreachable))")
        let reasons = ["endpoint returned HTTP 401 \u{2014} body", "OpenAI returned HTTP 403", "HTTP 402", "endpoint returned HTTP 429 \u{2014} x",
                       "HTTP 404 model", "endpoint unreachable: The request timed out.", "endpoint unreachable: Could not connect", "HTTP 500 sk-x", "weird"]
        let codes = reasons.map { PhoneKeyReason.code(fromText: $0) }
        log.check("ER3 the reduction reads only the status number and the probe's own words, and every answer is one of the closed codes",
                  codes == ["key_refused", "key_refused", "no_credit", "no_credit", "model_unavailable", "timed_out", "unreachable", "other", "other"]
                    && codes.allSatisfy { PhoneKeyReason.codes.contains($0) },
                  "\(codes)")
    }

    // MARK: manager-servers

    func s9aServers() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        PhoneKeys.environmentForTesting = { Self.kpHosts(&$0) }
        defer { PhoneKeys.environmentForTesting = nil }
        guard kpReady("SV0"), let fake else { return }
        let saved = KeychainHelper.loadSnapshot()
        await kpClean(saved)
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("SV0 a phone paired", false); return }
        let open = fake.base + "/srv-open/v1", keyed = fake.base + "/srv-keyed/v1"

        await kpSend(phone, kpServerSave("sv1", name: "Open", address: open))
        let first = await kpAwait(phone, "sv1")
        let list1 = ProviderServers.list() ?? []
        let openServer = list1.first { $0.name == "Open" }
        log.check("SV1 a new server without a key (a numbered request): checked, saved (`applied`), not switched to; the check carried no key",
                  first?.code == "applied" && openServer != nil && openServer?.keyed == false && rsLocalModel()
                    && fake.requests.contains { $0.target == "/srv-open/v1/chat/completions" && $0.headers["authorization"] == nil },
                  "\(String(describing: first)) \(list1.map(\.name))")

        let ks = kpKey("good")
        await kpSend(phone, kpServerSave("sv2", name: "Keyed", address: keyed, key: ks))
        let second = await kpAwait(phone, "sv2")
        guard let keyedServer = (ProviderServers.list() ?? []).first(where: { $0.name == "Keyed" }) else {
            log.check("SV2 the keyed server", false, "\(String(describing: second))"); return
        }
        let state = await kpServerState(phone, "sv2s", server: keyedServer.id)
        log.check("SV2 a new server with a key (outside the numbered stream): checked with the key, saved; `state` lists it with address, protocol, revision, `key_set` and the last four characters only",
                  second?.code == "applied" && keyedServer.apiKey == ks && kpSeen(ks).header == 1
                    && state["address"] == .string(keyed) && state["protocol"] == .string("chat") && state["key_set"] == .bool(true)
                    && state["key_last4"] == .string(String(ks.suffix(4))) && state["revision"] != nil
                    && !(state.values.contains { $0.encoded().contains(ks) }),
                  "\(String(describing: second)) state \(state)")
        guard case .string(let revision)? = state["revision"] else { return }

        let store = auStore()
        await kpSend(phone, kpServerSave("sv3", name: "Keyed", address: keyed, model: "fake-model-2", server: keyedServer.id,
                                         expectAddress: keyed, expectRevision: "r1-00000000000000000000000000000000"))
        let stale = await kpAwait(phone, "sv3")
        log.check("SV3 a server edit whose revision is not the server's: `stale`, nothing saved, no check made",
                  stale?.code == "stale" && auStore() == store && kpSeen(ks).header == 1, "\(String(describing: stale))")

        await kpSend(phone, kpServerSave("sv4", name: "Keyed two", address: keyed, server: keyedServer.id,
                                         expectAddress: keyed, expectRevision: revision))
        let renamed = await kpAwait(phone, "sv4")
        let after4 = (ProviderServers.list() ?? []).first { $0.id == keyedServer.id }
        log.check("SV4 an edit with the server's revision and address and no key (same address): saved; the saved key is kept and was sent only to the address it was saved with",
                  renamed?.code == "applied" && after4?.name == "Keyed two" && after4?.apiKey == ks && kpSeen(ks).header == 2
                    && fake.requests.filter({ FakeProviderAnswers.key($0) == ks }).allSatisfy { $0.target.hasPrefix("/srv-keyed/") },
                  "\(String(describing: renamed)) \(String(describing: after4?.name))")

        guard let r4 = after4.map(PhoneProviderEntry.revision) else { return }
        await kpSend(phone, kpServerSave("sv5", name: "Keyed two", address: open, server: keyedServer.id, expectAddress: keyed, expectRevision: r4))
        let moved = await kpAwait(phone, "sv5")
        let after5 = (ProviderServers.list() ?? []).first { $0.id == keyedServer.id }
        log.check("SV5 an edit that moves the server to another address without a key: the saved key is NOT sent to the new address; the server is saved without a key",
                  moved?.code == "applied" && after5?.baseURL == open && after5?.keyed == false && kpSeen(ks).header == 2
                    && !fake.requests.contains { $0.target.hasPrefix("/srv-open/") && $0.headers["authorization"] != nil },
                  "\(String(describing: moved))")

        let checks = fake.requests.count
        await kpSend(phone, kpServerSave("sv6", name: "Nokey responses", address: open, wire: "responses"))
        let responses = await kpAwait(phone, "sv6")
        await kpSend(phone, kpServerSave("sv7", name: "Far", address: "http://example.invalid/v1", key: kpKey("good")))
        let far = await kpAwait(phone, "sv7")
        log.check("SV6 a server without a key asked for the Responses protocol: `bad_request`; a key for a plain-http address off this computer and the home network: `insecure_address`; neither made a check or saved anything",
                  responses?.code == "bad_request" && far?.code == "insecure_address" && fake.requests.count == checks
                    && !(ProviderServers.list() ?? []).contains { ["Nokey responses", "Far"].contains($0.name) },
                  "\(String(describing: responses)) \(String(describing: far))")

        guard let openID = openServer?.id, let r1 = openServer.map(PhoneProviderEntry.revision) else { return }
        PhoneKeys.beforeCommitForTesting = { id in
            guard id == "sv8" else { return }
            _ = await SetupAPICore.apply(["server": ["action": "save", "id": openID, "name": "Open renamed elsewhere", "base_url": open,
                                                     "model": "fake-model"] as [String: Any]], ownsLease: true)
        }
        await kpSend(phone, kpServerSave("sv8", name: "Open by phone", address: open, server: openID, expectAddress: open, expectRevision: r1))
        let raced = await kpAwait(phone, "sv8")
        PhoneKeys.beforeCommitForTesting = nil
        log.check("SV7 the server is edited elsewhere after the phone's edit was prepared: the writer refuses it as `stale`; the other edit stays",
                  raced?.code == "stale" && (ProviderServers.list() ?? []).contains { $0.id == openID && $0.name == "Open renamed elsewhere" },
                  "\(String(describing: raced))")

        // SV9: the server changes after the check, before the capture.
        if let now = (ProviderServers.list() ?? []).first(where: { $0.id == openID }) {
            let r9 = PhoneProviderEntry.revision(now)
            PhoneKeys.afterCheckForTesting = { id in
                guard id == "sv9" else { return }
                _ = await SetupAPICore.apply(["server": ["action": "save", "id": openID, "name": "Open renamed again", "base_url": open,
                                                         "model": "fake-model"] as [String: Any]], ownsLease: true)
            }
            await kpSend(phone, kpServerSave("sv9", name: "Open by phone", address: open, server: openID, expectAddress: open, expectRevision: r9))
            let captured = await kpAwait(phone, "sv9")
            PhoneKeys.afterCheckForTesting = nil
            log.check("SV8 the server is edited elsewhere after the phone's check and before its edit is prepared: the preparation compares the revision with the very store it captures and refuses `stale`; the other edit stays",
                      captured?.code == "stale" && (ProviderServers.list() ?? []).contains { $0.id == openID && $0.name == "Open renamed again" },
                      "\(String(describing: captured))")
        }

        // server_check
        let footprint = sgFootprint(manager)
        await kpSend(phone, kpServerCheck("sc1", address: open))
        let check = await kpAwait(phone, "sc1")
        await transportPause(0.3)
        log.check("SC1 `server_check` without a key: answered `checked` with the protocol that answered and the models listed; it saved nothing, recorded nothing and asked no model (the footprint is unchanged)",
                  check?.ok == true && check?.code == "checked" && (check?.state ?? "").contains("\"protocol\":\"chat\"")
                    && (check?.state ?? "").contains("fake-model") && sgFootprint(manager) == footprint && kpOutcomes(phone, "sc1").isEmpty,
                  "\(String(describing: check))")
        let ke = kpKey("good")
        await kpSend(phone, kpServerCheck("sc2", address: fake.base + "/srv-echo/v1", key: ke))
        let echoed = await kpAwait(phone, "sc2")
        await kpSend(phone, kpServerCheck("sc3", address: fake.base + "/srv-chatonly/v1", key: kpKey("good")))
        let chatOnly = await kpAwait(phone, "sc3")
        log.check("SC2 `server_check` with a key: Responses tried first, Chat Completions next (`responses` where it answers, `chat` where only Chat Completions does); a model name that repeats the key is left out of the answer",
                  echoed?.code == "checked" && (echoed?.state ?? "").contains("\"protocol\":\"responses\"") && !(echoed?.state ?? "").contains(ke)
                    && (echoed?.state ?? "").contains("fake-model") && chatOnly?.code == "checked" && (chatOnly?.state ?? "").contains("\"protocol\":\"chat\""),
                  "\(String(describing: echoed)) \(String(describing: chatOnly))")
        // SC3: the phone is removed and a phone paired again while its
        // check is held: nobody is answered.
        if let service = manager.phoneLink {
            let hold = kpHold("sc4")
            let dropped = service.checkCountsForTesting.dropped
            await kpSend(phone, kpServerCheck("sc4", address: open))
            let held = await transportEventually(10) { hold.entered }
            let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
            let again = await pair(manager)
            hold.released = true
            let ended = await transportEventually(10) { service.checkCountsForTesting.dropped > dropped }
            await transportPause(0.5)
            log.check("SC3 a `server_check` whose phone is removed (and a phone paired again) while it runs is answered to nobody",
                      held && removed && again != nil && ended && kpResults(phone, "sc4").isEmpty && (again.map { kpResults($0, "sc4").isEmpty } ?? false),
                      "held \(held) removed \(removed) ended \(ended)")
            PhoneKeys.afterCheckForTesting = nil
        }
        await kpClean(saved)
        await ksStoredKey(saved)
        await kpClean(saved)
    }

    // MARK: manager-keyreplay

    func s9aReplay() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        PhoneKeys.environmentForTesting = { Self.kpHosts(&$0) }
        defer { PhoneKeys.environmentForTesting = nil }
        guard kpReady("RQ0") else { return }
        let saved = KeychainHelper.loadSnapshot()
        await kpClean(saved); await rqOutcome()
        await kpClean(saved); await rqInProgress()
        await kpClean(saved); await rqUncertain()
        await kpClean(saved); await akRemoved()
        await kpClean(saved); await akDecision()
        await kpClean(saved)
    }

    /// RQ1: a resend of a request whose outcome is recorded returns it.
    private func rqOutcome() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RQ1 a phone paired", false); return }
        let key = kpKey("good")
        guard let service = manager.phoneLink else { return }
        let hold = kpHold("rq1")
        await kpSend(phone, kpKeyAdd("rq1", "openrouter", key))
        let held = await transportEventually(10) { hold.entered }
        // Everything published from here on is lost (the request's answer
        // included), until the request has ended and saved.
        _ = await relay?.withRelay { $0.faults.loseNext = 1_000 }
        hold.released = true
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 && self.kpOpenRouter() == key }
        let lost = kpOutcomes(phone, "rq1").isEmpty && kpResults(phone, "rq1").isEmpty
        _ = await relay?.withRelay { $0.faults.loseNext = 0 }
        // The phone, still waiting for an answer, sends the request again.
        var answered = false
        for _ in 0..<6 where !answered {
            clock.advance(seconds: 6)
            answered = await transportEventually(4) { self.kpOutcomes(phone, "rq1").contains("result") }
        }
        let result = await kpAwait(phone, "rq1")
        await transportPause(0.4)
        log.check("RQ1 the answer to a `key_add` is lost and the phone sends it again after its outcome was recorded: the resend is answered with that outcome; it is not checked or saved again (one check, one handler run), and its result reaches the phone once",
                  held && ended && lost && answered && result?.code == "applied" && kpSeen(key).header == 1
                    && kpResults(phone, "rq1").count == 1 && manager.phoneRequestsRunForTesting == 1,
                  "held \(held) ended \(ended) lost \(lost) outcomes \(kpOutcomes(phone, "rq1")) checks \(kpSeen(key).header) results \(kpResults(phone, "rq1").count) runs \(manager.phoneRequestsRunForTesting)")
    }

    /// RQ2: a resend while the handler is still running is "in progress"
    /// and settles nothing.
    private func rqInProgress() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RQ2 a phone paired", false); return }
        let key = kpKey("good")
        let hold = kpHold("rq2")
        let message = kpKeyAdd("rq2", "openrouter", key)
        await kpSend(phone, message)
        let held = await transportEventually(10) { hold.entered }
        await kpSend(phone, message)
        let progress = await transportEventually(10) { self.kpOutcomes(phone, "rq2").contains("in_progress") }
        let nothingYet = kpResults(phone, "rq2").isEmpty && kpOpenRouter() == nil
        hold.released = true
        let result = await kpAwait(phone, "rq2")
        let acked = await transportEventually(10) { self.kpOutcomes(phone, "rq2").last == "result" }
        await transportPause(0.4)
        log.check("RQ2 a resend that arrives while the handler is still running is answered `in_progress` and settles nothing; the request then ends once (one check, one result, one save)",
                  held && progress && nothingYet && result?.code == "applied" && kpResults(phone, "rq2").count == 1 && kpSeen(key).header == 1
                    && kpOpenRouter() == key && acked,
                  "held \(held) outcomes \(kpOutcomes(phone, "rq2")) results \(kpResults(phone, "rq2").count) checks \(kpSeen(key).header)")
    }

    /// RQ3: the process stops while the request is begun; the next one
    /// answers a resend `uncertain` and never runs it again.
    private func rqUncertain() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RQ3 a phone paired", false); return }
        let key = kpKey("good")
        let hold = kpHold("rq3")
        let message = kpKeyAdd("rq3", "openrouter", key)
        await kpSend(phone, message)
        let held = await transportEventually(10) { hold.entered }
        await manager.stopPhoneLink()
        let next = await h.restart()
        self.manager = next
        hold.released = true
        let up = await transportEventually(20) { await phone.simulator.snapshot().reconciled && (next.phoneLink?.snapshot().relaysUp ?? 0) > 0 }
        await transportPause(0.5)
        await kpSend(phone, message)
        let uncertain = await transportEventually(15) { self.kpOutcomes(phone, "rq3").contains("uncertain") }
        await transportPause(0.5)
        log.check("RQ3 the process stopped while the `key_add` was begun (after its check, before its save): in the next process a resend finds only \"begun\" and is answered `uncertain`; it is not run again (one check, nothing saved, no result)",
                  held && up && uncertain && kpSeen(key).header == 1 && kpOpenRouter() == nil && kpResults(phone, "rq3").isEmpty
                    && next.phoneRequestsRunForTesting == 0,
                  "held \(held) up \(up) outcomes \(kpOutcomes(phone, "rq3")) checks \(kpSeen(key).header) saved \(kpOpenRouter() != nil)")
    }

    /// AK1: the phone is removed while its request waits after the check.
    private func akRemoved() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("AK1 a phone paired", false); return }
        let key = kpKey("good")
        let hold = kpHold("ak1")
        let store = auStore()
        let revoked = service.requestsRevokedForTesting
        await kpSend(phone, kpKeyAdd("ak1", "openrouter", key))
        let held = await transportEventually(10) { hold.entered }
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        hold.released = true
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
        await transportPause(0.5)
        log.check("AK1 a phone's `key_add` whose phone is removed after the check: when it goes on it saves nothing, nobody is shown a result, and the request counts as revoked",
                  held && removed && ended && auStore() == store && kpResults(phone, "ak1").isEmpty && service.requestsRevokedForTesting > revoked,
                  "held \(held) removed \(removed) ended \(ended) store same \(auStore() == store)")
    }

    /// AK2: the authority is checked again at the writer's decision point.
    private func akDecision() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("AK2 a phone paired", false); return }
        let key = kpKey("good")
        let hold = KPHold()
        manager.settingsWriter.beforeDecisionPointForTesting = { await hold.wait() }
        defer { manager.settingsWriter.beforeDecisionPointForTesting = nil }
        let store = auStore()
        await kpSend(phone, kpKeyAdd("ak2", "openrouter", key))
        let held = await transportEventually(10) { hold.entered }
        await manager.stopPhoneLink()
        hold.released = true
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
        await transportPause(0.5)
        log.check("AK2 the link stops while the phone's change waits at the settings writer's decision point: the writer checks the request's authority there and saves nothing",
                  held && ended && auStore() == store && kpOpenRouter() == nil,
                  "held \(held) ended \(ended) saved \(kpOpenRouter() != nil)")
    }
}
