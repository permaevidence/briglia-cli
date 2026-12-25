#if os(macOS) && SWIFT_PACKAGE
import BrigliaLink
import Darwin
import Foundation

extension Stage4Harness {
    func workerPublicSection() async {
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let roots = [StoragePaths.configRoot, StoragePaths.dataRoot, MachinePaths.sharedRoot(),
                     AssistantProfile.extraDataRoot("work"), AssistantProfile.extraConfigRoot("work")]
        let isolated = RuntimeSeams.isDev && only == "worker-public" && process.processName == Stage4Selftest.linkName &&
            root.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix) && root.resolvingSymlinksInPath().path == root.path &&
            env["HOME"] == home && env["CFFIXED_USER_HOME"] == home && FileManager.default.homeDirectoryForCurrentUser.path == home &&
            env["TMPDIR"] == root.path + "/tmp/" && env[LandingZone.testRootKey] == root.path + "/landing" &&
            env["XDG_CONFIG_HOME"] == home + "/.config" && env["XDG_DATA_HOME"] == home + "/.local/share" &&
            AssistantProfile.isDefault && MemberEntry.current == nil && !InstanceLease.isHeldInThisProcess &&
            SettingsClient.inProcessWriter == nil && AssistantControl.startOverride != nil &&
            TelegramBotService.transportOverrideForTesting != nil && roots.allSatisfy {
                $0.resolvingSymlinksInPath().path.hasPrefix(home + "/") && !FileManager.default.fileExists(atPath: $0.path)
            }
        check("WU01 direct child in unused private home", isolated)
        guard isolated else { return }
        let contacted = S4Flag()
        let complete = (try? await exerciseWorkerPublic(contacted)) != nil
        finishWorkerPublic(complete && !contacted.value)
    }

    private func exerciseWorkerPublic(_ contacted: S4Flag) async throws {
        typealias File = PhonePrivateFile
        typealias Public = WorkerPickerPublic
        let features = "unified_updates,host_api_max=1,runner_v1"
        unsetenv(AssistantProfile.experimentalKey)
        setenv(PhoneExperiment.key, "0", 1)
        setenv(HostContext.featuresKey, features, 1)
        setenv(Prefs.testSuitePrefixKey, Stage4Selftest.linkName + "-", 1)
        ConversationManager.upgradeFetchForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
        KeyedHTTP.hopForTesting = { _ in contacted.set(true); throw EnrollmentWait.runtime }
        OpenRouterProviderPin.fetchOverride = { _, _ in contacted.set(true); throw EnrollmentWait.runtime }
        defer {
            HostDir.beforeFinalLookForTesting = nil
            ConversationManager.upgradeFetchForTesting = nil
            KeyedHTTP.hopForTesting = nil
            OpenRouterProviderPin.fetchOverride = nil
            HostContext.setForTesting(nil)
            unsetenv(HostContext.featuresKey)
            unsetenv(PhoneExperiment.key)
            unsetenv(Prefs.testSuitePrefixKey)
            setenv(AssistantProfile.experimentalKey, "1", 1)
        }
        var launch = HostContext.read(environment: [HostContext.hostKey: "mac-app/1",
            HostContext.featuresKey: features, HostContext.nonceKey: "fixture"], pid: getpid(), headless: true)
        launch.parent = HostPeer.runnerParent()
        HostContext.setForTesting(launch)
        try StoragePaths.ensureRootsChecked()
        guard HostPeer.liveRunnerHost(launch), !CoordinationMode.active, SoloPublication.enter()
        else { throw EnrollmentWait.owner }
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { if lease.held { lease.release() } }
        let secret = String(repeating: "2", count: 64)
        let computer = try LinkSecretKey(hex: secret).publicKey
        let other = try LinkSecretKey(hex: String(repeating: "1", count: 64)).publicKey
        let settings = HostStoredState.settingsFile
        try KeychainHelper.saveBatch([KeychainHelper.assistantNameKey: "Main", KeychainHelper.phoneAppEnabledKey: "false",
                                      ProviderAccounts.backendMigrated: "1", KeychainHelper.phoneLinkKeyKey: secret,
                                      KeychainHelper.openRouterApiKeyKey: "fixture-router", KeychainHelper.openRouterModelKey: "lab/first"])
        let intent = HostIntent.Record(desired: HostIntent.running, counter: 1, writer: "app", at: 1)
        try HostFiles.write(JSONEncoder().encode(intent), to: HostFiles.intent)
        try File.lock(HostFiles.intentLock, exclusive: true, create: true).release()
        try UpgradeIntentStore.live.withFiles(create: true) { _ in }
        let manager = ConversationManager()
        manager.turnResponseForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
        manager.isPolling = true
        manager.runMode = .full
        manager.startupRecoveryDone = true
        manager.appliedEmailState = .current
        manager.activateUpgradeWorker(lease, kind: "daemon")
        SettingsClient.inProcessWriter = manager.settingsWriter
        SettingsSupersede.install()
        let server = AppChatSocketServer.shared
        defer {
            server.stop()
            SettingsSupersede.uninstall()
            SettingsClient.inProcessWriter = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
            MemberEntry.setTestMember(nil)
        }
        server.start(manager: manager)
        let path = AppChatSocketServer.socketURL.path
        _ = try LiveRename.socketIdentity(AppChatSocketServer.socketURL)
        let prepare = "assistant_delete_prepare"
        let line = #"{"type":"assistant_delete_prepare","ref":"wu","instance_id":"\#(launch.instanceID)","image":\#(launch.image)}"#
        func exchange(_ request: String, _ method: String) async throws -> LinkJSON {
            try await PhoneEnrollmentSocket.io {
                guard var client = TestChatClient.connect(path: path) else { throw EnrollmentWait.owner }
                defer { client.closeConnection() }
                client.sendRaw(request + "\n")
                guard let event = client.readEvent(ofType: method + "_result", timeoutSeconds: 30)
                else { throw EnrollmentWait.runtime }
                return try LinkJSON.parse(bytes: Array(JSONSerialization.data(withJSONObject: event)), maximumBytes: 96_000)
            }
        }
        func directory() async throws -> ComputerDirectory {
            let reply = try await exchange(line, prepare)
            guard reply.members?.count == 4, reply.member("ok") == .bool(true), reply.member("ref") == .string("wu"),
                  let encoded = reply.member("directory")?.stringValue, let bytes = Data(base64Encoded: encoded),
                  bytes.base64EncodedString() == encoded else { throw EnrollmentWait.runtime }
            return try ComputerDirectory(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 24_000))
        }
        let file = Public.document
        let main = PhoneMainMembership.live
        let solo = try await directory()
        check("WU02 keyed solo prepare leaves projection absent", try solo.entries.count == 1 &&
              solo.computer == computer && File.info(file) == nil)
        let generation = solo.entries[0].identity.generation
        let work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        let first = AssistantRegistry.newRecord(name: "default", displayName: "Main", generation: generation)
        try installWorkerPublicExtra(generation, work)
        var registry = AssistantRegistry.Document(version: 1, records: [first, work])
        try MachineDirectory.assign(&registry)
        try AssistantRegistry.withLock(.live) { $0 = registry }
        let member = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant",
                                            sessionKind: "daemon", profile: first.name)
        MemberEntry.setTestMember(member)
        try SelftestOwnerImage.verifySidecar(member)
        manager.startUpgradeMonitor(poll: 3600)
        func read() throws -> Public.Evidence { try Public.read(generation: generation) }
        func refused() -> Bool { (try? read()) == nil }
        let poll = #"{"type":"host_status","ref":"wu"}"#
        let status = try await exchange(poll, "host_status")
        check("WU03 status cannot supply a missing identity", try status.member("instance_id") == .string(launch.instanceID) &&
              refused() && File.info(file) == nil)
        let foreign = String(repeating: launch.instanceID.first == "a" ? "b" : "a", count: 32)
        let wrong = line.replacingOccurrences(of: launch.instanceID, with: foreign)
        let stale = try await exchange(wrong, prepare)
        check("WU04 wrong primary refused before publication", try stale.member("ok") == .bool(false) && File.info(file) == nil)
        let original = try Data(contentsOf: settings)
        try File.write(Data("{".utf8), settings)
        let broken = try await exchange(line, prepare)
        check("WU05 unreadable settings cannot publish", try broken.member("ok") == .bool(false) && File.info(file) == nil)
        try File.write(original, settings)
        let pending = main.root.appendingPathComponent("upgrade/pending-wipe")
        let interrupted = S4Flag()
        HostDir.beforeFinalLookForTesting = { name in
            if name == file.lastPathComponent {
                interrupted.set(true)
                try? File.write(Data("pending".utf8), pending)
            }
        }
        let interruptedView = try await directory()
        HostDir.beforeFinalLookForTesting = nil
        check("WU06 reset before rename vetoes only the projection", try interrupted.value &&
              interruptedView.entries.count == 2 && File.info(file) == nil && File.info(pending) != nil)
        guard unlink(pending.path) == 0 else { throw EnrollmentWait.runtime }
        let view = try await directory()
        let initial = try read()
        check("WU07 checked directory and worker reader agree without a phone", view == interruptedView &&
              view.computer == computer && initial.current && initial.computer == computer && manager.phoneLink == nil)
        guard let bytes = try File.read(file, limit: 1024), let info = try File.info(file) else { throw EnrollmentWait.runtime }
        let text = String(decoding: bytes, as: UTF8.self)
        check("WU08 owner-only public data without settings or private key", info.st_mode & 0o777 == 0o600 &&
              text.contains(computer.hex) && text.contains(generation) && !text.contains(secret) &&
              !text.contains("fixture-router") && !text.contains("lab/first") && !text.contains("Work"))
        check("WU09 no membership or link artifacts created", try File.info(main.lockURL) == nil &&
              PhonePhysicalStore.linkFiles.allSatisfy { try File.info(main.root.appendingPathComponent($0)) == nil })
        check("WU10 another primary generation denied", (try? Public.read(generation: work.generation)) == nil)
        let repeated = try await directory()
        check("WU11 unchanged prepare does not replace evidence", repeated == view && initial.current)
        let wrongKey = Data(text.replacingOccurrences(of: computer.hex, with: other.hex).utf8)
        try File.write(wrongKey, file)
        check("WU12 wrong public key and retained evidence denied", !initial.current && refused())
        let unaffected = try await directory()
        check("WU13 corrupt projection preserved without changing the roster", try unaffected == view && File.read(file) == wrongKey)
        try File.write(bytes + Data(" ".utf8), file)
        check("WU14 noncanonical projection denied", refused())
        try File.write(bytes, file)
        let restored = try read()
        try KeychainHelper.save(key: KeychainHelper.openRouterModelKey, value: "lab/second")
        check("WU15 primary model replacement invalidates held and fresh reads", !restored.current && refused())
        _ = try await exchange(poll, "host_status")
        check("WU16 polls never repair stale evidence", try refused() && File.read(file) == bytes)
        let refreshed = try await directory()
        let fresh = try read()
        check("WU17 next prepare rebinds the same key to the new settings", try refreshed == view &&
              fresh.computer == computer && fresh.current && File.read(file) != bytes)
        let updated = try Data(contentsOf: settings)
        try File.write(Data("pending".utf8), pending)
        check("WU18 pending wipe blocks fresh and retained evidence", !fresh.current && refused())
        guard unlink(pending.path) == 0 else { throw EnrollmentWait.runtime }
        let epoch = PhoneLinkEpoch.url(main.root)
        try File.write(Data(#"{"v":1,"epoch":"11111111111111111111111111111111"}"#.utf8), epoch)
        check("WU19 reset epoch invalidates prior prepare", refused())
        guard unlink(epoch.path) == 0 else { throw EnrollmentWait.runtime }
        let beforeReplacement = try read()
        try ReplacementEpoch.advance()
        check("WU20 memory replacement expires the prior binding", !beforeReplacement.current && refused())
        _ = try await directory()
        let beforeRename = try read()
        guard let installed = try AssistantRegistry.read(.live) else { throw EnrollmentWait.runtime }
        var renamed = installed
        renamed.records[1].displayName = "Changed"
        try AssistantRegistry.write(renamed, .live)
        check("WU21 changed target spelling disallows reuse", !beforeRename.current && refused())
        try AssistantRegistry.write(installed, .live)
        _ = try await directory()
        let beforeLease = try read()
        member.release()
        check("WU22 primary lease loss invalidates retained and new reads", !beforeLease.current && refused())
        let next = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant",
                                          sessionKind: "daemon", profile: first.name)
        MemberEntry.setTestMember(next)
        check("WU23 another owner needs a new prepare", refused())
        _ = try await directory()
        let prePair = try read()
        let pairings = Data(#"{"v":1,"wipe":0,"pairings":0,"devices":[],"retired":[]}"#.utf8)
        try File.write(pairings, main.pairings)
        check("WU24 incomplete pairing cannot fall back", !prePair.current && refused())
        // Nobody else writes the list of iPhones with iPhone access off.
        let listed = try await directory()
        let paired = try read()
        guard let membership = try File.read(main.document) else { throw EnrollmentWait.runtime }
        check("WU25 a prepare writes the list of iPhones that is missing, and it works", listed == view &&
              paired.computer == computer && paired.current && manager.phoneLink == nil)
        try File.write(Data("{".utf8), main.document)
        check("WU26 damaged membership blocks fallback", !paired.current && refused())
        try File.write(membership, main.document)
        try File.write(Data("bad".utf8), main.pairings)
        check("WU27 broken committed pairings block fallback", refused())
        try File.write(pairings, main.pairings)
        // A well-formed, checksummed journal for a different computer must
        // not supersede the verified primary, even with no active devices.
        guard let saved = try main.record() else { throw EnrollmentWait.runtime }
        let conflict = PhoneMainMembership.Record(version: saved.version, identity: saved.identity, computer: other.hex,
            epoch: saved.epoch, stamp: saved.stamp, active: saved.active, exits: saved.exits)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = String(decoding: try encoder.encode(conflict), as: UTF8.self)
        let conflicting = "{\"record\":\(body),\"checksum\":\"\(SettingsDigest.of(body))\"}"
        try File.write(Data(conflicting.utf8), main.document)
        check("WU28 conflicting membership key denied", try main.record() == conflict && refused())
        try File.write(membership, main.document)
        try File.write(updated, settings)
        // With iPhone access off nothing renews the stamp in the list of
        // iPhones. The key in the settings tells whether it still counts.
        let same = try await directory()
        let resaved = try read()
        var rekeyed = try JSONDecoder().decode([String: String].self, from: updated)
        rekeyed[KeychainHelper.phoneLinkKeyKey] = String(repeating: "1", count: 64)
        try File.write(JSONEncoder().encode(rekeyed), settings)
        let replaced = refused()
        try File.write(updated, settings)
        check("WU29 settings saved again keep the list with the same key, never with another, and a prepare leaves it alone", try
              same == view && resaved.computer == computer && !resaved.current && replaced &&
              main.record()?.stamp != main.identity.stamp() && File.read(main.document) == membership)
        let local = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(work.name))
        check("WU30 no shared or Link secrets copied and no primary settings change", try local.count == 1 &&
              local[KeychainHelper.assistantNameKey] == work.displayName && Data(contentsOf: settings) == updated)
    }

    private func finishWorkerPublic(_ complete: Bool) {
        check("WU31 complete without launches, model, transport or phone", complete &&
              startedProfiles.isEmpty && api.sent.isEmpty && PhoneLinkService.productionLinksMade == 0)
    }

    // A stopped extra's public mirror, built independently without a profile
    // launch. The real directory resolver checks it on every prepare.
    private func installWorkerPublicExtra(_ main: String, _ work: AssistantRegistry.Record) throws {
        typealias File = PhonePrivateFile
        let config = AssistantProfile.extraConfigRoot(work.name)
        let data = AssistantProfile.extraDataRoot(work.name)
        for root in [config, data] { try PrivateStorage.ensureDirectory(root, mode: 0o700) }
        let meta = AssistantProfile.Metadata(version: 1, name: work.name, displayName: work.displayName,
                                             createdAt: Date(timeIntervalSince1970: 1), homeFolder: data.path)
        let metadata = AssistantProfile.metadataURL(work.name)
        try File.write(AssistantProfile.encodeMetadata(meta), metadata)
        try File.write(Data(), config.appendingPathComponent("secrets.lock"))
        try File.write(JSONEncoder().encode([KeychainHelper.assistantNameKey: work.displayName]),
                       config.appendingPathComponent("secrets.json"))
        guard let info = try File.info(metadata), let store = try File.info(config.appendingPathComponent("secrets.json"))
        else { throw EnrollmentWait.runtime }
        let parts = [DirectoryIdentity.stamp(store), DirectoryIdentity.stamp(info), "-", SettingsDigest.of(work.displayName)]
        let scope = SettingsDigest.of([main, work.name, work.generation].joined(separator: "/"))
        let record: [String: Any] = ["version": 1, "scope": scope, "basis": SettingsDigest.of(parts.joined(separator: "/")),
                                     "reset": SettingsDigest.of(PhoneLinkEpoch.none), "key": "none"]
        let checksum = RuntimeFS.sha256(try JSONSerialization.data(withJSONObject: record, options: .sortedKeys))
        let bytes = try JSONSerialization.data(withJSONObject: ["record": record, "checksum": checksum], options: .sortedKeys)
        try File.write(bytes, config.appendingPathComponent(DirectoryIdentity.fileName))
    }
}
#endif
