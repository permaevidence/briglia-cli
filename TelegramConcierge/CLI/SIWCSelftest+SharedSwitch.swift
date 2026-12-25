import Foundation

extension SIWCSelftest {
    private static let restartName = "briglia-mw-siwcss"

    /// A fresh process is needed because StoragePaths pins the first profile.
    static func restartedWork() throws {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let root = exe.deletingLastPathComponent().deletingLastPathComponent()
        guard exe.lastPathComponent == restartName, exe.deletingLastPathComponent().lastPathComponent == "shared-switch",
              root.lastPathComponent.hasPrefix("briglia-siwc-test-"), AssistantProfile.selectedName == "work",
              StoragePaths.configRoot.standardizedFileURL.path == root.path + "/config/briglia-profiles/work",
              StoragePaths.dataRoot.standardizedFileURL.path == root.path + "/data/briglia-profiles/work",
              MachinePaths.defaultConfigRoot().standardizedFileURL.path == root.path + "/config/briglia"
        else { throw SIWCSharedSwitch.refusal }
        let stored = try KeychainHelper.strictSnapshot()
        let context = ProviderExecutionContext.siwcFromStored(stored, model: stored[ChatGPTRoute.siwcModelKey] ?? "",
            effort: stored[ChatGPTRoute.siwcEffortKey], lane: .main, textOnly: stored[ChatGPTRoute.siwcTextOnlyKey] == "true")
        guard stored[ChatGPTRoute.siwcRegistrationKey] == SIWCEndpoint.registrationFingerprint(clientId: "oaiappSharedA"),
              context?.siwc?.clientId == "oaiappSharedC",
              context?.siwc?.identityFingerprint == SIWCEndpoint.identityFingerprint(clientId: "oaiappSharedC", sub: "sub-c"),
              context?.model == "gpt-6.2", context?.reasoningEffort == "low", context?.textOnly == true
        else { throw SIWCSharedSwitch.refusal }
    }

    private static func restartWork(_ root: URL) throws -> Bool {
        let source = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let exe = root.appendingPathComponent(restartName)
        let fm = FileManager.default
        do { try fm.linkItem(at: source, to: exe) } catch { try fm.copyItem(at: source, to: exe) }
        SelftestBundle.linkBeside(exe, source: source)
        let meta = AssistantProfile.Metadata(version: 1, name: "work", displayName: "Work", createdAt: vectorNow,
                                             homeFolder: root.path, template: nil)
        try PrivateStorage.writeAtomically(try AssistantProfile.encodeMetadata(meta), to: AssistantProfile.metadataURL("work"))
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = root.path
        env["CFFIXED_USER_HOME"] = root.path
        env[AssistantProfile.experimentalKey] = "1"
        env[Prefs.testSuitePrefixKey] = restartName + "-"
        env["BRIGLIA_TEST_SIWC_OFFLINE"] = "1"
        let child = Process()
        child.executableURL = exe
        child.arguments = ["--profile", "work", "__siwc-selftest", "--only", "shared-switch"]
        child.environment = env
        try child.run()
        child.waitUntilExit()
        TestPrefsDomains.purge(restartName)
        if let domain = Prefs.suiteName(profile: "work", environment: env, processName: restartName) { TestPrefsDomains.purge(domain) }
        return child.terminationStatus == 0
    }

