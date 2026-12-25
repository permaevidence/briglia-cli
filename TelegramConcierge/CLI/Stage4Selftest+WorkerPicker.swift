import Foundation
#if os(macOS) && SWIFT_PACKAGE
import BrigliaLink
import Darwin
#endif

extension Stage4Harness {
    // Direct child only. Select the scratch extra before resolving any
    // selected-profile statics, including the harness's usual data root.
    func workerPickerSection() async {
        #if os(macOS) && SWIFT_PACKAGE
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = URL(fileURLWithPath: process.arguments[0]).deletingLastPathComponent()
        let home = root.appendingPathComponent("home").path
        let isolated = RuntimeSeams.isDev && only == "worker-picker" && process.processName == Stage4Selftest.linkName &&
            root.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix) && root.resolvingSymlinksInPath().path == root.path &&
            env["HOME"] == home && FileManager.default.homeDirectoryForCurrentUser.path == home &&
            env["CFFIXED_USER_HOME"] == home && env["TMPDIR"] == root.path + "/tmp/" &&
            env["XDG_CONFIG_HOME"] == home + "/.config" && env["XDG_DATA_HOME"] == home + "/.local/share" &&
            env[LandingZone.testRootKey] == root.path + "/landing" && AssistantProfile.isDefault &&
            !InstanceLease.isHeldInThisProcess && MemberEntry.current == nil && SettingsClient.inProcessWriter == nil
        check("WP01 direct private child", isolated)
        guard isolated else { return }
        AssistantProfile.select("work")
        let roots = [StoragePaths.configRoot, StoragePaths.dataRoot, MachinePaths.defaultConfigRoot(),
                     MachinePaths.defaultDataRoot(), MachinePaths.sharedRoot()]
        let fresh = roots.allSatisfy {
            $0.resolvingSymlinksInPath().path.hasPrefix(home + "/") && !FileManager.default.fileExists(atPath: $0.path)
        } && StoragePaths.configRoot == AssistantProfile.extraConfigRoot("work") &&
            StoragePaths.dataRoot == AssistantProfile.extraDataRoot("work")
        check("WP02 unused worker and computer roots", fresh)
        guard fresh else { return }
        let contacted = S4Flag()
        setenv(PhoneExperiment.key, "0", 1)
        setenv(Prefs.testSuitePrefixKey, Stage4Selftest.linkName + "-", 1)
        ConversationManager.settingsRetrySecondsForTesting = 3600
        ConversationManager.upgradeFetchForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
        KeyedHTTP.hopForTesting = { _ in contacted.set(true); throw EnrollmentWait.runtime }
        OpenRouterProviderPin.fetchOverride = { _, _ in contacted.set(true); throw EnrollmentWait.runtime }
        TelegramBotService.transportOverrideForTesting = { [api] in api.handle($0) }
        AssistantControl.startOverride = { [weak self] in self?.startedProfiles.append($0); return "refused" }
        defer {
            HostLocalPicker.listingForTesting = nil
            SettingsPendingStore.afterWriteForTesting = nil
            ConversationManager.upgradeFetchForTesting = nil
            KeyedHTTP.hopForTesting = nil
            OpenRouterProviderPin.fetchOverride = nil
            TelegramBotService.transportOverrideForTesting = nil
            AssistantControl.startOverride = nil
            HostContext.setForTesting(nil)
            SettingsClient.inProcessWriter = nil
            MemberEntry.current?.release()
            MemberEntry.setTestMember(nil)
        }
        let completed = (try? await exerciseWorkerPicker(contacted)) != nil
        finishWorkerPicker(completed && !contacted.value)
        #else
        print("Worker picker requires the Mac CLI")
        failures += 1
        #endif
    }
}

