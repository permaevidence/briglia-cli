import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    /// The harness re-execs in a private installation. No polling, service
    /// start, pairing offer, socket, network or real account is needed.
    func mainIdentitySection() async throws {
        let home = UpgradeService.installDir
        let config = StoragePaths.configRoot
        let data = StoragePaths.dataRoot
        let paths = AssistantRegistry.Paths.live
        guard home.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix),
              [config, data, paths.root, paths.machine, AssistantProfile.extraConfigRoot("probe"),
               AssistantProfile.extraDataRoot("probe"), MachinePaths.defaultConfigRoot(),
               MachinePaths.defaultDataRoot()].allSatisfy({
                   $0.resolvingSymlinksInPath().path.hasPrefix(home.path + "/home/")
               }) else { throw EnrollmentWait.owner }
        if AssistantProfile.isExtra { return try extraIdentitySection() }

        unsetenv(AssistantProfile.experimentalKey)
        unsetenv(PhoneExperiment.key)
        guard !CoordinationMode.active, SoloPublication.enter() else { throw EnrollmentWait.owner }
        let settings = HostStoredState.settingsFile
        let field = KeychainHelper.phoneLinkKeyKey
        let fixture = ["fixture": "private value", KeychainHelper.assistantNameKey: "Main",
                       ProviderProfiles.openaiModelKey: "fixture-model", "opaque": "e\u{301}"]
        guard try PhonePrivateFile.info(settings) == nil else { throw EnrollmentWait.owner }
        try KeychainHelper.saveBatch(fixture.mapValues { Optional($0) })
        let original = try Data(contentsOf: settings)
        let manager = ConversationManager()
        manager.isPolling = true
        manager.startupRecoveryDone = true
        manager.runMode = .full
        check("manager without live lease cannot admit creation", (try? DirectoryObservations.Owner(manager)) == nil)
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer {
            HostDir.beforeFinalLookForTesting = nil
            HostDir.failReplaceFlushForTesting = nil
            SettingsSupersede.uninstall()
            SettingsClient.inProcessWriter = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            if lease.held { lease.release() }
        }
        let roster = try MachineDirectory().prepare(wait: 0)
        manager.activateUpgradeWorker(lease, kind: "daemon")
        let owner = try DirectoryObservations.Owner(manager)
        let caller = AssistantLifecycle.Caller.local(installation: "scratch", caller: "local")
        func request(_ current: @escaping @Sendable () -> Bool = { true }) -> MainIdentity.LocalCreation {
            .init(caller: caller, operationID: "add") { source, id in
                guard case .local("scratch", "local") = source, id == "add" else { return false }
                return current()
            }
        }
        func proof(_ admission: MainIdentity.LocalCreation) async -> LinkPublicKey? {
            do { return try await owner.provisionForLocalCreation(admission) }
            catch {
                check("refusal contains only public failure", (error as? MachineDirectory.Failure) == .unavailable)
                return nil
            }
        }
        func refused(_ label: String, _ admission: MainIdentity.LocalCreation? = nil) async {
            let before = try? Data(contentsOf: settings)
            let key = await proof(admission ?? request())
            check(label, key == nil && (try? Data(contentsOf: settings)) == before &&
                  manager.phoneLink == nil && manager.mainIdentityRequest == nil)
        }
        await refused("missing settings owner")
        SettingsClient.inProcessWriter = manager.settingsWriter
        await refused("missing settings hooks")
        SettingsSupersede.install()
        let gate = manager.settingsWriter.gate
        guard let token = await gate.acquire() else { throw EnrollmentWait.owner }
        await refused("settings commit in progress")
        gate.release(token)
        _ = manager.phoneStatus()
        _ = try MachineDirectory().status()
        let read = try? owner.prepare()
        check("startup, status and discovery never create a key", read == nil &&
              (try? Data(contentsOf: settings)) == original && manager.phoneLink == nil &&
              roster.members.count == 1 && !CoordinationMode.active)
        let physical = PhonePublicIdentity.stored(in: config)
        let stamp = try physical.stamp()
        let sample = String(repeating: "1", count: 64)
        let qr = try LinkSecretKey(hex: sample)
        let denied: Void? = try? KeychainHelper.installFirstPhoneKey(sample, stamp: stamp) { true }
        check("extra-only primitive still refuses main", denied == nil && (try? physical.stamp()) == stamp)
        await refused("unauthenticated", request { false })
        setenv(PhoneExperiment.key, "0", 1)
        await refused("phone switch forced off")
        unsetenv(PhoneExperiment.key)
        manager.channels[.phone] = AppLocalChannel(onPhoto: { _, _, _ in }, onDocument: { _, _, _, _ in })
        await refused("a stale cached channel precludes creation")
        manager.channels.removeValue(forKey: .phone)
        await refused("no caller", .init(caller: .local(installation: "scratch", caller: ""), operationID: "id") { _, _ in true })
        let context = PhoneRequestContext(device: qr.publicKey, requestID: "phone", pairingGeneration: 1,
                                          wipeGeneration: 0, validity: PhoneRequestValidity())
        await refused("a phone cannot authorize local bootstrap", .init(caller: .phone(context), operationID: "id") { _, _ in true })
        let abandoned = request()
        abandoned.cancel()
        await refused("abandoned request", abandoned)
        let capture = SettingsCaptureBox(base: fixture)
        await SettingsCapture.$current.withValue(capture) { await refused("settings overlay") }
        manager.isPolling = false
        await refused("stopped manager")
        manager.isPolling = true
        manager.pauseAdmission()
        await refused("upgrade admission closed")
        manager.resumeAdmission()
        manager.isRestoringMind = true
        await refused("restore in progress")
        manager.isRestoringMind = false
        setenv(AssistantProfile.experimentalKey, "1", 1)
        await refused("coordination requires a member and monitor")
        unsetenv(AssistantProfile.experimentalKey)
        let fm = FileManager.default
        let secretsLock = config.appendingPathComponent("secrets.lock")
        let upgrades = data.appendingPathComponent("upgrade")
        for file in [MemoryReplacementLock.url, paths.identityLock, secretsLock, SettingsPendingStore.lockURL,
                     upgrades.appendingPathComponent("intents.lock"), UpgradeBarrier.Paths.live.lock] {
            let lock = try PhonePrivateFile.lock(file, exclusive: true, create: true)
            await refused("contended \(file.lastPathComponent)")
            lock.release()
        }
        let witness = upgrades.appendingPathComponent("pending-wipe")
        let broken = Data("{".utf8)
        for file in [witness, UpgradeBarrier.Paths.live.barrier, UpgradeBarrier.Paths.live.journal, UpgradeBarrier.Paths.live.installed,
                     ReplacementEpoch.url, SettingsPendingStore.url, PhoneGrantEpoch.url] {
            try PhonePrivateFile.write(broken, file)
            await refused("leaves unresolved \(file.lastPathComponent) alone")
            check("no recovery side effects", (try? Data(contentsOf: file)) == broken)
            try fm.removeItem(at: file)
        }
        var journal = SettingsPendingStore.Document()
        journal.attempts["local"] = .init(attempt: "local", operation: "commit", category: "local",
                                          clientRequestId: "test", label: "test", authEffect: false,
                                          secretsKeys: [], steps: ["intent"], startedAt: Date(timeIntervalSince1970: 1))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let pending = try encoder.encode(journal)
        try PhonePrivateFile.write(pending, SettingsPendingStore.url)
        await refused("unsettled settings commit")
        check("no supersession or recovery", (try? Data(contentsOf: SettingsPendingStore.url)) == pending)
        try fm.removeItem(at: SettingsPendingStore.url)
        for file in [settings, secretsLock, paths.firstAssistant, InstanceLease.lockURL] {
            let backup = file.appendingPathExtension("saved")
            try fm.moveItem(at: file, to: backup)
            await refused("missing \(file.lastPathComponent)")
            try fm.createSymbolicLink(at: file, withDestinationURL: backup)
            await refused("symlinked \(file.lastPathComponent)")
            try fm.removeItem(at: file)
            try fm.moveItem(at: backup, to: file)
        }
        let alias = config.appendingPathComponent("another-name")
        try fm.linkItem(at: settings, to: alias)
        await refused("hardlinked settings")
        try fm.removeItem(at: alias)
        guard chmod(settings.path, 0o644) == 0 else { throw EnrollmentWait.runtime }
        await refused("unsafe settings mode")
        guard chmod(settings.path, 0o600) == 0 else { throw EnrollmentWait.runtime }
        for text in ["", "{}", "{", "[]", #"{"x":0}"#, #"{"x":"1","x":"2"}"#,
                     #"{"\u00e9":"a","e\u0301":"b"}"#, #"{"phone_link_key":""}"#,
                     #"{"phone_link_key":"malformed"}"#, #"{"ada.phoneApp.enabled":"maybe"}"#,
                     #"{"ada.phoneApp.enabled":"false"}"#] {
            try PhonePrivateFile.write(Data(text.utf8), settings)
            await refused("invalid or disabled physical store")
        }
        try PhonePrivateFile.write(original, settings)
        for name in PhonePhysicalStore.linkFiles + [PhoneLinkEpoch.fileName, PhoneMainMembership.lockName,
            PhoneBlobs.hostsFileName, PhoneDelivery.pushOverrideFileName, ConversationManager.phoneMediaFileName] {
            let file = data.appendingPathComponent(name)
            try PhonePrivateFile.write(Data(), file)
            await refused("residual \(name)")
            try fm.removeItem(at: file)
        }
        let pairings = data.appendingPathComponent(LinkFile.pairings.rawValue)
        try fm.createSymbolicLink(at: pairings, withDestinationURL: data.appendingPathComponent("missing"))
        await refused("dangling Link path")
        try fm.removeItem(at: pairings)
        let ledger = paths.machine.appendingPathComponent(PhoneOperationStore.folder)
        try PrivateStorage.ensureDirectory(ledger)
        await refused("missing key alongside operation history")
        try fm.removeItem(at: ledger)

        // Exercise the same last validation the atomic writer uses, after
        // its private temporary file is flushed and before the rename.
        let allowed = S4Flag()
        allowed.set(true)
        HostDir.beforeFinalLookForTesting = { target in
            if target == settings.lastPathComponent { allowed.set(false) }
        }
        await refused("authority withdrawn just before commit", request { allowed.value })
        HostDir.beforeFinalLookForTesting = nil
        check("ran the pre-commit authority check", !allowed.value)
        let other = try JSONEncoder().encode(["different": "owner", field: sample])
        let replaced = S4Flag()
        HostDir.beforeFinalLookForTesting = { target in
            if target == settings.lastPathComponent { replaced.set((try? PhonePrivateFile.write(other, settings)) != nil) }
        }
        let stale = await proof(request())
        HostDir.beforeFinalLookForTesting = nil
        check("replacement cannot be overwritten", replaced.value && stale == nil && (try? Data(contentsOf: settings)) == other)
        try PhonePrivateFile.write(original, settings)
        let priorLock = secretsLock.appendingPathExtension("original")
        HostDir.beforeFinalLookForTesting = { target in
            if target == settings.lastPathComponent {
                try? fm.moveItem(at: secretsLock, to: priorLock)
                try? PhonePrivateFile.write(Data(), secretsLock)
            }
        }
        await refused("a replacement secrets lock cannot authorize the rename")
        HostDir.beforeFinalLookForTesting = nil
        try fm.removeItem(at: secretsLock)
        try fm.moveItem(at: priorLock, to: secretsLock)
        for file in [pairings, witness, ReplacementEpoch.url] {
            HostDir.beforeFinalLookForTesting = { target in
                if target == settings.lastPathComponent { try? PhonePrivateFile.write(Data("1\n".utf8), file) }
            }
            await refused("last check catches new \(file.lastPathComponent)")
            HostDir.beforeFinalLookForTesting = nil
            try fm.removeItem(at: file)
        }
        let moved = config.appendingPathExtension("previous")
        HostDir.beforeFinalLookForTesting = { target in
            if target == settings.lastPathComponent { try? fm.moveItem(at: config, to: moved) }
        }
        let changedRoot = await proof(request())
        HostDir.beforeFinalLookForTesting = nil
        try fm.moveItem(at: moved, to: config)
        let children = try fm.contentsOfDirectory(atPath: config.path)
        check("moved config fails and leaves no private staging file", changedRoot == nil &&
              (try? Data(contentsOf: settings)) == original && !children.contains { $0.hasPrefix(".secrets.json.tmp-") })

        try await mainIdentityRaces(owner, manager, lease, original)
        let idle = try JSONEncoder().encode(SettingsPendingStore.Document())
        try PhonePrivateFile.write(idle, SettingsPendingStore.url)
        let fresh = try DirectoryObservations.Owner(manager)
        let first = request()
        // The settings folder was moved to another disk, with a link in its place.
        let disk = config.appendingPathExtension("disk")
        try fm.moveItem(at: config, to: disk)
        try fm.createSymbolicLink(at: config, withDestinationURL: disk)
        guard chmod(disk.path, 0o755) == 0 else { throw EnrollmentWait.runtime }
        let exposed = try? await fresh.provisionForLocalCreation(request())
        guard chmod(disk.path, 0o700) == 0 else { throw EnrollmentWait.runtime }
        let writes = KeychainHelper._testWriteCount
        let made = try? await fresh.provisionForLocalCreation(first)
        try fm.removeItem(at: config)
        try fm.moveItem(at: disk, to: config)
        check("the first key is made through a link to the settings folder, unless others may open that folder",
              exposed == nil && made != nil)
        guard let key = made else { throw EnrollmentWait.runtime }
        let saved = try Data(contentsOf: settings)
        var decoded = try ProviderAccounts.decode(saved)
        let hex = decoded.removeValue(forKey: field)
        let info = try PhonePrivateFile.info(settings)
        let reread = try await fresh.provisionForLocalCreation(request())
        let replay = try? await fresh.provisionForLocalCreation(first)
        let directory = try fresh.prepare().read()
        check("one commit, fresh proof on retry, no admission reuse", reread == key && replay == nil &&
              KeychainHelper._testWriteCount == writes + 1 && saved == (try? Data(contentsOf: settings)))
        check("physical, cached and published identities agree", (try? physical.readOwn()) == key &&
              KeychainHelper.load(key: field) == hex && directory.computer == key && directory.entries.first?.identity.key == key)
        check("private mode and unrelated fields preserved", info.map { $0.st_mode & 0o777 == 0o600 } == true &&
              decoded == fixture && decoded["opaque"]?.utf8.elementsEqual("e\u{301}".utf8) == true)
        check("no pairing, registration or service startup", manager.phoneLink == nil && !CoordinationMode.active &&
              PhonePhysicalStore.linkFiles.allSatisfy { !fm.fileExists(atPath: data.appendingPathComponent($0).path) })
        let result = directory.json.encoded()
        check("only public evidence", hex.map { !result.contains($0) } == true &&
              !result.contains("private value") && !result.contains(settings.path))
        check("idle settings document unchanged", (try? Data(contentsOf: SettingsPendingStore.url)) == idle)
        let lost: Void? = try? PhoneLinkKeyStore.secretStore.save(qr)
        check("a QR save after an earlier absent read cannot replace the winner",
              lost == nil && saved == (try? Data(contentsOf: settings)))
        try PhonePrivateFile.write(original, settings)
        LiveEnrollment.register(manager, kind: "daemon")
        let restart = try DirectoryObservations.Owner(manager)
        let missing = try? await restart.provisionForLocalCreation(request())
        check("prior public directory prevents silent rekey", missing == nil && original == (try? Data(contentsOf: settings)))
        // QR historically treats an empty field as absent. Only the local
        // creation primitive above must refuse that ambiguous input.
        try KeychainHelper.save(key: field, value: "")
        try PhoneLinkKeyStore.secretStore.save(qr)
        let existing = try Data(contentsOf: settings)
        let preserved = try await restart.provisionForLocalCreation(request())
        check("QR winner is preserved byte for byte", preserved == qr.publicKey && existing == (try? Data(contentsOf: settings)))
        try await resetIdentity(restart, manager, original, before: qr.publicKey, request: { request() })
        try PhonePrivateFile.write(existing, settings)

        let probe = AssistantProfile.extraConfigRoot("probe")
        try PrivateStorage.ensureDirectory(probe)
        let meta = AssistantProfile.Metadata(version: 1, name: "probe", displayName: "Probe",
                                             createdAt: Date(timeIntervalSince1970: 1), homeFolder: probe.path)
        try PhonePrivateFile.write(AssistantProfile.encodeMetadata(meta), AssistantProfile.metadataURL("probe"))
        let child = runChild(["--profile", "probe", "__stage4-selftest", "--child", "--only", "main-identity"],
                             extra: [AssistantProfile.experimentalKey: "1"])
        check("real extra still owns its first key", child.status == 0 && existing == (try? Data(contentsOf: settings)))
        lease.release()
        let expired = try? await restart.provisionForLocalCreation(request())
        check("released lease cannot return even an existing proof", expired == nil)
    }

    /// After a finished "Reset phone link" there is no phone, so a new key
    /// can be made when it is needed, whatever the reset left. Here also
    /// after a restart: no phone link, and the messages of before released.
    private func resetIdentity(_ owner: DirectoryObservations.Owner, _ manager: ConversationManager, _ original: Data,
                               before: LinkPublicKey, request: () -> MainIdentity.LocalCreation) async throws {
        let settings = HostStoredState.settingsFile
        let data = StoragePaths.dataRoot
        let fm = FileManager.default
        func ask() async -> (refusal: MachineDirectory.Failure?, key: LinkPublicKey?) {
            var refusal: MachineDirectory.Failure?
            do { _ = try owner.prepare() } catch { refusal = error as? MachineDirectory.Failure }
            return (refusal, try? await owner.provisionForLocalCreation(request()))
        }
        try PhonePrivateFile.write(original, settings)
        let epoch = PhoneLinkEpoch.url(data)
        guard PhoneLinkEpoch.writeFresh(directory: data) == .written else { throw EnrollmentWait.runtime }
        let written = try Data(contentsOf: epoch)
        let pairings = data.appendingPathComponent(LinkFile.pairings.rawValue)
        try PhonePrivateFile.write(Data("{}".utf8), pairings)
        let unfinished = await ask()
        try fm.removeItem(at: pairings)
        try PhonePrivateFile.write(Data("{".utf8), epoch)
        let unreadable = await ask()
        try PhonePrivateFile.write(written, epoch)
        check("a reset that did not finish or can't be read asks for another reset",
              [unfinished, unreadable].allSatisfy { $0.refusal == .phoneReset && $0.key == nil } &&
              (try? Data(contentsOf: settings)) == original)

        let left = [PhoneMainMembership.documentName, PhoneMainMembership.lockName, PhoneBlobs.recordsFileName,
                    PhoneBlobs.hostsFileName, ConversationManager.phoneMediaFileName].map { data.appendingPathComponent($0) }
        for file in left { try PhonePrivateFile.write(Data(), file) }
        let changes = [PhoneOperationStore.folder, "assistant-operations"]
            .map { AssistantRegistry.Paths.live.machine.appendingPathComponent($0) }
        for folder in changes { try PrivateStorage.ensureDirectory(folder) }
        Prefs.store.set(Date().timeIntervalSince1970, forKey: ConversationManager.phoneCarriersReleasedKey)
        defer { Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey) }
        let finished = await ask()
        let again = await ask()
        let published = try? owner.prepare().read()
        check("a finished reset does not keep this computer from a new key, made once",
              finished.refusal == .missingKey && finished.key != nil && finished.key != before &&
              again.refusal == nil && again.key == finished.key && published?.computer == finished.key &&
              manager.phoneLink == nil)
        for file in left + changes + [epoch] { try fm.removeItem(at: file) }
    }

    private func extraIdentitySection() throws {
        let root = StoragePaths.configRoot
        guard AssistantProfile.selectedName == "probe", root == AssistantProfile.extraConfigRoot("probe") else {
            throw EnrollmentWait.owner
        }
        let own = PhonePublicIdentity.stored(in: root)
        try PhonePrivateFile.write(Data(#"{"extra":"only"}"#.utf8), HostStoredState.settingsFile)
        let lock = try PhonePrivateFile.lock(root.appendingPathComponent("secrets.lock"), exclusive: true, create: true)
        lock.release()
        let sample = String(repeating: "2", count: 64)
        let before = try own.stamp()
        try KeychainHelper.installFirstPhoneKey(sample, stamp: before) { true }
        let again: Void? = try? KeychainHelper.installFirstPhoneKey(sample, stamp: own.stamp()) { true }
        let expected = try LinkSecretKey(hex: sample).publicKey
        check("extra-only compare and set remains single use", again == nil && (try? own.readOwn()) == expected)
    }
}
