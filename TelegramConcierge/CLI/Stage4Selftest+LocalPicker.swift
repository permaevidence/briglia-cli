#if os(macOS)
import BrigliaLink
import Darwin
import Foundation

extension Stage4Harness {
    func localPickerSection() async {
        let fresh = (try? freshLocalPickerHome()) == true
        check("LP01 unused private owner and profile roots", fresh)
        guard fresh else { return }
        let complete = (try? await exerciseLocalPicker()) != nil
        check("LP02 completed without assistant starts or bot sends", complete && startedProfiles.isEmpty && api.sent.isEmpty)
    }

    private func freshLocalPickerHome() throws -> Bool {
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let paths = AssistantRegistry.Paths.live
        let unused = [HostStoredState.settingsFile, SettingsPendingStore.url, paths.firstAssistant, paths.registry,
                      paths.machine.appendingPathComponent("assistant-operations"), ReplacementEpoch.url,
                      AssistantProfile.extraConfigRoot("probe").deletingLastPathComponent(),
                      AssistantProfile.extraDataRoot("probe").deletingLastPathComponent(),
                      LandingZone.defaultExtraHome("probe").deletingLastPathComponent(),
                      HostFiles.directory, AppChatSocketServer.socketURL, PhoneGrantEpoch.url,
                      PhoneLinkEpoch.url(StoragePaths.dataRoot),
                      StoragePaths.dataRoot.appendingPathComponent(LinkFile.pairings.rawValue)]
        guard only == "local-picker", RuntimeSeams.isDev,
              process.processName == Stage4Selftest.linkName, root.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix),
              AssistantControl.executable == UpgradeService.executableURL.path,
              env["HOME"] == home, env["CFFIXED_USER_HOME"] == home,
              env["XDG_CONFIG_HOME"] == home + "/.config", env["XDG_DATA_HOME"] == home + "/.local/share",
              env["TMPDIR"] == root.path + "/tmp/", env[LandingZone.testRootKey] == root.path + "/landing",
              LandingZone.root.resolvingSymlinksInPath().path == root.path + "/landing/default",
              StoragePaths.configRoot.path == home + "/.config/briglia",
              StoragePaths.dataRoot.path == home + "/.local/share/briglia",
              (unused + [paths.root, paths.machine, LandingZone.defaultExtraHome("probe")]).allSatisfy({
                  $0.resolvingSymlinksInPath().path.hasPrefix(home + "/")
              }), AssistantProfile.isDefault, !InstanceLease.isHeldInThisProcess,
              MemberEntry.current == nil, !AssistantRegistry.exists(), SettingsClient.inProcessWriter == nil,
              AssistantControl.startOverride != nil, TelegramBotService.transportOverrideForTesting != nil
        else { return false }
        for url in unused {
            guard try PhonePrivateFile.info(url) == nil else { return false }
        }
        return true
    }

    private func exerciseLocalPicker() async throws {
        let features = "unified_updates,host_api_max=1,runner_v1"
        unsetenv(AssistantProfile.experimentalKey)
        setenv(PhoneExperiment.key, "0", 1)
        setenv(HostContext.featuresKey, features, 1)
        setenv(Prefs.testSuitePrefixKey, Stage4Selftest.linkName + "-", 1)
        let contacted = S4Flag()
        let retry = ConversationManager.settingsRetrySecondsForTesting
        ConversationManager.settingsRetrySecondsForTesting = 3600
        ConversationManager.upgradeFetchForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
        KeyedHTTP.hopForTesting = { _ in contacted.set(true); throw EnrollmentWait.runtime }
        OpenRouterProviderPin.fetchOverride = { _, _ in contacted.set(true); throw EnrollmentWait.runtime }
        defer {
            ConversationManager.settingsRetrySecondsForTesting = retry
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
        guard HostPeer.liveRunnerHost(launch), !CoordinationMode.active, SoloPublication.enter()
        else { throw EnrollmentWait.owner }
        let script = LocalPickerListing()
        HostLocalPicker.listingForTesting = { await script.fetch($0, $1) }
        defer {
            HostLocalPicker.listingForTesting = nil
            SettingsPendingStore.afterWriteForTesting = nil
        }
        let settings = HostStoredState.settingsFile
        let paths = AssistantRegistry.Paths.live
        let server = AppChatSocketServer.shared
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { if lease.held { lease.release() } }
        try KeychainHelper.saveBatch([
            KeychainHelper.assistantNameKey: "Main", KeychainHelper.phoneAppEnabledKey: "false",
            ProviderAccounts.backendMigrated: "1", ProviderProfiles.openaiApiKeyKey: "fixture-api",
            ProviderProfiles.openaiModelKey: HostContractPickerV2.api, ProviderProfiles.openaiEffortKey: "low",
            KeychainHelper.openRouterApiKeyKey: "fixture-router", KeychainHelper.openRouterModelKey: "lab/original",
            KeychainHelper.openRouterReasoningEffortKey: "medium",
            OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(.fresh(iid: "lab"))
        ])
        try ProviderProfiles.activate(.openai)
        let intent = HostIntent.Record(desired: HostIntent.running, counter: 1, writer: "app", at: 1)
        try HostFiles.write(JSONEncoder().encode(intent), to: HostFiles.intent)
        try PhonePrivateFile.lock(HostFiles.intentLock, exclusive: true, create: true).release()

        @MainActor func start(_ lease: InstanceLease) -> ConversationManager {
            let manager = ConversationManager()
            manager.turnResponseForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
            manager.isPolling = true
            manager.startupRecoveryDone = true
            manager.runMode = .full
            manager.appliedEmailState = .current
            manager.activateUpgradeWorker(lease, kind: "daemon")
            SettingsClient.inProcessWriter = manager.settingsWriter
            manager.startUpgradeMonitor(poll: 3600)
            return manager
        }
        func join() throws {
            let member = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant",
                                                sessionKind: "daemon", profile: AssistantProfile.defaultName)
            MemberEntry.setTestMember(member)
            try SelftestOwnerImage.verifySidecar(member)
        }
        SettingsSupersede.install()
        let first = start(lease)
        let writer = first.settingsWriter
        defer {
            server.stop()
            SettingsSupersede.uninstall()
            SettingsClient.inProcessWriter = nil
            first.isPolling = false
            first.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
            MemberEntry.setTestMember(nil)
        }
        server.start(manager: first)
        _ = try LiveRename.socketIdentity(AppChatSocketServer.socketURL)
        let wire = LocalPickerWire(launch: launch)
        let status = try await wire.exchange(#"{"type":"host_status","ref":"status"}"#, "host_status_result")
        check("LP03 ordinary host status identifies this image", status.member("instance_id") == .string(launch.instanceID) &&
              status.member("image")?.integerValue == Int64(launch.image))
        let secret = String(repeating: "2", count: 64)
        let computer = try LinkSecretKey(hex: secret).publicKey
        let foreign = try LinkSecretKey(hex: String(repeating: "1", count: 64)).publicKey
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        var spare = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        spare.autostart = false
        let target = try AssistantIdentity(id: main.name, generation: main.generation, key: computer)
        let read = wire.read(computer, target)
        let unkeyed = try Data(contentsOf: settings)
        check("LP04 solo picker cannot initialize a household", try await wire.refused(read, .read, "unavailable") &&
              !AssistantRegistry.exists() && PhonePrivateFile.info(paths.firstAssistant) == nil &&
              Data(contentsOf: settings) == unkeyed)
        let config = AssistantProfile.extraConfigRoot(spare.name)
        try PrivateStorage.ensureDirectory(config, mode: 0o700)
        let sibling = config.appendingPathComponent("secrets.json")
        let fixture = try JSONEncoder().encode([KeychainHelper.assistantNameKey: "Work", "untouched": "sentinel"])
        try PhonePrivateFile.write(fixture, sibling)
        var registry = AssistantRegistry.Document(version: 1, records: [main, spare])
        try MachineDirectory.assign(&registry)
        try AssistantRegistry.withLock(paths) { $0 = registry }
        try join()
        first.startUpgradeMonitor(poll: 3600)
        check("LP05 missing computer identity stays absent", try await wire.refused(read, .read, "unavailable") &&
              Data(contentsOf: settings) == unkeyed)
        try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: secret)
        let before = try Data(contentsOf: settings)
        let epoch = try Data(contentsOf: PhoneGrantEpoch.url)
        let initial = try await wire.snapshot(read)
        check("LP06 keyed primary without a phone or listing", initial.context.computer == computer &&
              initial.context.target == target && initial.active == "openai" && initial.change == nil &&
              !initial.json.encoded().contains("fixture-") && !initial.json.encoded().contains(secret) &&
              first.phoneLink == nil && writer.pickerService == nil && script.models.isEmpty)
        let duplicate = String(read.dropLast()) + #","r\u0065f":"one"}"#
        check("LP07 duplicate outer field in original bytes", try await wire.refused(duplicate, .read, "invalid"))
        check("LP08 extra outer field", try await wire.refused(String(read.dropLast()) + #","force":true}"#, .read, "invalid"))
        let inner = wire.query(computer, target)
        // Legal escapes let us choose the padding without changing the query.
        let escaped = inner.replacingOccurrences(of: #""v""#, with: #""\u0076""#)
        let variants = [inner, escaped, escaped.replacingOccurrences(of: "computer", with: #"\u0063omputer"#)]
        guard let padded = variants.map({ Data($0.utf8).base64EncodedString() }).first(where: { $0.hasSuffix("fQ==") })
        else { throw EnrollmentWait.runtime }
        let badPadding = String(padded.dropLast(3)) + "R=="
        check("LP09 noncanonical base64", try await wire.refused(wire.line(.read, encoded: badPadding), .read, "invalid"))
        let oversized = read + String(repeating: " ", count: 2_049 - read.utf8.count)
        check("LP10 oversized original read line", try await wire.refused(oversized, .read, "invalid"))
        check("LP11 noncompact inner query", try await wire.refused(wire.line(.read, inner + " "), .read, "invalid"))
        check("LP12 duplicate inner version", try await wire.refused(wire.line(.read, String(inner.dropLast()) + #","v":2}"#), .read, "invalid"))
        let badRef = try await wire.exchange(read.replacingOccurrences(of: #""one""#, with: #""bad ref""#), "assistant_picker_read_result")
        check("LP13 malformed ref withheld", badRef.members?.count == 3 && badRef.member("ref") == nil &&
              badRef.member("ok") == .bool(false) && badRef.member("error") == .string("invalid"))
        let wrongInstance = String(repeating: launch.instanceID.first == "a" ? "b" : "a", count: 32)
        check("LP14 stale instance", try await wire.refused(read.replacingOccurrences(of: launch.instanceID, with: wrongInstance), .read, "stale"))
        check("LP15 stale image", try await wire.refused(read.replacingOccurrences(of: #""image":1"#, with: #""image":2"#), .read, "stale"))
        let other = try AssistantIdentity(id: main.name, generation: main.generation, key: foreign)
        let moved = try AssistantIdentity(id: main.name, generation: spare.generation, key: computer)
        let extra = try AssistantIdentity(id: spare.name, generation: spare.generation, key: foreign)
        check("LP16 another computer", try await wire.refused(wire.read(foreign, other), .read, "stale"))
        check("LP17 another generation", try await wire.refused(wire.read(computer, moved), .read, "stale"))
        check("LP18 extra cannot use primary socket", try await wire.refused(wire.read(computer, extra), .read, "stale"))
        guard let token = writer.gate.acquireIfIdle() else { throw EnrollmentWait.owner }
        let busy = try await wire.refused(read, .read, "busy")
        writer.gate.release(token)
        check("LP19 busy writer is excluded", busy)
        let query = try PickerHostQuery(context: initial.context, model: "lab/proposed")
        let choice = try HostContractPickerV2.operation("idle", initial, "openrouter", query.model, .high, .company("fireworks"))
        let staleTarget = try AssistantOperation(operationID: "wrong", computer: computer, target: moved,
                                                 revision: nil, action: choice.action)
        check("LP20 wrong generation cannot submit", try await wire.refused(wire.choose(staleTarget), .choose, "unavailable"))
        let wrongAssistant = try AssistantOperation(operationID: "extra", computer: computer, target: extra,
                                                    revision: nil, action: choice.action)
        check("LP21 no retargeting to the spare", try await wire.refused(wire.choose(wrongAssistant), .choose, "unavailable"))
        let edit = try AssistantOperation(operationID: "edit", computer: computer, target: target,
                                         revision: 1, action: .edit(name: "Changed", character: nil))
        check("LP22 choose rejects other actions", try await wire.refused(wire.choose(edit), .choose, "invalid"))
        let unsafe = try HostContractPickerV2.operation("sk-fixture", initial, "openrouter", query.model, .high, .automatic)
        check("LP23 credential-like id withheld before admission", try await wire.refused(wire.choose(unsafe), .choose, "unavailable") &&
              SettingsPendingStore.read().isEmpty && Data(contentsOf: settings) == before && script.models.isEmpty)
        let listing = try await wire.hosts(query)
        check("LP24 proposed model uses one isolated listing", listing.query == query && listing.failure == nil &&
              listing.rows.map(\.slug) == ["fireworks", "together"] && script.models == [query.model])
        script.fail = true
        let failed = try await wire.hosts(query)
        script.fail = false
        check("LP25 typed listing refusal hides upstream text", failed == PickerHosts(query: query, failure: .unavailable) &&
              !failed.json.encoded().contains("fixture-router"))
        script.replace = true
        let interrupted = try HostContractPickerV2.operation("interrupt", initial, "openrouter", query.model, .low, .automatic)
        check("LP26 writer replacement during fetch invalidates submission",
              try await wire.refused(wire.choose(interrupted), .choose, "unavailable") &&
              Data(contentsOf: settings) == before && writer.pickerService == nil)
        let applied = try await wire.result(choice)
        let after = try await wire.snapshot(read)
        let stored = try KeychainHelper.strictSnapshot()
        check("LP27 idle choice applies immediately on the real barrier", applied.code == .applied &&
              after.active == "openrouter" && after.change?.status == .applied && after.change?.operationID == "idle" &&
              stored[KeychainHelper.openRouterModelKey] == query.model &&
              stored[KeychainHelper.openRouterReasoningEffortKey] == "high" &&
              OpenRouterPinMap.effectivePin(stored, model: query.model) == ["fireworks"] &&
              first.assistantsMenuOperations == 0 && first.browserSettingsCommandIngress == 0)
        let idleBytes = try Data(contentsOf: settings)
        let calls = script.models.count
        check("LP28 repeated choice uses durable receipt", try await wire.result(choice) == applied &&
              Data(contentsOf: settings) == idleBytes && script.models.count == calls)
        let conflict = try HostContractPickerV2.operation("idle", initial, "openrouter", query.model, .low, .automatic)
        check("LP29 changed body conflicts", try await wire.result(conflict).code == .conflict)
        let obsolete = try HostContractPickerV2.operation("obsolete", initial, "openrouter", query.model, .low, .automatic)
        check("LP30 stale displayed basis refuses before fetch", try await wire.result(obsolete).code == .stale && script.models.count == calls)
        check("LP31 obsolete host query returns typed stale", try await wire.hosts(query) == PickerHosts(query: query, failure: .stale) &&
              script.models.count == calls && Data(contentsOf: settings) == idleBytes)

        first.activeRunId = UUID()
        let queued = try HostContractPickerV2.operation("waiting", after, "openrouter", "lab/queued", .medium, .company("together"))
        let lost = try await wire.disconnectAtStage(queued)
        await first.settingsApplyTask?.value
        let pending = try await wire.snapshot(read)
        let stage = try SettingsPendingStore.read().slots["ai"]?.staged
        check("LP32 lost submitting connection leaves exactly the pending choice", lost &&
              stage?.change.pickerIntent?.operation == queued && stage?.change.pickerIntent?.authority == .app &&
              stage?.change.writes.isEmpty == true && stage?.change.deletes.isEmpty == true &&
              pending.change?.status == .pending && pending.change?.operationID == queued.operationID &&
              pending.change?.selection.model == "lab/queued" && pending.change?.selection.host == .company("together"))
        check("LP33 current selection unchanged while working", try pending.context == after.context &&
              pending.providers == after.providers && pending.active == after.active && Data(contentsOf: settings) == idleBytes)
        check("LP34 pending replay neither fetches nor duplicates", try await wire.result(queued).code == .pending &&
              SettingsPendingStore.read().slots["ai"]?.staged?.ticket == stage?.ticket && script.models.count == calls + 1)
        await first.settingsApplyTask?.value
        server.stop()
        first.activeRunId = nil
        first.isPolling = false
        first.sealUpgradeWork(exiting: false)
        await first.joinUpgradeWork()
        SettingsClient.inProcessWriter = nil
        MemberEntry.current?.release()
        MemberEntry.setTestMember(nil)
        lease.release()

        // Recreate the live owner in this process with a new launch,
        // registration, leases and writer. No listener or picker attachment.
        launch.instanceID = wrongInstance
        HostContext.setForTesting(launch)
        try join()
        let replacement = try InstanceLease.acquire(label: "daemon").get()
        defer { replacement.release() }
        try SettingsRecovery.run()
        let second = start(replacement)
        defer {
            second.isPolling = false
            second.sealUpgradeWork(exiting: false)
        }
        let fresh = second.settingsWriter
        check("LP35 fresh owner has no picker or caller", try fresh !== writer && fresh.pickerService == nil &&
              PhonePrivateFile.info(AppChatSocketServer.socketURL) == nil && second.phoneLink == nil)
        // What can never be applied ends, with a result the app knows. It
        // would hold up every other AI choice, and updates.
        let waiting = try SettingsPendingStore.read()
        @MainActor func ended() throws -> Bool {
            let doc = try SettingsPendingStore.read()
            return try doc.stagedCategories.isEmpty && doc.picker?.id == stage?.change.id && doc.picker?.code == "stale" &&
                doc.lastResults.last?.ticket == stage?.ticket && doc.lastResults.last?.state == "failed" &&
                Data(contentsOf: settings) == idleBytes && script.models.count == calls + 1
        }
        var changed = registry
        changed.records[0].generation = UUID().uuidString.lowercased()
        try AssistantRegistry.write(changed, paths)
        await second.applyPendingSettingsIfAdmissible()
        check("LP36 a choice for another generation ends as stale after the restart", try ended())
        try AssistantRegistry.write(registry, paths)
        try SettingsPendingStore.update { $0 = waiting }
        var alone = launch
        alone.hostValue = nil
        HostContext.setForTesting(alone)
        await second.applyPendingSettingsIfAdmissible()
        check("LP48 the app's choice ends the same way once Briglia runs without the app", try ended())
        HostContext.setForTesting(launch)
        try SettingsPendingStore.update { $0 = waiting }
        let damaged = Data("{".utf8)
        try PhonePrivateFile.write(damaged, settings)
        await second.applyPendingSettingsIfAdmissible()
        check("LP37 unreadable primary stays untouched and staged", try Data(contentsOf: settings) == damaged &&
              SettingsPendingStore.read().slots["ai"]?.staged?.ticket == stage?.ticket && script.models.count == calls + 1)
        try PhonePrivateFile.write(idleBytes, settings)
        let revoked = S4Flag()
        fresh.beforeDecisionPointForTesting = { @MainActor in
            revoked.set(true)
            SettingsClient.inProcessWriter = nil
            SettingsClient.inProcessWriter = fresh
        }
        await second.applyPendingSettingsIfAdmissible()
        fresh.beforeDecisionPointForTesting = nil
        check("LP38 owner replacement after claim restores the staged ticket",
              try revoked.value && SettingsPendingStore.read().slots["ai"]?.staged?.ticket == stage?.ticket &&
              Data(contentsOf: settings) == idleBytes && script.models.count == calls + 2 && fresh.pickerService == nil)
        // The other assistant is deleted while the choice waits.
        changed = registry
        changed.records.removeLast()
        try AssistantRegistry.write(changed, paths)
        second.kickSettingsApply()
        await second.settingsApplyTask?.value
        try AssistantRegistry.write(registry, paths)
        let settled = try SettingsPendingStore.read()
        let final = try KeychainHelper.strictSnapshot()
        check("LP39 idle kick settles once after restart with a fresh listing, also for the only assistant left", settled.stagedCategories.isEmpty &&
              settled.picker?.code == "applied" && settled.picker?.body == queued.json.encoded() &&
              final[KeychainHelper.openRouterModelKey] == "lab/queued" &&
              final[KeychainHelper.openRouterReasoningEffortKey] == "medium" &&
              OpenRouterPinMap.effectivePin(final, model: "lab/queued") == ["together"] &&
              script.models.suffix(3) == ["lab/queued", "lab/queued", "lab/queued"] && script.models.count == calls + 3 &&
              fresh.pickerService == nil)
        server.start(manager: second)
        let next = LocalPickerWire(launch: launch)
        check("LP40 old instance cannot retrieve receipt", try await next.refused(wire.choose(queued), .choose, "stale"))
        let writes = KeychainHelper._testWriteCount
        check("LP41 reconnected caller gets applied without another write or lookup",
              try await next.result(queued).code == .applied && script.models.count == calls + 3 && KeychainHelper._testWriteCount == writes)
        let current = try await next.snapshot(next.read(computer, target))
        check("LP42 settled choice is visible on the original primary", current.context.target == target &&
              current.change?.status == .applied && current.change?.operationID == queued.operationID &&
              current.change?.selection.host == .company("together"))
        second.activeRunId = UUID()
        let stale = try HostContractPickerV2.operation("changed", current, "openai", HostContractPickerV2.api, .medium)
        check("LP43 busy choice returns typed pending", try await next.result(stale).code == .pending)
        await second.settingsApplyTask?.value
        second.activeRunId = nil
        var rotated = try ProviderAccounts.read(StoragePaths.configRoot)
        rotated[ProviderProfiles.openaiApiKeyKey] = "fixture-rotated"
        let altered = try JSONEncoder().encode(rotated)
        try PhonePrivateFile.write(altered, settings)
        await second.applyPendingSettingsIfAdmissible()
        check("LP44 stale settings at idle cannot apply", try SettingsPendingStore.read().picker?.code == "stale" &&
              Data(contentsOf: settings) == altered && fresh.pickerService == nil)
        let ping = try await next.exchange(#"{"type":"ping","ref":"legacy"}"#, "pong")
        check("LP45 ordinary ping still works", ping.member("ref") == .string("legacy"))
        check("LP46 roster and never-started spare unchanged", try Data(contentsOf: sibling) == fixture &&
              AssistantRegistry.read(paths) == registry && !FileManager.default.fileExists(atPath:
                  config.appendingPathComponent("settings-pending.json").path) && startedProfiles.isEmpty)
        check("LP47 no phone, real lookup, channel startup or leaked admission",
              try !contacted.value && script.expected && !PhoneExperiment.isEnabled() && second.phoneLink == nil &&
              second.channels[.phone] == nil && PhoneLinkService.productionLinksMade == 0 &&
              Data(contentsOf: PhoneGrantEpoch.url) == epoch && NoticeHTTPTransport.requestsStartedForTesting == 0 &&
              !fresh.gate.isHeld && fresh.gate.queued == 0 && second.assistantsMenuOperations == 0 &&
              PhonePhysicalStore.linkFiles.allSatisfy {
                  !FileManager.default.fileExists(atPath: StoragePaths.dataRoot.appendingPathComponent($0).path)
              })
    }
}

@MainActor
private final class LocalPickerListing {
    var models: [String] = []
    var expected = true
    var fail = false
    var replace = false

    func fetch(_ model: String, _ key: String) async -> PhoneStateSnapshot.ListingFetch? {
        models.append(model)
        guard key == "fixture-router", ["lab/proposed", "lab/queued"].contains(model),
              let writer = SettingsClient.inProcessWriter else { expected = false; return nil }
        // Even a task spawned by the writer cannot inherit the service.
        let visible = await Task { @MainActor in writer.pickerService != nil }.value
        if visible { expected = false }
        if replace {
            replace = false
            SettingsClient.inProcessWriter = nil
            SettingsClient.inProcessWriter = writer
        }
        if fail { return .failed("fixture-router raw failure") }
        return HostContractPickerV2.endpoints(["fireworks", "together"])
    }
}

private struct LocalPickerWire {
    let launch: HostContext.State

    enum Method: String {
        case read = "assistant_picker_read"
        case hosts = "assistant_picker_hosts"
        case choose = "assistant_picker_choose"
    }

    func line(_ method: Method, encoded: String) -> String {
        let field = method == .choose ? "operation" : "query"
        return #"{"type":"\#(method.rawValue)","ref":"one","instance_id":"\#(launch.instanceID)","image":\#(launch.image),"\#(field)":"\#(encoded)"}"#
    }

    func line(_ method: Method, _ input: String) -> String {
        line(method, encoded: Data(input.utf8).base64EncodedString())
    }

    func query(_ computer: LinkPublicKey, _ target: AssistantIdentity) -> String {
        #"{"v":2,"computer":"\#(computer.hex)","target":\#(target.json.encoded())}"#
    }

    func read(_ computer: LinkPublicKey, _ target: AssistantIdentity) -> String {
        line(.read, query(computer, target))
    }

    func choose(_ op: AssistantOperation) -> String { line(.choose, op.json.encoded()) }

    func exchange(_ line: String, _ type: String) async throws -> LinkJSON {
        let path = AppChatSocketServer.socketURL.path
        return try await PhoneEnrollmentSocket.io {
            guard var client = TestChatClient.connect(path: path) else { throw EnrollmentWait.owner }
            defer { client.closeConnection() }
            client.sendRaw(line + "\n")
            guard let event = client.readEvent(ofType: type, timeoutSeconds: 30) else { throw EnrollmentWait.runtime }
            let bytes = try JSONSerialization.data(withJSONObject: event)
            return try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 96_000)
        }
    }

    func refused(_ line: String, _ method: Method, _ reason: String) async throws -> Bool {
        let reply = try await exchange(line, method.rawValue + "_result")
        return reply.members?.count == 4 && reply.member("ref") == .string("one") &&
            reply.member("ok") == .bool(false) && reply.member("error") == .string(reason)
    }

    private func body(_ line: String, _ method: Method) async throws -> LinkJSON {
        let reply = try await exchange(line, method.rawValue + "_result")
        guard reply.members?.count == 4, reply.member("ref") == .string("one"), reply.member("ok") == .bool(true),
              let encoded = reply.member("result")?.stringValue, let bytes = Data(base64Encoded: encoded),
              bytes.base64EncodedString() == encoded else { throw EnrollmentWait.runtime }
        let json = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: method == .choose ? 4_096 : 20_000)
        guard bytes == Data(json.encoded().utf8) else { throw EnrollmentWait.runtime }
        return json
    }

    func snapshot(_ line: String) async throws -> PickerSnapshot {
        try await PickerSnapshot(json: body(line, .read))
    }

    func hosts(_ query: PickerHostQuery) async throws -> PickerHosts {
        try await PickerHosts(json: body(line(.hosts, query.json.encoded()), .hosts))
    }

    func result(_ op: AssistantOperation) async throws -> AssistantOperationResult {
        let answer = try await AssistantOperationResult(json: body(choose(op), .choose))
        guard answer.matches(op) else { throw EnrollmentWait.runtime }
        return answer
    }

    // Drop the socket after the durable stage, before the writer can send
    // its answer. Keep the descriptor open until the hook is removed.
    @MainActor func disconnectAtStage(_ op: AssistantOperation) async throws -> Bool {
        let path = AppChatSocketServer.socketURL.path
        let client = try await PhoneEnrollmentSocket.io {
            guard let client = TestChatClient.connect(path: path) else { throw EnrollmentWait.owner }
            return client
        }
        let dropped = S4Flag()
        SettingsPendingStore.afterWriteForTesting = { doc in
            guard !dropped.value, doc.slots["ai"]?.staged?.change.pickerIntent?.operation == op else { return }
            dropped.set(shutdown(client.fd, Int32(SHUT_RDWR)) == 0)
        }
        defer {
            SettingsPendingStore.afterWriteForTesting = nil
            client.closeConnection()
        }
        let request = choose(op)
        let lost = try await PhoneEnrollmentSocket.io {
            var reader = client
            reader.sendRaw(request + "\n")
            return reader.readEvent(ofType: "assistant_picker_choose_result", timeoutSeconds: 30) == nil
        }
        return dropped.value && lost
    }
}
#endif