#if os(macOS) && SWIFT_PACKAGE
extension Stage4Harness {
    private func exerciseWorkerPicker(_ contacted: S4Flag) async throws {
        typealias Runner = ExtrasRunner
        typealias File = PhonePrivateFile
        let paths = AssistantRegistry.Paths.live
        let main = PhoneMainMembership.live
        let config = MachinePaths.defaultConfigRoot()
        let settings = config.appendingPathComponent("secrets.json")
        let host = main.root.appendingPathComponent("host")
        let intent = host.appendingPathComponent("intent.json")
        try StoragePaths.ensureRootsChecked()
        for root in [config, main.root, host] { try PrivateStorage.ensureDirectory(root, mode: 0o700) }
        for lock in [host.appendingPathComponent("intent.lock"), config.appendingPathComponent("secrets.lock"),
                     StoragePaths.configRoot.appendingPathComponent("secrets.lock")] {
            try File.lock(lock, exclusive: true, create: true).release()
        }
        let running = HostIntent.Record(desired: HostIntent.running, counter: 1, writer: "app", at: 1)
        try File.write(JSONEncoder().encode(running), intent)
        try UpgradeIntentStore.live.withFiles(create: true) { _ in }
        guard SoloPublication.enter() else { throw EnrollmentWait.owner }
        let first = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        let work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        var registry = AssistantRegistry.Document(version: 1, records: [first, work])
        try MachineDirectory.assign(&registry)
        try AssistantRegistry.withLock(paths) { $0 = registry }
        let meta = AssistantProfile.Metadata(version: 1, name: "work", displayName: "Work", createdAt: Date(),
                                             homeFolder: StoragePaths.dataRoot.path)
        try File.write(AssistantProfile.encodeMetadata(meta), AssistantProfile.metadataURL("work"))
        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let account = [ProviderAccounts.backendMigrated: "1", KeychainHelper.assistantNameKey: "Main",
                       KeychainHelper.openRouterApiKeyKey: "fixture-router", ProviderProfiles.openaiApiKeyKey: "fixture-api"]
        let original = try JSONEncoder().encode(account)
        try File.write(original, settings)
        let local = [KeychainHelper.assistantNameKey: "Work", KeychainHelper.phoneAppEnabledKey: "false",
                     ProviderProfiles.subscriptionModelKey: "lab", ProviderProfiles.openaiModelKey: HostContractPickerV2.api,
                     ProviderProfiles.openaiEffortKey: "low", KeychainHelper.openRouterModelKey: "lab/original",
                     KeychainHelper.openRouterReasoningEffortKey: "medium",
                     OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(.fresh(iid: "lab"))]
        let raw = try ProviderAccounts.compact(local, main: account, inherit: true)
        try File.write(JSONEncoder().encode(raw), HostStoredState.settingsFile)
        let dir = try Runner.directory(paths)
        guard let supervisor = dir.lock(Runner.lockName, waitSeconds: 0), let file = Runner.namedLock(dir)
        else { throw EnrollmentWait.owner }
        defer { supervisor.release() }
        let binding = try Runner.Binding.capture(generation: first.generation, counter: 1)
        let launch = Runner.Launch(owner: HostContext.newInstanceID(), mainGeneration: first.generation, drainOnly: false,
                                   binding: binding, origin: HostContext.newInstanceID())
        let endpoint = Runner.Endpoint(scope: launch.scope, instance: HostContext.newInstanceID(), pid: getpid(),
                                       start: ProcessIdentity.selfStartTime, device: file.device, inode: file.inode,
                                       origin: launch.origin)
        try dir.replace(Runner.address, with: JSONEncoder().encode(endpoint))
        let listings = WorkerListings()
        HostLocalPicker.listingForTesting = { await listings.fetch($0, $1) }
        SettingsSupersede.install()
        defer { SettingsSupersede.uninstall() }

        @MainActor func start() throws -> (ConversationManager, InstanceLease) {
            let state = HostContext.read(environment: [Supervisor.supervisedKey: "1"], pid: getpid(), headless: true)
            HostContext.setForTesting(state)
            var ticket = Runner.Ticket(scope: endpoint.scope, runner: endpoint.instance, mainGeneration: first.generation,
                                       profile: work.name, generation: work.generation, id: HostContext.newInstanceID())
            ticket.reservation = ticket.seal(launch)
            var grant = ticket.grant(launch)
            grant.binding = binding
            try dir.replace(Runner.ledger, with: JSONEncoder().encode(["work": Runner.Slot(ticket: ticket)]))
            let encoded = try JSONEncoder().encode(grant)
            setenv(Runner.workerKey, String(decoding: encoded, as: UTF8.self), 1)
            ExtrasWorker.enter()
            let folder = MemberLeases.extraDirectory(work.name, generation: work.generation)
            let member = try MemberLease.create(in: folder, role: "assistant", sessionKind: "daemon", profile: work.name)
            MemberEntry.setTestMember(member)
            let lease = try InstanceLease.acquire(label: "daemon").get()
            do {
                _ = try SettingsRecovery.run()
                DirectoryIdentity.refresh()
                let manager = ConversationManager()
                manager.turnResponseForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
                manager.runMode = .full
                manager.isPolling = true
                manager.startupRecoveryDone = true
                manager.appliedEmailState = .current
                SettingsClient.inProcessWriter = manager.settingsWriter
                manager.startUpgradeMonitor(poll: 3600)
                ExtrasWorker.ready(manager)
                return (manager, lease)
            } catch { lease.release(); throw error }
        }
        @MainActor func stop(_ manager: ConversationManager, _ lease: InstanceLease) {
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            SettingsClient.inProcessWriter = nil
            ExtrasWorker.finished()
            MemberEntry.current?.release()
            MemberEntry.setTestMember(nil)
            lease.release()
        }
        let (one, lease) = try start()
        defer { if lease.held { stop(one, lease) } }
        let target = try AssistantIdentity(id: work.name, generation: work.generation, key: nil)
        let scope = PickerService.Scope(computer: computer, target: target)
        let read = #"{"v":2,"computer":"\#(computer.hex)","target":\#(target.json.encoded())}"#
        @MainActor func request(_ manager: ConversationManager, _ operation: HostLocalPicker.Operation,
                                _ body: String, dropped: S4Flag? = nil) async throws -> LinkJSON {
            let picker = try await HostLocalPicker(manager, writer: manager.settingsWriter, connected: { dropped?.value != true })
            let response = await picker.handle(operation, Data(body.utf8))
            let bytes = try response.get()
            let deliver = picker.delivery()
            guard try await PhoneEnrollmentSocket.io({ deliver() }) else { throw EnrollmentWait.owner }
            return try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 20_000)
        }
        @MainActor func refused(_ manager: ConversationManager, _ body: String) async -> Bool {
            (try? await request(manager, .read, body)) == nil
        }
        func pick(_ id: String, _ snapshot: LinkJSON, _ model: String, _ slug: String) throws -> AssistantOperation {
            guard let basis = snapshot.member("basis")?.stringValue else { throw EnrollmentWait.runtime }
            let selection = try PickerSelection(provider: "openrouter", model: model, effort: .high, host: .company(slug))
            return try AssistantOperation(localExtraComputer: computer, target: target, operationID: id,
                                          choice: .init(basis: basis, selection: selection))
        }