    /// Direct only. Use the runner's temporary XDG roots, fake exchange,
    /// real publication, settings barrier, durable slot and operation capture.
    @MainActor
    static func sharedSwitchTests(_ root: URL, _ c: Checks) async throws {
        let scratch = root.deletingLastPathComponent().standardizedFileURL.path + "/"
        guard AssistantProfile.isDefault, StoragePaths.configRoot.standardizedFileURL.path.hasPrefix(scratch),
              StoragePaths.dataRoot.standardizedFileURL.path.hasPrefix(scratch) else { throw SIWCSharedSwitch.refusal }
        try resetLive()
        let owner = FakeSettingsOwner(), fake = FakeAuth()
        let writer = SettingsWriter(host: owner)
        let a = "oaiappSharedA", b = "oaiappSharedB", third = "oaiappSharedC"
        let (first, _) = try await liveSelection(clientId: a, sub: "sub-a")
        let store = first.store
        func choice(_ model: String, _ effort: String, _ text: Bool) -> [String: String] {
            SIWCSelection.activationDelta(.init(clientId: a, sub: "sub-a", generation: first.generation,
                                                model: model, effort: effort, textOnly: text)).compactMapValues { $0 }
        }
        let main = choice("gpt-6.1-sol", "high", false)
        let work = choice("gpt-6.2", "low", true)
        let other = [ProviderProfiles.activeProfileKey: "openrouter", KeychainHelper.openRouterModelKey: "example/model"]
        let legacy = [ProviderProfiles.activeProfileKey: "chatgpt", ProviderProfiles.subscriptionGenerationKey: UUID().uuidString]
        var own = work
        own[SubscriptionSharing.scopeKey] = "own"
        try KeychainHelper.saveBatch(main.mapValues { Optional($0) })
        func put(_ name: String, _ values: [String: String]) throws {
            let dir = AssistantProfile.extraConfigRoot(name)
            try PrivateStorage.ensureDirectory(dir)
            try PrivateStorage.writeAtomically(try SIWCStore.encode(values), to: dir.appendingPathComponent("secrets.json"))
        }
        try put("work", work)
        try put("other", other)
        try put("legacy", legacy)
        try put("personal", own)
        let paths = AssistantRegistry.Paths.live
        try PrivateStorage.ensureDirectory(paths.root)
        let roster = AssistantRegistry.Document(version: 1, records: [
            AssistantRegistry.newRecord(name: "default", displayName: "Main"),
            AssistantRegistry.newRecord(name: "work", displayName: "Work"),
            AssistantRegistry.newRecord(name: "other", displayName: "Other"),
            AssistantRegistry.newRecord(name: "legacy", displayName: "Legacy"),
            AssistantRegistry.newRecord(name: "personal", displayName: "Personal")
        ])
        try AssistantRegistry.write(roster, paths)
        let old = ProviderExecutionContext.siwcFromStored(try KeychainHelper.strictSnapshot(), model: "gpt-6.1-sol",
                                                          effort: "high", lane: .main, textOnly: false)
        let proposal = try SIWCSharedSwitch.proposal()
        let confirm = proposal.confirmation
        c.check("SS01 exact stable roster includes stopped Work and excludes other, legacy and own",
                proposal.names == ["Main", "Work"] && (try? SIWCSharedSwitch.proposal()) == proposal &&
                SIWCStore.wellFormedMAC(confirm) && old?.siwc == first)
        let flow = flowFixture(owner, fake: fake, tokens: { tokens("shared-b") }, sub: "sub-b")
        let missing = await flow.start(mode: .paste, newRegistration: true)
        let wrong = await flow.start(mode: .paste, confirmedSharedSwitch: String(repeating: "0", count: 64))
        c.check("SS02 no implicit switch or wrong confirmation", missing.outcome == "refused" && wrong.outcome == "refused"
                && (try? store.readTokens())?.pendingLogin == nil)
        var renamed = roster
        renamed.records[1].displayName = "Office"
        try AssistantRegistry.write(renamed, paths)
        let changed = await flow.start(mode: .paste, confirmedSharedSwitch: confirm)
        c.check("SS03 changed displayed name invalidates approval", changed.outcome == "refused")
        var replaced = roster
        replaced.records[1].generation = UUID().uuidString.lowercased()
        try AssistantRegistry.write(replaced, paths)
        let reused = await flow.start(mode: .paste, confirmedSharedSwitch: confirm)
        c.check("SS04 same name with a new generation does not inherit approval", reused.outcome == "refused")
        try AssistantRegistry.write(roster, paths)
        try put("work", own)
        let excluded = await flow.start(mode: .paste, confirmedSharedSwitch: confirm)
        c.check("SS05 own scope invalidates approval even with identical registration keys",
                excluded.outcome == "refused" && (try? SIWCSharedSwitch.proposal())?.names == ["Main"])
        let workRoot = AssistantProfile.extraConfigRoot("work")
        try PrivateStorage.writeAtomically(Data("{".utf8), to: workRoot.appendingPathComponent("secrets.json"))
        c.check("SS06 unreadable peer is never omitted", (try? SIWCSharedSwitch.proposal()) == nil)
        try put("work", work)
        let waiting = await flow.start(mode: .paste, confirmedSharedSwitch: confirm)
        let cancelled = await flow.cancel()
        c.check("SS07 cancel leaves A and no switch record", waiting.state == "waiting" && cancelled.state == "cancelled"
                && (try? store.readRegistrations())?.active == a && (try? store.readRegistrations())?.sharedSwitch == nil)

        owner.busy = true
        let pending = await flow.start(mode: .paste, confirmedSharedSwitch: confirm)
        _ = await flow.paste(callbackURL(pending, issued: "oaiappDeferred"))
        let saved = try store.readRegistrations()
        let slot = try SettingsPendingStore.read().slots["ai"]?.staged
        let encoded = try String(contentsOf: SettingsPendingStore.url, encoding: .utf8)
        c.check("SS08 deferred save has no routing effect or credential in the slot",
                flow.status.outcome == "pending" && slot?.change.siwc?.kind == .sharedSwitch &&
                saved?.active == a && saved?.sharedSwitch == nil && (try? ChatGPTRoute.currentSource()) == first &&
                !encoded.contains("synthetic-") && !encoded.contains("example.invalid") && !encoded.contains("sub-b"))
        owner.busy = false
        try put("work", other)
        let stale = await writer.applyStaged(category: "ai")
        c.check("SS09 eligibility rechecked at idle", stale?.state == .refused && (try? store.readRegistrations())?.active == a)
        try put("work", work)
        let unapproved = try SIWCSettings.prepareActivation(store: store, clientId: "oaiappDeferred", model: "m",
            effort: nil, textOnly: false, origin: "selftest", acceptPending: false)
        let refused = await writer.commit(unapproved)
        c.check("SS10 ordinary writer cannot move shared pointer to a saved login",
                refused.state == .refused && (try? store.readRegistrations())?.active == a)
        let interrupted = await flow.start(mode: .paste, confirmedSharedSwitch: confirm)
        SettingsWriter.afterIntentForTesting = { throw SIWCSharedSwitch.refusal }
        _ = await flow.paste(callbackURL(interrupted, issued: "oaiappInterrupted"))
        SettingsWriter.afterIntentForTesting = nil
        c.check("SS11 interrupted activation leaves saved login inactive", flow.status.outcome == "saved" &&
                (try? store.readTokens())?.record("oaiappInterrupted") != nil && (try? store.readRegistrations())?.active == a &&
                (try? store.readRegistrations())?.sharedSwitch == nil)
        let before = try KeychainHelper.strictSnapshot()
        owner.busy = true
        let start = await flow.start(mode: .paste, newRegistration: true, confirmedSharedSwitch: confirm)
        _ = await flow.paste(callbackURL(start, issued: b))
        owner.busy = false
        let settled = await SettingsWriter(host: owner).applyStaged(category: "ai")
        guard let active = try store.readRegistrations(), let receipt = active.sharedSwitch else { throw SIWCSharedSwitch.refusal }
        c.check("SS12 approved switch commits once at idle without writing either selection",
                settled?.state == .applied && active.active == b && active.sharedSwitch?.members.count == 2 &&
                (try? KeychainHelper.strictSnapshot()) == before && (try? ProviderAccounts.read(workRoot)) == work)
        c.check("SS13 old captured work keeps its original source and can still validate A",
                old?.siwc == first && (try? first.store.validate(clientId: a, generation: first.generation)) != nil)
        let staleStart = await flow.start(mode: .paste, confirmedSharedSwitch: confirm)
        c.check("SS14 confirmation cannot follow a moved pointer", staleStart.outcome == "refused")
        if var replay = slot?.change {
            replay.id = UUID().uuidString
            let result = await writer.commit(replay)
            c.check("SS15 replaying an obsolete staged switch is refused", result.state == .refused && (try? store.readRegistrations()) == active)
        } else { throw SIWCSharedSwitch.refusal }
        var damaged = active
        damaged.sharedSwitch = .init(members: receipt.members, generation: receipt.generation, mac: String(repeating: "0", count: 64))
        try store.writeRegistrations(damaged)
        c.check("SS16 altered approval cannot move a selection", (try? ChatGPTRoute.currentSource()) == nil)
        damaged = active
        damaged.active = "oaiappDeferred"
        try store.writeRegistrations(damaged)
        c.check("SS17 arbitrary pointer cannot borrow approval", (try? ChatGPTRoute.currentSource()) == nil)
        try store.writeRegistrations(active)
        let foreign = SIWCStore(directory: root.appendingPathComponent("foreign"))
        try PrivateStorage.ensureDirectory(foreign.directory)
        for pair in [(store.registrationsFile, foreign.registrationsFile), (store.tokenFile, foreign.tokenFile), (store.keyFile, foreign.keyFile)] {
            try FileManager.default.copyItem(at: pair.0, to: pair.1)
        }
        c.check("SS18 copied foreign store cannot authorize a rebind", (try? ChatGPTRoute.currentSource(store: foreign)) == nil)
        SIWCRebind.beforeCommitForTesting = { try? KeychainHelper.save(key: ProviderProfiles.activeProfileKey, value: "openrouter") }
        let raced = try? ChatGPTRoute.currentSource()
        SIWCRebind.beforeCommitForTesting = nil
        c.check("SS19 concurrent provider edit wins", raced == nil && KeychainHelper.load(key: ProviderProfiles.activeProfileKey) == "openrouter"
                && KeychainHelper.load(key: ChatGPTRoute.siwcGenerationKey) == first.generation)
        try KeychainHelper.save(key: ProviderProfiles.activeProfileKey, value: "chatgpt")
        let next = ProviderExecutionContext.siwcFromStored(try KeychainHelper.strictSnapshot(), model: "gpt-6.1-sol",
                                                           effort: "high", lane: .main, textOnly: false)
        let fp = SIWCEndpoint.identityFingerprint(clientId: b, sub: "sub-b")
        c.check("SS20 next operation uses B's verified identity for affinity and replay",
                next?.siwc?.clientId == b && next?.siwc?.identityFingerprint == fp && next?.affinityKey == "briglia-siwc-v1:" + fp
                && next?.responsesScope.credentialFingerprint != old?.responsesScope.credentialFingerprint && old?.siwc == first)
        let latest = try SIWCSharedSwitch.proposal()
        let boundB = try KeychainHelper.strictSnapshot()
        let again = flowFixture(owner, fake: fake, tokens: { tokens("shared-c") }, sub: "sub-c")
        let startC = await again.start(mode: .paste, confirmedSharedSwitch: latest.confirmation)
        _ = await again.paste(callbackURL(startC, issued: third))
        let fresh = SIWCStore(directory: SubscriptionSharing.machineStoreDirectory)
        guard let current = try ChatGPTRoute.currentSource(stored: KeychainHelper.strictSnapshot(), store: fresh)
        else { throw SIWCSharedSwitch.refusal }
        let peer = try ProviderAccounts.read(workRoot)
        c.check("SS21 main follows B to C while stopped Work stays bound to A",
                again.status.outcome == "signed_in" && current.clientId == third && peer == work)
        let after = try KeychainHelper.strictSnapshot()
        c.check("SS22 independent model effort and text-only choices survive",
                after[ChatGPTRoute.siwcModelKey] == "gpt-6.1-sol" && after[ChatGPTRoute.siwcEffortKey] == "high" &&
                after[ChatGPTRoute.siwcTextOnlyKey] == "false" && peer[ChatGPTRoute.siwcModelKey] == "gpt-6.2" &&
                peer[ChatGPTRoute.siwcEffortKey] == "low" && peer[ChatGPTRoute.siwcTextOnlyKey] == "true")
        c.check("SS23 unrelated provider, legacy and own routes unchanged",
                (try? ProviderAccounts.read(AssistantProfile.extraConfigRoot("other"))) == other &&
                (try? ProviderAccounts.read(AssistantProfile.extraConfigRoot("legacy"))) == legacy &&
                (try? ProviderAccounts.read(AssistantProfile.extraConfigRoot("personal"))) == own &&
                ChatGPTRoute.resolve(stored: legacy) == .legacy && ChatGPTRoute.resolve(stored: other) == .notChatGPT)
        var recreated = roster
        recreated.records[0].generation = UUID().uuidString.lowercased()
        try AssistantRegistry.write(recreated, paths)
        let inherited = SIWCSelection.isConfigured(boundB, store: fresh)
        try AssistantRegistry.write(roster, paths)
        c.check("SS24 recreated profile cannot inherit a switch", !inherited && SIWCSelection.isConfigured(boundB, store: fresh))
        let restarted = try restartWork(root)
        let rebound = try ProviderAccounts.read(workRoot)
        c.check("SS25 restarted Work captures C directly with its own preferences", restarted &&
                rebound[ChatGPTRoute.siwcGenerationKey] == current.generation &&
                rebound[ChatGPTRoute.siwcIdentityKey] == current.identityFingerprint)
        _ = try await fresh.tombstone(third)
        c.check("SS26 sign-out invalidates the captured generation and both selections",
                (try? ChatGPTRoute.currentSource()) == nil && !SIWCSelection.isConfigured(rebound, store: fresh) &&
                (try? fresh.validate(clientId: third, generation: current.generation)) == nil)
        let renew = await again.start(mode: .paste)
        _ = await again.paste(callbackURL(renew))
        let renewed = try ChatGPTRoute.currentSource()
        c.check("SS27 same-account renewal retains the switch without reviving captured work",
                again.status.outcome == "signed_in" && renewed?.identityFingerprint == current.identityFingerprint &&
                renewed?.generation != current.generation && SIWCSelection.isConfigured(boundB, store: fresh) &&
                (try? fresh.validate(clientId: third, generation: current.generation)) == nil)
        let newProposal = try SIWCSharedSwitch.proposal()
        let failed = await again.start(mode: .paste, confirmedSharedSwitch: newProposal.confirmation)
        again.exchange = { _, _, _, _ in throw SIWCError(.local, "Exchange failed.") }
        _ = await again.paste(callbackURL(failed, issued: "oaiappFailed"))
        c.check("SS28 failed exchange preserves the active account and its approval",
                again.status.outcome == "error" && (try? ChatGPTRoute.currentSource()) == renewed &&
                (try? SIWCSharedSwitch.proposal()) == newProposal)
        let previous = try fresh.readRegistrations()
        var edit = roster
        edit.records[1].displayName = "Studio"
        let change = await flow.start(mode: .paste, confirmedSharedSwitch: newProposal.confirmation)
        try AssistantRegistry.write(edit, paths)
        _ = await flow.paste(callbackURL(change, issued: "oaiappRenamed"))
        c.check("SS29 name changed during sign-in leaves the new login inactive",
                flow.status.outcome == "saved" && (try? fresh.readRegistrations())?.activeLastEffect == previous?.activeLastEffect &&
                (try? ChatGPTRoute.currentSource()) == renewed)
        try AssistantRegistry.write(roster, paths)
        try await listInUse(writer, fresh, confirmation: newProposal.confirmation, saved: "oaiappRenamed", roster, edit, c)
        try tamper(fresh, third) { $0.tokens?.access = "synthetic-modified" }
        c.check("SS30 active record integrity is required for a proposal and a send",
                (try? SIWCSharedSwitch.proposal()) == nil && (try? ChatGPTRoute.currentSource()) == nil)
    }

