import BrigliaLink
import Foundation

// Stage S8, Codex round 1: `manager-routes2` (see `+Authority.swift`).
// Synthetic Sign in with ChatGPT logins (the selftest store primitives, a
// temporary home): no real login, no refresh, no provider call. Every turn
// a section runs is on the local test model, and each section says so.

extension PhoneManagerLab {
    func s8Routes2() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let saved = KeychainHelper.loadSnapshot()
        PhoneRoutes.environmentForTesting = { env in
            env.probe = { _ in ["ok": true] }
            env.openRouterHosts = { _, _ in
                .success([OpenRouterProviderPin.Endpoint(providerName: "Together", tag: "together", promptUSDPerM: 0.1, completionUSDPerM: 0.2,
                                                         cacheReadUSDPerM: nil, contextLength: 131072, uptimeLast30m: 99.9, status: 0)])
            }
        }
        defer {
            PhoneRoutes.environmentForTesting = nil
            PhoneRoutes.beforeStepForTesting = nil
            SettingsClient.inProcessOwner = nil
            SettingsClient.inProcessWriter = nil
        }
        for (label, legacy, busy) in [("RS7", false, false), ("RS8", true, false), ("RS9", false, true), ("RS10", true, true)] {
            await sgRestore(saved)
            await rsSIWCSelect(label, legacy: legacy, busy: busy, saved: saved)
            rsClearLogins()
        }
        await sgRestore(saved)
        await rsInterleave(saved)
        await sgRestore(saved)
        await rsSIWCInterleave(saved)
        rsClearLogins()
        await sgRestore(saved)
        await rsProvidersEffort(saved)
        rsClearLogins()
        await sgRestore(saved)
    }

    /// The local test model: no hosted provider profile in use, the
    /// OpenAI-compatible slot on the loopback address.
    func rsLocalModel() -> Bool {
        let host = KeychainHelper.load(key: KeychainHelper.openAICompatibleBaseURLKey).flatMap { URL(string: $0)?.host }
        let hosted: [ProviderProfiles.Profile] = [.chatgpt, .openrouter, .opencode, .openai]
        return !hosted.contains { ProviderProfiles.activeProfile() == $0 }
            && KeychainHelper.load(key: KeychainHelper.llmProviderKey) == LLMProvider.openAICompatible.rawValue
            && (host == "127.0.0.1" || host == "localhost")
    }

    /// This manager's writer as the process's settings owner, as the
    /// running assistant installs it (`startSettingsOwner`; only the owner,
    /// none of the Sign in with ChatGPT surfaces that function also starts):
    /// a Sign in with ChatGPT activation commits through `SettingsClient`.
    func rsOwner(_ manager: ConversationManager) {
        let writer = manager.settingsWriter
        SettingsClient.inProcessOwner = { change, stillValid in await writer.commit(change, stillValid: stillValid) }
        SettingsClient.inProcessWriter = writer
    }

    func rsClearLogins() {
        try? SIWCSelftest.resetLive()
        try? SubscriptionAuthStore().write(SubscriptionAuthState(generation: UUID().uuidString))
    }

    /// A saved, usable Sign in with ChatGPT selection (model gpt-6.1-sol,
    /// effort medium), with ChatGPT in use when `active`; otherwise the
    /// local test model is in use and the selection only saved.
    func rsSIWCFixture(_ tag: String, legacy: Bool, active: Bool, saved: [String: String]) async -> Bool {
        rsClearLogins()
        guard (try? await SIWCSelftest.liveSelection(clientId: "oaiappS8\(tag)", sub: "sub-s8-\(tag)")) != nil else { return false }
        try? KeychainHelper.saveBatch([ChatGPTRoute.siwcModelKey: "gpt-6.1-sol", ChatGPTRoute.siwcEffortKey: "medium",
                                       KeychainHelper.openAICompatibleModelKey: "gpt-6.1-sol"])
        if legacy {
            var state = SubscriptionAuthState(generation: UUID().uuidString)
            state.credential = SubscriptionCredential(access: "synthetic-legacy-access-\(tag)", refresh: "synthetic-legacy-refresh-\(tag)",
                                                      expires: Date().addingTimeInterval(86_400), account: "acct-\(tag)", residency: nil)
            guard (try? SubscriptionAuthStore().write(state)) != nil else { return false }
            try? KeychainHelper.saveBatch([ProviderProfiles.subscriptionModelKey: "gpt-6-luna", ProviderProfiles.subscriptionEffortKey: "low"])
        }
        if !active {
            let selection = KeychainHelper.loadSnapshot().filter {
                SIWCSelection.selectionKeys.contains($0.key) || $0.key == ProviderProfiles.subscriptionModelKey || $0.key == ProviderProfiles.subscriptionEffortKey
            }
            await sgRestore(saved.merging(selection) { _, new in new })
        }
        return SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()) && (active ? ProviderProfiles.activeProfile() == .chatgpt : rsLocalModel())
    }

    /// RS7–RS10 (R3): ChatGPT chosen from the phone while this assistant's
    /// saved ChatGPT selection is Sign in with ChatGPT re-activates that
    /// route, idle or while a turn runs, with or without a legacy login too.
    private func rsSIWCSelect(_ label: String, legacy: Bool, busy: Bool, saved: [String: String]) async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("\(label) a phone paired", false); return }
        rsOwner(manager)
        guard await rsSIWCFixture(label, legacy: legacy, active: false, saved: saved) else {
            log.check("\(label) the Sign in with ChatGPT fixture", false); return
        }
        // (The phone reads the route after the page is loaded; its load may
        // settle the local endpoint into a named server, still loopback.)
        await manager.phoneRoutes.prepareForTesting()
        guard rsLocalModel(), SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()) else {
            log.check("\(label) the local test model in use, the selection saved, after the page loaded", false,
                      "\(PhoneRoute.current())"); return
        }
        let legacyBefore = (try? SubscriptionAuthStore().read())?.credential?.access
        let registration = KeychainHelper.load(key: ChatGPTRoute.siwcRegistrationKey)
        let requests0 = requests
        var turnLocal = true
        if busy {
            h.server.script([
                MidturnHarness.chatTools([(id: label.lowercased(), name: "bash", args: ["command": "sleep 3", "wait_seconds": 60])]),
                MidturnHarness.chatText("\(label) the turn's answer"),
            ])
            turnLocal = rsLocalModel()
            manager._testStartTurn(for: terminal("\(label) a task in the terminal"))
            guard await h.waitForRunningJob() != nil else { log.check("\(label) the job started", false); return }
        }
        let id = label.lowercased()
        await sgRoute(phone, id, [.init("provider", .string("chatgpt"))])
        let result = await sgAwaitResult(phone, id)
        let during = ProviderProfiles.activeProfile()
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied = await transportEventually(20) { ProviderProfiles.activeProfile() == .chatgpt }
        let stored = KeychainHelper.loadSnapshot()
        var siwc = false
        if case .siwc = ChatGPTRoute.resolve(stored: stored) { siwc = true }
        let legacyAfter = (try? SubscriptionAuthStore().read())?.credential?.access
        let modelRequests = requests - requests0
        let what = (legacy ? "with a usable legacy login as well" : "with no legacy login") + (busy ? ", while a turn runs" : ", Briglia idle")
        log.check("\(label) ChatGPT chosen from the phone while the saved ChatGPT selection is Sign in with ChatGPT (\(what)) takes that route: \(busy ? "saved as waiting (`pending`), not in use during the turn, applied at idle" : "applied"), the selection and its login are the same, any legacy login is untouched, and every model request was the local test model's",
                  result?.ok == true && result?.code == (busy ? "pending" : "applied") && applied && siwc
                    && stored[ChatGPTRoute.siwcRegistrationKey] == registration && registration != nil && legacyAfter == legacyBefore
                    && (!busy || during != .chatgpt) && turnLocal && modelRequests == (busy ? 2 : 0),
                  "\(String(describing: result)) applied \(applied) siwc \(siwc) registration same \(stored[ChatGPTRoute.siwcRegistrationKey] == registration) legacy same \(legacyAfter == legacyBefore) during \(during?.rawValue ?? "local") turn local \(turnLocal) model requests \(modelRequests)")
        await sgRestore(saved)
    }

    /// RS11–RS12 (R4): the request's basis goes into the page's step. The
    /// first request is held after its basis was checked; meanwhile a
    /// second phone request changes the model (and the page reloads its
    /// shared snapshot). The first then finds the store moved: `stale`,
    /// nothing written. Two requests at once each get their own outcome.
    private func rsInterleave(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS11 a phone paired", false); return }
        await sgSaveOpenRouter(model: "x-ai/grok-5-fast", activate: true)
        let requests0 = requests
        let gate = LifeGate()
        final class Once: @unchecked Sendable { var held = false }
        let once = Once()
        PhoneRoutes.beforeStepForTesting = { if !once.held { once.held = true; await gate.wait() } }
        defer { PhoneRoutes.beforeStepForTesting = nil }
        await sgRoute(phone, "rs11a", [.init("effort", .string("low"))])
        let held = await transportEventually(10) { gate.hasEntered }
        await sgRoute(phone, "rs11b", [.init("model", .string("x-ai/grok-5"))])
        let second = await sgAwaitResult(phone, "rs11b")
        gate.release()
        let first = await sgAwaitResult(phone, "rs11a")
        await transportPause(0.4)
        log.check("RS11 a route change held after its basis was checked, while another request changes the model, is refused `stale` when it reaches the write and writes nothing (the effort is still `high`); no model was asked anything",
                  held && first?.ok == false && first?.code == "stale" && ProviderProfiles.configuredEffort(.openrouter) == "high"
                    && requests == requests0 && !manager._testIsActive,
                  "held \(held) first \(String(describing: first)) effort \(ProviderProfiles.configuredEffort(.openrouter) ?? "none") requests \(requests0)→\(requests)")
        log.check("RS12 the two route requests at once each get their own outcome: the second (chosen against the stored route) is applied and the model is its model",
                  second?.ok == true && second?.code == "applied" && ProviderProfiles.configuredModel(.openrouter) == "x-ai/grok-5",
                  "\(String(describing: second)) model \(ProviderProfiles.configuredModel(.openrouter) ?? "none")")
    }

    /// RS13 (R4 on Sign in with ChatGPT): an effort change chosen against
    /// model A is held; another phone request selects model B; the first
    /// is refused at the writer's decision point.
    private func rsSIWCInterleave(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS13 a phone paired", false); return }
        rsOwner(manager)
        guard await rsSIWCFixture("RS13", legacy: false, active: true, saved: saved) else {
            log.check("RS13 the Sign in with ChatGPT fixture", false); return
        }
        let requests0 = requests
        let gate = LifeGate()
        final class Once: @unchecked Sendable { var held = false }
        let once = Once()
        PhoneRoutes.beforeStepForTesting = { if !once.held { once.held = true; await gate.wait() } }
        defer { PhoneRoutes.beforeStepForTesting = nil }
        await sgRoute(phone, "rs13a", [.init("effort", .string("high"))])
        let held = await transportEventually(10) { gate.hasEntered }
        await sgRoute(phone, "rs13b", [.init("model", .string("gpt-6.2-sol"))])
        let second = await sgAwaitResult(phone, "rs13b")
        let effortAfterSecond = KeychainHelper.load(key: ChatGPTRoute.siwcEffortKey)
        gate.release()
        let first = await sgAwaitResult(phone, "rs13a")
        await transportPause(0.4)
        let effort = KeychainHelper.load(key: ChatGPTRoute.siwcEffortKey)
        log.check("RS13 on Sign in with ChatGPT, an effort change held after its basis (model gpt-6.1-sol) was checked, while another request selects gpt-6.2-sol, is refused `stale` at the writer's decision point and writes nothing; the other is applied; no model was asked anything",
                  held && second?.ok == true && KeychainHelper.load(key: ChatGPTRoute.siwcModelKey) == "gpt-6.2-sol"
                    && first?.ok == false && first?.code == "stale" && effort == effortAfterSecond && effort != "high"
                    && requests == requests0 && !manager._testIsActive,
                  "held \(held) second \(String(describing: second)) first \(String(describing: first)) effort \(effortAfterSecond ?? "none")→\(effort ?? "none") requests \(requests0)→\(requests)")
        await sgRestore(saved)
    }

    /// PV1: the providers section shows ChatGPT's Sign in with ChatGPT
    /// effort (saved, not in use), not the legacy login's; status and
    /// settings agree when it is in use.
    private func rsProvidersEffort(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("PV1 a phone paired", false); return }
        guard await rsSIWCFixture("PV1", legacy: true, active: false, saved: saved) else {
            log.check("PV1 the Sign in with ChatGPT fixture", false); return
        }
        let legacyEffort = KeychainHelper.load(key: ProviderProfiles.subscriptionEffortKey)
        await sgStateGet(phone, "pv1", ["providers"])
        let state = await sgAwaitState(phone, "pv1")
        let list = state?.value("sections")?.members?.first { $0.name == "providers" }?.value.member("list")?.arrayValue ?? []
        let chatgpt = list.first { $0.member("id")?.stringValue == "chatgpt" }
        log.check("PV1 with distinct saved efforts (Sign in with ChatGPT `medium`, the legacy login's `low`), the providers section's ChatGPT row shows the Sign in with ChatGPT effort",
                  legacyEffort == "low" && chatgpt?.member("effort")?.stringValue == "medium",
                  "legacy \(legacyEffort ?? "none") row \(chatgpt?.encoded() ?? "none")")
        await sgRestore(saved)
    }
}
