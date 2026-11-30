import Foundation

extension MidturnHarness {
    /// A prepared change of the store, as the menu / setup-api / phone
    /// requests make one.
    func smPrepare(_ label: String, _ body: @escaping () async -> Void) async -> PreparedChange? {
        let (change, _) = await SettingsCapture.prepare(origin: "selftest", label: label) {
            await body()
            return ["ok": true]
        }
        return change
    }

    func smCommit(_ manager: ConversationManager, _ change: PreparedChange?) async -> SettingsCommitResult? {
        guard let change else { return nil }
        return await manager.settingsWriter.commit(change)
    }

    func smSetOpenRouter() {
        smRemoveProvider()
        try? KeychainHelper.saveBatch([KeychainHelper.llmProviderKey: LLMProvider.openRouter.rawValue,
                                       KeychainHelper.openRouterApiKeyKey: "synthetic-openrouter-key",
                                       ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.openrouter.rawValue])
    }

    // MARK: removal policy (§1.4) at the enumerated points

    func smRemovalSection() async throws {
        await smReset()
        smSetOpenRouter()
        let manager = await smManager(provider: false, reset: false)
        smSetOpenRouter()
        defer { ProviderReadiness.enforcesRemovalForTesting = nil }
        ProviderReadiness.enforcesRemovalForTesting = true
        let text = ProviderReadiness.removalRefusalText

        // 1. The writer's prepared commit (menu, setup-api, phone requests).
        let removeKey = await smPrepare("Remove the OpenRouter key") { try? KeychainHelper.delete(key: KeychainHelper.openRouterApiKeyKey) }
        let refused = await smCommit(manager, removeKey)
        check("RP7 writer: removing the last ready provider is refused at the write-free decision, nothing written",
              refused?.state == .refused && refused?.message == text && refused?.code == "last_provider"
              && KeychainHelper.load(key: KeychainHelper.openRouterApiKeyKey) == "synthetic-openrouter-key",
              "\(String(describing: refused?.state)) \(refused?.message ?? "")")
        let switchAndRemove = await smPrepare("Use a local model") {
            try? KeychainHelper.saveBatch([KeychainHelper.llmProviderKey: LLMProvider.lmStudio.rawValue,
                                           KeychainHelper.lmStudioModelKey: "local-model",
                                           KeychainHelper.openRouterApiKeyKey: String?.none])
        }
        let allowed = await smCommit(manager, switchAndRemove)
        check("RP8 writer: allowed when the change leaves another provider ready",
              allowed?.state == .applied && KeychainHelper.load(key: KeychainHelper.openRouterApiKeyKey) == nil,
              "\(String(describing: allowed?.state)) \(allowed?.message ?? "")")
        smSetOpenRouter()
        ProviderReadiness.enforcesRemovalForTesting = false
        let offlineChange = await smPrepare("Remove the OpenRouter key") { try? KeychainHelper.delete(key: KeychainHelper.openRouterApiKeyKey) }
        let offline = await smCommit(manager, offlineChange)
        check("RP9 not running (offline menu / setup-api): the last provider may be removed; the next start is setup mode",
              offline?.state == .applied && ProviderReadiness.problem(stored: KeychainHelper.loadSnapshot()) != nil)
        ProviderReadiness.enforcesRemovalForTesting = true

        // 3. The direct Telegram writes share one rule on the store about to be written.
        smSetOpenRouter()
        check("RP10 direct writes (/provider, server activation, /model): the rule on the store about to be written",
              ProviderReadiness.removalRefusal(applying: [KeychainHelper.openRouterApiKeyKey: String?.none]) == text
              && ProviderReadiness.removalRefusal(applying: [KeychainHelper.llmProviderKey: "lmstudio", KeychainHelper.lmStudioModelKey: "m"]) == nil)

        // Legacy /subscription logout (an auth-only change through the writer).
        let generation = UUID().uuidString
        var auth = SubscriptionAuthState(generation: generation)
        auth.credential = SubscriptionCredential(access: "access-sm", refresh: "refresh-sm", expires: Date().addingTimeInterval(3600),
                                                 account: "acct-sm", residency: nil)
        try SubscriptionAuthStore().write(auth)
        smRemoveProvider()
        try KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.chatgpt.rawValue,
                                      KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue,
                                      KeychainHelper.openAICompatibleBaseURLKey: SubscriptionEndpoint.inference,
                                      KeychainHelper.openAICompatibleModelKey: "gpt-test",
                                      KeychainHelper.openAICompatibleApiKeyKey: generation,
                                      ProviderProfiles.subscriptionGenerationKey: generation])
        let logout = await smPrepare("ChatGPT sign-out") { try? await SubscriptionAuthStore().logout() }
        let logoutResult = await smCommit(manager, logout)
        let stillSignedIn = ((try? SubscriptionAuthStore().read()) ?? nil)?.credential != nil
        check("RP11 legacy /subscription logout of the only provider is refused; the login stays",
              logout?.subscription?.kind == .logout && logoutResult?.state == .refused && logoutResult?.message == text && stillSignedIn,
              "\(String(describing: logoutResult?.state)) \(logoutResult?.message ?? "")")
        ProviderReadiness.enforcesRemovalForTesting = false
        let offlineLogout = await smPrepare("ChatGPT sign-out") { try? await SubscriptionAuthStore().logout() }
        let offlineLogoutResult = await smCommit(manager, offlineLogout)
        check("RP12 offline the same sign-out applies",
              offlineLogoutResult?.state == .applied && ((try? SubscriptionAuthStore().read()) ?? nil)?.credential == nil)
        ProviderReadiness.enforcesRemovalForTesting = true

        // 2. Sign in with ChatGPT logout: refused before fencing, nothing stopped.
        smRemoveProvider()
        try? KeychainHelper.delete(key: ProviderProfiles.subscriptionGenerationKey)
        _ = try await SIWCSelftest.liveSelection(clientId: "oaiappSetupMode", sub: "sub-setup-mode")
        let facts = ProviderReadiness.currentLoginFacts(stored: KeychainHelper.loadSnapshot())
        let fenced = SMFlag(false)
        SettingsWriter.siwcAfterFenceForTesting = { fenced.on = true }
        defer { SettingsWriter.siwcAfterFenceForTesting = nil }
        let siwc = await manager.settingsWriter.commitSIWCLogout(store: SIWCStore.resolved(), clientId: "oaiappSetupMode",
                                                                 revoke: { _ in true })
        let record = (try? SIWCStore.resolved().readTokens())?.record("oaiappSetupMode")
        check("RP13 Sign in with ChatGPT logout of the only provider is refused before fencing; the login stays",
              facts.siwcLogin && siwc == .refused(text) && !fenced.on && record?.tokens != nil, "\(siwc) facts \(facts)")
        ProviderReadiness.enforcesRemovalForTesting = false
        let siwcOffline = await manager.settingsWriter.commitSIWCLogout(store: SIWCStore.resolved(), clientId: "oaiappSetupMode",
                                                                        revoke: { _ in true })
        let signedOut: Bool = { if case .signedOut = siwcOffline { return true }; return false }()
        check("RP14 not enforced (offline): the SIWC sign-out proceeds", signedOut, "\(siwcOffline)")
        ProviderReadiness.enforcesRemovalForTesting = nil

        // 4. The wipe's added line, end to end through /deleteuserdata's own
        // step (`deleteAllMemory`, whose notes the command sends one by one):
        // never-multi, legacy route active with a signed-in login (kind b).
        smRemoveProvider()
        let wipeGeneration = UUID().uuidString
        var wipeAuth = SubscriptionAuthState(generation: wipeGeneration)
        wipeAuth.credential = SubscriptionCredential(access: "access-wl", refresh: "refresh-wl", expires: Date().addingTimeInterval(3600),
                                                     account: "acct-wl", residency: nil)
        try SubscriptionAuthStore().write(wipeAuth)
        try KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.chatgpt.rawValue,
                                      KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue,
                                      KeychainHelper.openAICompatibleBaseURLKey: SubscriptionEndpoint.inference,
                                      KeychainHelper.openAICompatibleModelKey: "gpt-test",
                                      KeychainHelper.openAICompatibleApiKeyKey: wipeGeneration,
                                      ProviderProfiles.subscriptionGenerationKey: wipeGeneration,
                                      ChatGPTRoute.routeKey: String?.none])
        let lines = [SetupModeText.wipeSignedOutStillReady, SetupModeText.wipeSelectionCleared, SetupModeText.wipeSignedOutAndCleared]
        let firstWipe = await manager.deleteAllMemory()
        let afterFirst = KeychainHelper.loadSnapshot()
        check("WL14 /deleteuserdata, never-multi legacy: signed out, the runtime binding kept → line 1 among its notes; still ready; the next start is full mode",
              firstWipe.isEmpty && manager.lastWipeNotes.filter { lines.contains($0) } == [SetupModeText.wipeSignedOutStillReady]
              && ProviderReadiness.isReady(afterFirst) && ConversationManager().runMode == .full
              && ((try? SubscriptionAuthStore().read()) ?? nil)?.credential == nil,
              "failures \(firstWipe) notes \(manager.lastWipeNotes)")
        let secondWipe = await manager.deleteAllMemory()
        check("WL15 /deleteuserdata again (no login left): no sign-out, no added line",
              secondWipe.isEmpty && manager.lastWipeNotes.allSatisfy { !lines.contains($0) },
              "failures \(secondWipe) notes \(manager.lastWipeNotes)")
        smRemoveProvider()
        try? KeychainHelper.saveBatch([ProviderProfiles.subscriptionGenerationKey: String?.none])
    }
}