    /// A confirmed switch to a saved login while somebody uses the list of
    /// assistants. Leaves the files as they were.
    @MainActor
    private static func listInUse(_ writer: SettingsWriter, _ store: SIWCStore, confirmation: String, saved: String,
                                  _ roster: AssistantRegistry.Document, _ edited: AssistantRegistry.Document,
                                  _ c: Checks) async throws {
        let paths = AssistantRegistry.Paths.live
        let settings = try KeychainHelper.strictSnapshot()
        guard let before = try store.readRegistrations() else { throw SIWCSharedSwitch.refusal }
        let logins = try Data(contentsOf: store.tokenFile)
        func prepared() throws -> PreparedChange {
            try SIWCSettings.prepareActivation(store: store, clientId: saved, model: "gpt-6.2", effort: nil, textOnly: false,
                                               origin: "selftest", acceptPending: false, confirmedSharedSwitch: confirmation)
        }
        func unchanged() -> Bool {
            (try? store.readRegistrations()) == before && (try? Data(contentsOf: store.tokenFile)) == logins
                && (try? KeychainHelper.strictSnapshot()) == settings
        }
        /// `seconds` nil: the list stays in use until the answer is there.
        func attempt(held seconds: Double?, shared: Bool = true, _ meanwhile: () throws -> Void = {}) async throws
            -> (result: SettingsCommitResult, free: Bool, waited: Bool) {
            let change = try prepared()
            guard case .acquired(let user) = ProfileFileLock.take(paths.lock, shared: shared) else { throw SIWCSharedSwitch.refusal }
            defer { user.release() }
            let ended = DecisionReached()
            let commit = Task { @MainActor in
                defer { ended.value = true }
                return await writer.commit(change)
            }
            // Each try has the sign-in lock for an instant only.
            try await Task.sleep(nanoseconds: 200_000_000)
            var free = false
            for _ in 0..<10 where !free {
                try await Task.sleep(nanoseconds: 50_000_000)
                free = (try? store.lockedSync(wait: 0) { true }) ?? false
            }
            if let seconds {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                let waited = !ended.value
                try meanwhile()
                user.release()
                return (await commit.value, free, waited)
            }
            return (await commit.value, free, true)
        }
        let long = try await attempt(held: nil)
        c.check("SS31 while the list of assistants stays in use a switch is told to wait, and saves nothing",
                long.result.state == .refused && long.result.code == "busy" && long.free && unchanged(),
                "\(long.result.state) \(long.result.code ?? "-") sign-in lock free \(long.free)")
        let other = try await attempt(held: 0.5, shared: false) { try AssistantRegistry.write(edited, paths) }
        c.check("SS32 a list that changed meanwhile has to be confirmed again",
                other.waited && other.result.state == .refused && other.result.code != "busy" && unchanged(),
                "\(other.result.state) \(other.result.code ?? "-") waited \(other.waited)")
        try AssistantRegistry.write(roster, paths)
        let moment = try await attempt(held: 1)
        c.check("SS33 a switch waits while the list is in use for a second, without the sign-in lock",
                moment.waited && moment.free && moment.result.state == .applied
                    && (try? store.readRegistrations())?.active == saved && (try? KeychainHelper.strictSnapshot()) == settings,
                "\(moment.result.state) \(moment.result.code ?? "-") waited \(moment.waited), sign-in lock free \(moment.free)")
        try store.writeRegistrations(before)
    }
}
