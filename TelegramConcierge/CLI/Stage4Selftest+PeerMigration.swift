import BrigliaLink
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    private var peerHomes: URL { UpgradeService.installDir.appendingPathComponent("home/Briglia") }

    private func freshPeerMigrationHome() throws -> Bool {
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let paths = AssistantRegistry.Paths.live
        let unused = [HostStoredState.settingsFile, SettingsPendingStore.url, paths.firstAssistant, paths.registry,
                      paths.machine.appendingPathComponent("assistant-operations"), ReplacementEpoch.url,
                      AssistantProfile.extraConfigRoot("probe").deletingLastPathComponent(),
                      AssistantProfile.extraDataRoot("probe").deletingLastPathComponent(), peerHomes,
                      HostFiles.directory, AppChatSocketServer.socketURL, PhoneGrantEpoch.url,
                      PhoneLinkEpoch.url(StoragePaths.dataRoot),
                      StoragePaths.dataRoot.appendingPathComponent(LinkFile.pairings.rawValue)]
        guard only == "peer-migration", RuntimeSeams.isDev, AssistantProfile.isDefault,
              process.processName == Stage4Selftest.linkName, root.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix),
              AssistantControl.executableOverride == nil, AssistantControl.executable == UpgradeService.executableURL.path,
              env["HOME"] == home, env["CFFIXED_USER_HOME"] == home,
              env["XDG_CONFIG_HOME"] == home + "/.config", env["XDG_DATA_HOME"] == home + "/.local/share",
              env["TMPDIR"] == root.path + "/tmp/", env[LandingZone.testRootKey] == root.path + "/landing",
              LandingZone.root.resolvingSymlinksInPath().path == root.path + "/landing/default",
              StoragePaths.configRoot.path == home + "/.config/briglia",
              StoragePaths.dataRoot.path == home + "/.local/share/briglia",
              (unused + [paths.root, paths.machine]).allSatisfy({
                  $0.resolvingSymlinksInPath().path.hasPrefix(home + "/")
              }), !InstanceLease.isHeldInThisProcess, MemberEntry.current == nil, !AssistantRegistry.exists(),
              SettingsClient.inProcessWriter == nil, SettingsCapture.current == nil,
              AssistantControl.startOverride != nil, TelegramBotService.transportOverrideForTesting != nil
        else { return false }
        for url in unused {
            guard try PhonePrivateFile.info(url) == nil else { return false }
        }
        return true
    }

    private func addDisabledPeer(_ id: String) async throws {
        guard Prefs.suiteName(profile: id)?.hasPrefix(Stage4Selftest.linkName + "-") == true
        else { throw EnrollmentWait.owner }
        try await AssistantControl.create(.init(profile: id, displayName: id.capitalized,
            homeFolder: peerHomes.appendingPathComponent(id), copyKeys: true), autostart: false)
    }

    private func exercisePeerMigration(_ contacted: S4Flag) async throws {
        let fresh = (try? freshPeerMigrationHome()) == true
        check("PM01 unused private owner and profile roots", fresh)
        guard fresh else { throw EnrollmentWait.owner }
        unsetenv(AssistantProfile.experimentalKey)
        setenv(PhoneExperiment.key, "0", 1)
        setenv(Prefs.testSuitePrefixKey, Stage4Selftest.linkName + "-", 1)
        HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
        KeyedHTTP.hopForTesting = { _ in contacted.set(true); throw EnrollmentWait.runtime }
        OpenRouterProviderPin.fetchOverride = { _, _ in contacted.set(true); throw EnrollmentWait.runtime }
        defer {
            OpenRouterProviderPin.fetchOverride = nil
            KeyedHTTP.hopForTesting = nil
            HostContext.setForTesting(nil)
            unsetenv(Prefs.testSuitePrefixKey)
            unsetenv(PhoneExperiment.key)
            setenv(AssistantProfile.experimentalKey, "1", 1)
        }
        guard !CoordinationMode.active, SoloPublication.enter() else { throw EnrollmentWait.owner }
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { if lease.held { lease.release() } }
        let server = ProviderServers.Server(id: "srv-00000001", name: "Lab", baseURL: "https://lab.example.invalid/v1",
                                            apiKey: "fixture-old", model: "fixture-model", effort: nil,
                                            textOnly: false, wireProtocol: nil, nativeToolMedia: nil)
        try KeychainHelper.transaction { store in
            store[KeychainHelper.assistantNameKey] = "Main"
            store[KeychainHelper.phoneAppEnabledKey] = "false"
            store[KeychainHelper.phoneLinkKeyKey] = String(repeating: "2", count: 64)
            store[ProviderAccounts.backendMigrated] = "1"
            store[ProviderServers.listKey] = ProviderServers.encode([server])
            _ = try ProviderServers.use(server.id, in: &store)
        }
        let manager = ConversationManager()
        manager.turnResponseForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
        manager.isPolling = true
        manager.runMode = .full
        manager.startupRecoveryDone = true
        manager.activateUpgradeWorker(lease, kind: "daemon")
        defer {
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }
        try await addDisabledPeer("work")
        // An unlocked instance file lets the observer distinguish off from unknown.
        let instance = AssistantProfile.extraDataRoot("work").appendingPathComponent("instance.lock")
        try PhonePrivateFile.lock(instance, exclusive: true, create: true).release()
        let owner = try DirectoryObservations.Owner(manager)
        let directory = try owner.prepare().read()
        guard let row = registry()?.record("work"), let entry = directory.entries.last else { throw EnrollmentWait.membership }
        check("PM02 disabled unkeyed extra resolves before startup", directory.entries.count == 2 &&
              row.state == "active" && !row.autostart && entry.identity.id == row.name &&
              entry.identity.generation == row.generation && entry.identity.key == nil && entry.state == .off)

        let root = AssistantProfile.extraConfigRoot("work")
        let file = root.appendingPathComponent("secrets.json")
        let evidence = root.appendingPathComponent(DirectoryIdentity.fileName)
        guard let info = try PhonePrivateFile.info(evidence) else { throw EnrollmentWait.membership }
        let saved = try Data(contentsOf: evidence)
        func evidenceUnchanged() throws -> Bool {
            guard let current = try PhonePrivateFile.info(evidence) else { return false }
            return try PhonePublicIdentity.fileStamp(current) == PhonePublicIdentity.fileStamp(info) &&
                Data(contentsOf: evidence) == saved
        }
        let original = try Data(contentsOf: file)
        let physical = PhonePublicIdentity.stored(in: root)
        let stamp = try physical.stamp()
        let raw = try ProviderAccounts.decode(original)
        let main = try KeychainHelper.strictSnapshot()
        let view = try ProviderAccounts.extra(raw, main: main)
        check("PM03 complete bootstrap references the shared custom server", view.needsMigration &&
              view.bindings?.bootstrap == true && view.bindings?.services != nil &&
              view.bindings?.servers[server.id]?.account == server.id && view.scope(for: .custom) == .shared &&
              ProviderServers.activeServer(view.store) == server)
        check("PM04 no physical account or phone key copies", raw[KeychainHelper.phoneLinkKeyKey] == nil &&
              raw[ProviderServers.listKey] == nil && raw[ProviderProfiles.customApiKeyKey] == nil &&
              raw[KeychainHelper.openAICompatibleApiKeyKey] == nil &&
              ProviderAccounts.fixed.allSatisfy { raw[$0] == nil } && ProviderAccounts.serviceKeys.allSatisfy { raw[$0] == nil })
        try KeychainHelper.migrateProviderAccounts()
        check("PM05 startup preserves the settings stamp", try physical.stamp() == stamp)
        check("PM06 startup preserves the original bytes including bootstrap", try Data(contentsOf: file) == original)
        check("PM07 fresh directory read keeps the same identities and revision", (try? owner.prepare().read()) == directory)
        check("PM08 disabled generation and evidence unchanged", try registry()?.record("work") == row && evidenceUnchanged())
        try KeychainHelper.migrateProviderAccounts()
        check("PM09 repeated startup still leaves first use pending", try physical.stamp() == stamp &&
              ProviderAccounts.extra(ProviderAccounts.read(root), main: main).needsMigration)

        // Equal contents on a different inode must still invalidate the projection.
        // It hides nobody: this one is off and stays in the list as it was.
        guard let first = directory.entries.first?.identity.generation else { throw EnrollmentWait.membership }
        func directoryIsStale() throws -> Bool {
            var held: [ProfileFileLock] = []
            defer { for lock in held { lock.release() } }
            let extra = DirectoryIdentity(profile: row.name, generation: row.generation, main: first, name: row.displayName)
            do { _ = try extra.resolve(holding: &held); return false }
            catch MachineDirectory.Failure.stale { return true }
        }
        func stillListed() throws -> Bool { try owner.prepare().read() == directory }
        try PhonePrivateFile.write(original, file)
        let stale = try physical.stamp()
        check("PM10 identical replacement invalidates the evidence, not the list", try stale != stamp && directoryIsStale() &&
              stillListed())
        try KeychainHelper.migrateProviderAccounts()
        check("PM11 startup cannot repair stale evidence", try physical.stamp() == stale &&
              evidenceUnchanged() && directoryIsStale() && stillListed())
        try exercisePeerRotation(root, physical: physical, before: stale)
        try await exerciseCopiedPeers()
    }

    private func exercisePeerRotation(_ root: URL, physical: PhonePublicIdentity, before: String) throws {
        let key = ProviderProfiles.customApiKeyKey
        let target = root.appendingPathComponent("secrets.json").standardizedFileURL.path
        let main = try Data(contentsOf: HostStoredState.settingsFile)
        let interrupted = S4Flag()
        do {
            let previous = PrivateStorage.failPostRenameBarrierForTesting
            defer { PrivateStorage.failPostRenameBarrierForTesting = previous }
            PrivateStorage.failPostRenameBarrierForTesting = { path in
                guard path == target else { return false }
                interrupted.set(true)
                return true
            }
            var refused = false
            do { try KeychainHelper.save(key: key, value: "fixture-new") }
            catch is ProviderAccounts.Failure { refused = true }
            check("PM12 rotation waits for durable peer conversion", try refused && interrupted.value &&
                  Data(contentsOf: HostStoredState.settingsFile) == main)
        }
        let converted = try physical.stamp()
        let raw = try ProviderAccounts.read(root)
        let old = try ProviderAccounts.extra(raw, main: KeychainHelper.strictSnapshot())
        check("PM13 rotation converts even a reference-only bootstrap", converted != before &&
              old.bindings?.bootstrap == false && !old.needsMigration && old.store[key] == "fixture-old")
        try KeychainHelper.save(key: key, value: "fixture-new")
        let updated = try ProviderAccounts.extra(ProviderAccounts.read(root), main: KeychainHelper.strictSnapshot())
        check("PM14 retry reuses the converted peer and follows the rotated key", try physical.stamp() == converted &&
              updated.store[key] == "fixture-new" && updated.store[KeychainHelper.openAICompatibleApiKeyKey] == "fixture-new")
    }

    private func exerciseCopiedPeers() async throws {
        let provider = KeychainHelper.openRouterApiKeyKey
        let service = KeychainHelper.serperApiKeyKey
        try KeychainHelper.saveBatch([provider: "fixture-provider", service: "fixture-search"])
        try await addDisabledPeer("health")
        try await addDisabledPeer("probe")
        let first = AssistantProfile.extraConfigRoot("health")
        let last = AssistantProfile.extraConfigRoot("probe")
        let file = last.appendingPathComponent("secrets.json")
        guard let records = registry()?.records, records.suffix(2).map(\.name) == ["health", "probe"]
        else { throw EnrollmentWait.membership }
        let peers = records.filter { $0.name != AssistantProfile.defaultName }.map {
            PhonePublicIdentity.stored(in: AssistantProfile.extraConfigRoot($0.name))
        }
        let copied = try ProviderAccounts.read(first)
        check("PM15 explicit copy contains both provider and service material",
              copied[provider] == "fixture-provider" && copied[service] == "fixture-search")
        let valid = try ProviderAccounts.read(last)
        var damaged = valid
        damaged[service] = nil // The complete binding still declares this field.
        let invalid = Data(try ProviderAccounts.encoded(damaged).utf8)
        try PhonePrivateFile.write(invalid, file)
        let stamps = try peers.map { try $0.stamp() }
        var failed = false
        do { try KeychainHelper.migrateProviderAccounts() }
        catch is ProviderAccounts.Failure { failed = true }
        // Before, one such file kept every other one from being converted,
        // and the first assistant from saving any key.
        let after = try peers.map { try $0.stamp() }
        check("PM16 inconsistent peer keeps its file and stops nobody else", try !failed && Data(contentsOf: file) == invalid)
        check("PM17 only the copied peer beside it was replaced", after.last == stamps.last &&
              after.dropLast().last != stamps.dropLast().last && Array(after.dropLast(2)) == Array(stamps.dropLast(2)))

        // A provider-only bootstrap must still acquire the service bindings.
        guard let text = valid[ProviderAccounts.bindingKey] else { throw EnrollmentWait.runtime }
        var bindings = try ProviderAccounts.decodeBindings(text)
        bindings.services = nil
        bindings.serviceVersion = nil
        bindings.fallback = nil
        var legacy = valid
        legacy[ProviderAccounts.bindingKey] = try ProviderAccounts.encoded(bindings)
        try PhonePrivateFile.write(Data(try ProviderAccounts.encoded(legacy).utf8), file)
        try KeychainHelper.migrateProviderAccounts()
        let main = try KeychainHelper.strictSnapshot()
        let cleaned = try ProviderAccounts.read(first)
        let resolved = try ProviderAccounts.extra(cleaned, main: main)
        check("PM18 startup removes physical copies", cleaned[service] == nil && cleaned[provider] == nil &&
              !resolved.needsMigration && resolved.bindings?.bootstrap == false)
        check("PM19 shared accounts remain usable", resolved.store[provider] == "fixture-provider" &&
              resolved.store[service] == "fixture-search")
        let upgradedBytes = try Data(contentsOf: file)
        let upgraded = try ProviderAccounts.decode(upgradedBytes)
        let current = try ProviderAccounts.extra(upgraded, main: main)
        check("PM20 legacy bootstrap is converted", !current.needsMigration && current.bindings?.services != nil &&
              upgraded[provider] == nil && upgraded[service] == nil && current.store[service] == "fixture-search")
        check("PM21 key spelling is byte exact", !ProviderAccounts.samePhysicalStore(["é": "v"], ["e\u{301}": "v"]))
        check("PM22 value spelling is byte exact", !ProviderAccounts.samePhysicalStore(["k": "é"], ["k": "e\u{301}"]))

        // Even valid JSON with one extra byte in the binding is a different value.
        guard var reference = current.bindings else { throw EnrollmentWait.runtime }
        reference.bootstrap = true
        var different = upgraded
        different[ProviderAccounts.bindingKey] = try ProviderAccounts.encoded(reference) + " "
        try PhonePrivateFile.write(Data(try ProviderAccounts.encoded(different).utf8), file)
        try KeychainHelper.migrateProviderAccounts()
        check("PM23 another binding difference requires conversion", try Data(contentsOf: file) == upgradedBytes)
    }

    func peerMigrationSection() async {
        let contacted = S4Flag()
        let complete = (try? await exercisePeerMigration(contacted)) != nil
        check("PM24 no provider or phone activity", !contacted.value && PhoneLinkService.productionLinksMade == 0 &&
              NoticeHTTPTransport.requestsStartedForTesting == 0)
        check("PM25 completed without assistant starts or bot sends", complete && startedProfiles.isEmpty && api.sent.isEmpty)
    }
}