        check("WP03 no computer identity inferred from request", await refused(one, read))
        let identity = PhonePublicIdentity(stamp: main.identity.stamp, readOwn: { computer })
        let publisher = PhoneMainMembership(root: main.root, identity: identity, registry: paths.root, storeLock: main.storeLock)
        try File.write(Data(#"{"v":1,"wipe":0,"pairings":0,"devices":[],"retired":[]}"#.utf8), main.pairings)
        publisher.refresh(key: computer)
        try ProviderProfiles.activate(.openai)
        let initial = try await request(one, .read, read)
        check("WP04 selected worker and shared accounts with unusable ChatGPT login", initial.member("active") == .string("openai") &&
              initial.member("target") == target.json && initial.member("computer") == .string(computer.hex) &&
              !initial.encoded().contains("fixture-") &&
              initial.member("providers")?.arrayValue?.contains(where: { $0.member("id") == .string("chatgpt") }) == false)
        let pure = try LocalExtraPicker(scope: scope)
        let store = try KeychainHelper.strictSnapshot()
        check("WP05 dictionary projection still refuses a configured login", (try? pure.project(store, epoch: 0)) == nil)
        let foreign = read.replacingOccurrences(of: "work", with: "coder")
        check("WP06 sibling cannot use this worker", await refused(one, foreign))
        check("WP07 generation must match", await refused(one, read.replacingOccurrences(of: work.generation, with: first.generation)))
        let other = "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
        check("WP08 computer must match", await refused(one, read.replacingOccurrences(of: computer.hex, with: other)))
        let idle = try pick("idle", initial, "lab/proposed", "fireworks")
        let body = idle.json.encoded()
        check("WP09 public decoder and ordinary scope remain keyed", (try? AssistantOperation(json: idle.json)) == nil &&
              (try? PickerSnapshot(json: initial)) == nil && !scope.matches(idle))
        let phone = UpgradeAuthority.phone(device: other, pairing: "test", generation: 1, link: other, wipe: 0)
        check("WP10 unkeyed intent is app only", PickerIntent(idle, authority: .app).operation == idle &&
              PickerIntent(idle, authority: phone).operation == nil && PickerIntent(idle, authority: .terminal).operation == nil)
        guard let basis = initial.member("basis")?.stringValue else { throw EnrollmentWait.runtime }
        let context = try PickerBasis(localExtraComputer: computer, target: target, basis: basis)
        let query = try PickerHostQuery(context: context, model: "lab/proposed")
        let hosts = try await request(one, .list, query.json.encoded())
        check("WP11 proposed listing uses shared credential", hosts.member("query") == query.json &&
              hosts.member("rows")?.arrayValue?.count == 2 && listings.models == [query.model])
        let unavailable = try pick("no-host", initial, "lab/proposed", "absent")
        let before = try Data(contentsOf: HostStoredState.settingsFile)
        let denial = try await request(one, .choose, unavailable.json.encoded())
        check("WP12 unavailable host never substituted", try denial.member("code") != .string("applied") &&
              Data(contentsOf: HostStoredState.settingsFile) == before)
        let applied = try await request(one, .choose, body)
        let saved = try KeychainHelper.strictSnapshot()
        check("WP13 idle choice commits exact host and effort", applied.member("code") == .string("applied") &&
              saved[KeychainHelper.openRouterModelKey] == query.model && saved[KeychainHelper.openRouterReasoningEffortKey] == "high" &&
              OpenRouterPinMap.effectivePin(saved, model: query.model) == ["fireworks"])
        let calls = listings.models.count
        let writes = KeychainHelper._testWriteCount
        check("WP14 replay after discarded result", try await request(one, .choose, body) == applied &&
              KeychainHelper._testWriteCount == writes && listings.models.count == calls)
        let conflict = try pick("idle", initial, query.model, "together")
        let conflictReply = try await request(one, .choose, conflict.json.encoded())
        check("WP15 same ID with different choice conflicts", conflictReply.member("code") == .string("conflict"))
        let obsolete = try await request(one, .list, query.json.encoded())
        check("WP16 stale listing needs no fetch", obsolete == PickerHosts(query: query, failure: .stale).json &&
              listings.models.count == calls)
        let after = try await request(one, .read, read)
        let next = try pick("later", after, "lab/queued", "together")
        one.activeRunId = UUID()
        let lost = S4Flag()
        SettingsPendingStore.afterWriteForTesting = { doc in
            if doc.slots["ai"]?.staged != nil { lost.set(true) }
        }
        let answer = try? await request(one, .choose, next.json.encoded(), dropped: lost)
        SettingsPendingStore.afterWriteForTesting = nil
        await one.settingsApplyTask?.value
        let waiting = try SettingsPendingStore.read()
        guard let stage = waiting.slots["ai"]?.staged else { throw EnrollmentWait.runtime }
        check("WP17 disconnected busy request still staged once", answer == nil && lost.value &&
              stage.change.pickerIntent?.operation == next && stage.change.writes.isEmpty && stage.change.deletes.isEmpty &&
              KeychainHelper._testWriteCount == writes)
        let pending = try await request(one, .read, read)
        check("WP18 pending visible without route change", pending.member("change")?.member("status") == .string("pending") &&
              pending.member("providers") == after.member("providers"))
        let replay = try await request(one, .choose, next.json.encoded())
        await one.settingsApplyTask?.value
        check("WP19 pending replay preserves ticket", try replay.member("code") == .string("pending") &&
              SettingsPendingStore.read().slots["ai"]?.staged?.ticket == stage.ticket && listings.models.count == calls + 1)
        stop(one, lease)
        await one.joinUpgradeWork()
        // Simulate exit after claiming the ticket but before writing intent.
        try SettingsPendingStore.update { doc in
            doc.slots["ai"]?.staged = nil
            doc.slots["ai"]?.active = .init(ticket: stage.ticket, attempt: UUID().uuidString, change: stage.change,
                                            state: "claimed", claimedAt: stage.stagedAt)
        }
        let (two, replacement) = try start()
        defer { stop(two, replacement) }
        var changed = registry
        changed.records[1].autostart = false
        try AssistantRegistry.write(changed, paths)
        await two.applyPendingSettingsIfAdmissible()
        check("WP20 recovery restages an interrupted claim and disabled worker cannot settle",
              try SettingsPendingStore.read().slots["ai"]?.staged?.ticket == stage.ticket &&
              KeychainHelper._testWriteCount == writes)
        changed = registry
        changed.records[1].state = "removing"
        changed.records[1].removingOp = UUID().uuidString.lowercased()
        try AssistantRegistry.write(changed, paths)
        check("WP21 pending deletion denies reads", await refused(two, read))
        try AssistantRegistry.write(registry, paths)
        let ledger = try Runner.workers(in: dir)
        guard var wrong = ledger, let slot = wrong["work"] else { throw EnrollmentWait.runtime }
        wrong["work"] = Runner.Slot(ticket: slot.ticket, worker: slot.worker, stopAuthorization: "stop")
        try dir.replace(Runner.ledger, with: JSONEncoder().encode(wrong))
        check("WP22 stopping slot denied", await refused(two, read))
        wrong["work"] = slot
        wrong["work"]?.worker?.lease = "another"
        try dir.replace(Runner.ledger, with: JSONEncoder().encode(wrong))
        check("WP23 replaced worker claim denied", await refused(two, read))
        try dir.replace(Runner.ledger, with: JSONEncoder().encode(["work": slot]))
        var damaged = waiting
        damaged.picker = PickerReceipt(id: stage.change.id, body: body)
        try SettingsPendingStore.update { $0 = damaged }
        await two.applyPendingSettingsIfAdmissible()
        check("WP24 mismatched pending body stays unclaimed", try SettingsPendingStore.read().slots["ai"]?.staged?.ticket == stage.ticket &&
              listings.models.count == calls + 1)
        try SettingsPendingStore.update { $0 = waiting }
        let interrupted = S4Flag()
        two.settingsWriter.beforeDecisionPointForTesting = { @MainActor in
            interrupted.set(true)
            two.admissionPaused = true
        }
        await two.applyPendingSettingsIfAdmissible()
        two.settingsWriter.beforeDecisionPointForTesting = nil
        two.admissionPaused = false
        check("WP25 ownership loss after claim prevents write", try interrupted.value &&
              SettingsPendingStore.read().slots["ai"]?.staged?.ticket == stage.ticket &&
              KeychainHelper._testWriteCount == writes)
        two.kickSettingsApply()
        await two.settingsApplyTask?.value
        let done = try SettingsPendingStore.read()
        let final = try KeychainHelper.strictSnapshot()
        check("WP26 fresh idle owner settles exactly once", done.stagedCategories.isEmpty && done.picker?.code == "applied" &&
              done.lastResults.filter({ $0.ticket == stage.ticket }).count == 1 && KeychainHelper._testWriteCount == writes + 1 &&
              final[KeychainHelper.openRouterModelKey] == "lab/queued" && OpenRouterPinMap.effectivePin(final, model: "lab/queued") == ["together"])
        let settledCalls = listings.models.count
        let settled = try await request(two, .choose, next.json.encoded())
        check("WP27 original operation returns applied after restart", settled.member("code") == .string("applied") &&
              listings.models.count == settledCalls && KeychainHelper._testWriteCount == writes + 1)
        let workerStore = try ProviderAccounts.read(StoragePaths.configRoot)
        check("WP28 main unchanged and no shared key copied", try Data(contentsOf: settings) == original &&
              workerStore[KeychainHelper.openRouterApiKeyKey] == nil && workerStore[KeychainHelper.phoneLinkKeyKey] == nil)
        try File.write(original, settings)
        check("WP29 stale public projection unavailable", await refused(two, read))
        publisher.refresh(key: computer)
        guard let state = HostContext.directoryLaunch?.state else { throw EnrollmentWait.owner }
        var moved = state
        moved.image += 1
        HostContext.setForTesting(moved)
        check("WP30 another process image has no admission", await refused(two, read))
        HostContext.setForTesting(state)
        var sibling = Runner.Ticket(scope: endpoint.scope, runner: endpoint.instance, mainGeneration: first.generation,
                                    profile: "coder", generation: work.generation, id: slot.ticket.id)
        sibling.reservation = sibling.seal(launch)
        guard var borrowed = slot.worker else { throw EnrollmentWait.owner }
        borrowed.proof = borrowed.signature(sibling.grant(launch))
        try dir.replace(Runner.ledger, with: JSONEncoder().encode(["coder": Runner.Slot(ticket: sibling, worker: borrowed)]))
        check("WP31 same process and lease under another profile denied", await refused(two, read))
        try dir.replace(Runner.ledger, with: JSONEncoder().encode(["work": slot]))
        let stopped = HostIntent.Record(desired: HostIntent.stopped, counter: 2, writer: "app", at: 2)
        try File.write(JSONEncoder().encode(stopped), intent)
        check("WP32 stopped computer refuses reads", await refused(two, read))
        try File.write(JSONEncoder().encode(running), intent)
        let current = try await request(two, .read, read)
        let resume = try pick("resume", current, "lab/proposed", "fireworks")
        let beforeResume = KeychainHelper._testWriteCount
        two.activeRunId = UUID()
        let queued = try await request(two, .choose, resume.json.encoded())
        await two.settingsApplyTask?.value
        check("WP33 current task retains its route", try queued.member("code") == .string("pending") &&
              KeychainHelper.strictSnapshot()[KeychainHelper.openRouterModelKey] == "lab/queued" &&
              KeychainHelper._testWriteCount == beforeResume)
        two.activeRunId = nil
        two.kickSettingsApply()
        await two.settingsApplyTask?.value
        await two.applyPendingSettingsIfAdmissible()
        let resumed = try await request(two, .choose, resume.json.encoded())
        check("WP34 task end settles once with no restart", try resumed.member("code") == .string("applied") &&
              KeychainHelper._testWriteCount == beforeResume + 1 &&
              KeychainHelper.strictSnapshot()[KeychainHelper.openRouterModelKey] == "lab/proposed")
        // The first iPhone is connected while a choice waits. With it this
        // assistant gets its key.
        two.activeRunId = UUID()
        let crossing = try pick("crossing", try await request(two, .read, read), "lab/queued", "together")
        let asked = try await request(two, .choose, crossing.json.encoded())
        await two.settingsApplyTask?.value
        var keyedStore = try ProviderAccounts.read(StoragePaths.configRoot)
        let fixture = String(repeating: "2", count: 64)
        keyedStore[KeychainHelper.phoneLinkKeyKey] = fixture
        try File.write(JSONEncoder().encode(keyedStore), HostStoredState.settingsFile)
        check("WP35 unpublished identity replacement denied", await refused(two, read))
        DirectoryIdentity.refresh()
        let keyed = try AssistantIdentity(id: work.name, generation: work.generation, key: LinkSecretKey(hex: fixture).publicKey)
        let keyedRead = read.replacingOccurrences(of: target.json.encoded(), with: keyed.json.encoded())
        let shown = try? PickerSnapshot(json: await request(two, .read, keyedRead))
        two.activeRunId = nil
        two.kickSettingsApply()
        await two.settingsApplyTask?.value
        await two.applyPendingSettingsIfAdmissible()
        check("WP47 a choice made before the first iPhone was connected is shown and applied", try
              asked.member("code") == .string("pending") && shown?.context.target == keyed &&
              shown?.change?.status == .pending && shown?.change?.operationID == crossing.operationID &&
              SettingsPendingStore.read().stagedCategories.isEmpty && SettingsPendingStore.read().picker?.code == "applied" &&
              KeychainHelper.strictSnapshot()[KeychainHelper.openRouterModelKey] == "lab/queued")
        let lostKey = try? await request(two, .choose, resume.json.encoded())
        check("WP36 no fallback after publication", await refused(two, read) && lostKey == nil)
        let snapshot = try PickerSnapshot(json: await request(two, .read, keyedRead))
        check("WP37 keyed reader omits old local receipt", snapshot.context.target == keyed && snapshot.change == nil)
        let choice = try HostContractPickerV2.operation("keyed", snapshot, "openai", HostContractPickerV2.api, .medium)
        let result = try AssistantOperationResult(json: await request(two, .choose, choice.json.encoded()))
        check("WP38 keyed choice retains ordinary result grammar", try result.matches(choice) && result.code == .applied &&
              Data(contentsOf: settings) == original && AssistantRegistry.read(paths) == registry)
        let outdated = try HostContractPickerV2.operation("old", snapshot, "openai", HostContractPickerV2.api, .low)
        let rejected = try AssistantOperationResult(json: await request(two, .choose, outdated.json.encoded()))
        check("WP39 old displayed basis cannot change the route", rejected.matches(outdated) && rejected.code == .stale)
        two.admissionPaused = true
        check("WP40 update pause blocks a new request", await refused(two, keyedRead))
        two.admissionPaused = false
        let retiring = try await HostLocalPicker(two, writer: two.settingsWriter, connected: { true })
        let ready = try await retiring.handle(.read, Data(keyedRead.utf8)).get()
        let deliver = retiring.delivery()
        check("WP41 owner can still disclose keyed result", try await PhoneEnrollmentSocket.io { deliver() } && !ready.isEmpty)
        supervisor.release()
        let discarded = try await PhoneEnrollmentSocket.io { !deliver() }
        check("WP42 runner loss suppresses queued reply and new reads", await refused(two, keyedRead) && discarded)

        // That runner crashed. The app starts the next one, which takes this
        // worker over with the claim it already has.
        @MainActor func toldToTryAgain() async -> Bool {
            do { _ = try await request(two, .read, keyedRead); return false }
            catch { return error as? MachineDirectory.Failure == .busy }
        }
        func takeOver(_ counter: Int) throws -> Runner.Session {
            guard let last = try Runner.read(Runner.Endpoint.self, Runner.address, in: dir),
                  let lock = dir.lock(Runner.lockName, waitSeconds: 0) else { throw EnrollmentWait.owner }
            let crashed = Runner.Endpoint(scope: last.scope, instance: last.instance, pid: last.pid, start: "earlier",
                                          device: last.device, inode: last.inode, origin: last.origin)
            try dir.replace(Runner.address, with: JSONEncoder().encode(crashed))
            var next = launch
            next.binding?.counter = counter
            next.origin = HostContext.newInstanceID()
            next.predecessor = crashed
            return try Runner.Session(paths: paths, lock: lock, launch: next, independent: false)
        }
        @MainActor func chooses(_ id: String, _ effort: PickerEffort) async throws -> Bool {
            let shown = try PickerSnapshot(json: await request(two, .read, keyedRead))
            let choice = try HostContractPickerV2.operation(id, shown, "openai", HostContractPickerV2.api, effort)
            let reply = try AssistantOperationResult(json: await request(two, .choose, choice.json.encoded()))
            return reply.matches(choice) && reply.code == .applied
        }
        check("WP44 until the next runner is there the app is told to try again", await toldToTryAgain())
        let successor = try takeOver(1)
        let applies = try? await chooses("next-runner", .low)
        check("WP45 the next runner takes the same worker over and the app's choice goes on", applies == true &&
              successor.endpoint.instance != slot.ticket.runner && successor.slots["work"]?.ticket == slot.ticket)
        successor.lock.release()
        try File.write(JSONEncoder().encode(HostIntent.Record(desired: HostIntent.running, counter: 3, writer: "app", at: 3)), intent)
        let later = try takeOver(3)
        let again = try? await chooses("later-on", .medium)
        check("WP46 the same for a worker that outlived a quick Off and On", again == true &&
              later.slots["work"]?.ticket == slot.ticket)
        // iPhone access is off at the first assistant. The list of iPhones
        // from before stays, and nothing renews it when its settings are
        // saved again.
        var access = account
        access[KeychainHelper.phoneLinkKeyKey] = String(repeating: "0", count: 63) + "1"
        access[KeychainHelper.phoneAppEnabledKey] = "false"
        try File.write(JSONEncoder().encode(access), settings)
        main.refresh(key: computer)
        let listed = try File.read(main.document)
        let renewed = try main.record()?.stamp == main.identity.stamp()
        access[KeychainHelper.openRouterModelKey] = "lab/proposed"
        try File.write(JSONEncoder().encode(access), settings)
        let behind = try main.record()?.stamp != main.identity.stamp()
        let off = try? await chooses("access-off", .low)
        check("WP48 with iPhone access off the app still reads and changes this assistant's AI after the first one's settings were saved", try
              renewed && behind && off == true && File.read(main.document) == listed &&
              KeychainHelper.strictSnapshot()[ProviderProfiles.openaiEffortKey] == "low")

        // The installer puts a program in place without a record, so that of
        // an older update stays. Everything the app does with the other
        // assistants looks at it.
        let update = UpgradeBarrier.Paths.live
        let number = ReleaseSequence.compiled
        defer { for file in [update.installed, update.journal] { try? FileManager.default.removeItem(at: file) } }
        guard let image = FirstAddAdmission.executableIdentity, let responder = ResponderIdentity.compute()
        else { throw EnrollmentWait.installation }
        func manages() -> Bool {
            do { return try ExtrasAPI.installationMatches(ExtrasAPI.verifyInstallation(image, responder: responder)) }
            catch { return false }
        }
        func starts() -> Bool {
            do { _ = try ExtrasBoot.WorkerImage(); return true } catch { return false }
        }
        check("WP49 without a record the app can manage and start the others", manages() && starts())
        try UpgradeBarrier.writeFile(UpdateFixture.record(number - 1), to: update.installed)
        let managed = manages(), started = starts()
        let byHand = try? await chooses("by-hand", .medium)
        check("WP50 an older update's record keeps the app from nothing", managed && started && byHand == true,
              "manages \(managed), starts \(started), AI \(byHand == true)")
        try UpgradeBarrier.writeJournal(UpdateFixture.journal(.placed))
        check("WP51 in the middle of an update the app does nothing with the others", await refused(two, keyedRead)
              && !manages() && !starts())
        try FileManager.default.removeItem(at: update.journal)
        for (what, record) in [("a higher number", UpdateFixture.record(number + 1)),
                               ("another program", UpdateFixture.record(number, executable: "/another/briglia")),
                               ("another version", UpdateFixture.record(number, version: "0.0.1"))] {
            try UpgradeBarrier.writeFile(record, to: update.installed)
            check("WP52 a record with \(what) is refused", await refused(two, keyedRead) && !manages() && !starts())
        }
        try File.write(Data("damaged".utf8), update.installed)
        check("WP53 an unreadable record is refused", await refused(two, keyedRead) && !manages() && !starts())
        later.lock.release()
    }

    private func finishWorkerPicker(_ completed: Bool) {
        check("WP43 completed without model, network, phone or assistant starts", completed &&
              startedProfiles.isEmpty && api.sent.isEmpty && PhoneLinkService.productionLinksMade == 0)
    }
}

@MainActor private final class WorkerListings {
    var models: [String] = []
    func fetch(_ model: String, _ key: String) -> PhoneStateSnapshot.ListingFetch? {
        guard key == "fixture-router", ["lab/proposed", "lab/queued"].contains(model) else { return nil }
        models.append(model)
        return HostContractPickerV2.endpoints(["fireworks", "together"])
    }
}
#endif
