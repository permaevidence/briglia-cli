#if os(macOS)
import BrigliaLink
import Darwin
import Foundation

extension Stage4Harness {
    func localIdentitySection() async {
        let fresh = (try? freshLocalIdentityHome()) == true
        check("LI01 isolated development owner with unused creation paths", fresh)
        guard fresh else { return }
        let completed = (try? await exerciseLocalIdentity()) != nil
        check("LI02 completed without assistant starts or bot sends", completed && startedProfiles.isEmpty && api.sent.isEmpty)
    }

    private func freshLocalIdentityHome() throws -> Bool {
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let paths = AssistantRegistry.Paths.live
        let unused = [HostStoredState.settingsFile, SettingsPendingStore.url, paths.firstAssistant,
                      paths.machine.appendingPathComponent("assistant-operations"), ReplacementEpoch.url,
                      AssistantProfile.extraConfigRoot("probe").deletingLastPathComponent(),
                      AssistantProfile.extraDataRoot("probe").deletingLastPathComponent(),
                      HostFiles.directory, AppChatSocketServer.socketURL, PhoneGrantEpoch.url,
                      PhoneLinkEpoch.url(StoragePaths.dataRoot),
                      StoragePaths.dataRoot.appendingPathComponent(LinkFile.pairings.rawValue)]
        guard only == "local-identity" || only == "local-solo-edit", RuntimeSeams.isDev,
              process.processName == Stage4Selftest.linkName, root.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix),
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

    private func exerciseLocalIdentity() async throws {
        let features = "unified_updates,host_api_max=1,runner_v1"
        unsetenv(AssistantProfile.experimentalKey)
        setenv(PhoneExperiment.key, "0", 1)
        setenv(HostContext.featuresKey, features, 1)
        let contacted = S4Flag()
        KeyedHTTP.hopForTesting = { _ in contacted.set(true); throw EnrollmentWait.runtime }
        OpenRouterProviderPin.fetchOverride = { _, _ in contacted.set(true); throw EnrollmentWait.runtime }
        defer {
            KeyedHTTP.hopForTesting = nil
            OpenRouterProviderPin.fetchOverride = nil
            HostDir.beforeFinalLookForTesting = nil
            HostContext.setForTesting(nil)
            unsetenv(HostContext.featuresKey)
            unsetenv(PhoneExperiment.key)
            setenv(AssistantProfile.experimentalKey, "1", 1)
        }
        var launch = HostContext.read(environment: [HostContext.hostKey: "mac-app/1",
            HostContext.featuresKey: features, HostContext.nonceKey: "fixture"], pid: getpid(), headless: true)
        launch.parent = HostPeer.runnerParent()
        HostContext.setForTesting(launch)
        guard HostPeer.liveRunnerHost(launch), !CoordinationMode.active, SoloPublication.enter()
        else { throw EnrollmentWait.owner }
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { if lease.held { lease.release() } }

        // Use the ordinary switch save, including its revocation epoch. No
        // phone has ever been connected and no registry has been created.
        let settings = HostStoredState.settingsFile
        let field = KeychainHelper.phoneLinkKeyKey
        let enabled = KeychainHelper.phoneAppEnabledKey
        let epoch = PhoneGrantEpoch.url
        let model = "local-model"
        let endpoint = "http://127.0.0.1:1234/v1"
        let account = "fixture-account"
        try KeychainHelper.saveBatch([enabled: "false", KeychainHelper.assistantNameKey: "Main"])
        // A character chosen in setup comes before any key.
        if only == "local-solo-edit" { _ = try AssistantName.set("Main", character: .ginger) }
        let custom = try ProviderServers.save(.init(name: "Desktop", baseURL: endpoint, apiKey: account,
                                                   model: model, effort: "medium", textOnly: true, activate: true))
        let before = try Data(contentsOf: settings)
        let original = try ProviderAccounts.decode(before)
        let revoked = try Data(contentsOf: epoch)
        let roster = try MachineDirectory().prepare(wait: 0)
        let paths = AssistantRegistry.Paths.live
        let solo = try Data(contentsOf: paths.firstAssistant)
        guard let installed = roster.members.first else { throw EnrollmentWait.owner }
        let manager = ConversationManager()
        manager.turnResponseForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
        manager.isPolling = true
        manager.startupRecoveryDone = true
        manager.activateUpgradeWorker(lease, kind: "daemon")
        let writer = manager.settingsWriter
        SettingsClient.inProcessWriter = writer
        SettingsSupersede.install()
        let server = AppChatSocketServer.shared
        defer {
            server.stop()
            SettingsSupersede.uninstall()
            SettingsClient.inProcessWriter = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }
        let intent = HostIntent.Record(desired: HostIntent.running, counter: 1, writer: "app", at: 1)
        try HostFiles.write(JSONEncoder().encode(intent), to: HostFiles.intent)
        try PhonePrivateFile.lock(HostFiles.intentLock, exclusive: true, create: true).release()
        server.start(manager: manager)
        _ = try LiveRename.socketIdentity(AppChatSocketServer.socketURL)
        let owner = try DirectoryObservations.Owner(manager)
        let writes = KeychainHelper._testWriteCount
        check("LI03 unpaired full solo owner with saved and forced Off",
              manager.runMode == .full && manager.phoneLink == nil && writer.pickerService == nil &&
              roster.members.count == 1 && !AssistantRegistry.exists() && original[field] == nil &&
              original[enabled] == "false" && PhoneAppSwitch.processStored == false &&
              PhoneAppSwitch.runningSource() == .environmentOff && UpgradeGeneration.hex(String(decoding: revoked, as: UTF8.self)))

        typealias Object = [String: Any]
        let path = AppChatSocketServer.socketURL.path
        @MainActor func exchange(_ line: String, _ type: String) async throws -> Object {
            let bytes = try await PhoneEnrollmentSocket.io {
                guard var client = TestChatClient.connect(path: path) else { throw EnrollmentWait.owner }
                defer { client.closeConnection() }
                client.sendRaw(line + "\n")
                guard let event = client.readEvent(ofType: type, timeoutSeconds: 30) else { throw EnrollmentWait.runtime }
                return try JSONSerialization.data(withJSONObject: event)
            }
            guard let reply = try JSONSerialization.jsonObject(with: bytes) as? Object else { throw EnrollmentWait.runtime }
            return reply
        }
        func fieldJSON(_ reply: Object, _ name: String) throws -> LinkJSON {
            guard reply["ok"] as? Bool == true, let encoded = reply[name] as? String,
                  let bytes = Data(base64Encoded: encoded), bytes.base64EncodedString() == encoded
            else { throw EnrollmentWait.runtime }
            let json = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 24_000)
            guard bytes == Data(json.encoded().utf8) else { throw EnrollmentWait.runtime }
            return json
        }
        func untouched() -> Bool {
            !AssistantRegistry.exists() && KeychainHelper._testWriteCount == writes &&
                (try? Data(contentsOf: settings)) == before && (try? Data(contentsOf: paths.firstAssistant)) == solo
        }
        let statusLine = #"{"type":"host_status","ref":"status"}"#
        let status = try await exchange(statusLine, "host_status_result")
        guard let instance = status["instance_id"] as? String, let image = status["image"] as? Int else {
            throw EnrollmentWait.owner
        }
        check("LI04 ordinary status and directory observation leave the solo store keyless",
              instance == launch.instanceID && image == launch.image && (try? owner.prepare()) == nil && untouched())
        let principal = "app-chat-\(getuid())"
        let caller = AssistantLifecycle.Caller.local(installation: SettingsDigest.of(StoragePaths.dataRoot.path), caller: principal)
        let ordinary = MainIdentity.LocalCreation(caller: caller, operationID: "one") { _, _ in true }
        let denied = try? await owner.provisionForLocalCreation(ordinary)
        check("LI05 identical caller strings do not exempt the old provisioner", denied == nil && untouched())

        let base = #""ref":"one","instance_id":"\#(instance)","image":\#(image)"#
        let request = #"{"type":"assistant_create_prepare",\#(base)}"#
        @MainActor func refused(_ line: String, _ reason: String, type: String = "assistant_create_prepare") async throws -> Bool {
            let reply = try await exchange(line, type + "_result")
            return reply.count == 4 && reply["ref"] as? String == "one" &&
                reply["ok"] as? Bool == false && reply["error"] as? String == reason
        }
        let stale = request.replacingOccurrences(of: #""image":\#(image)"#, with: #""image":\#(image + 1)"#)
        let malformed = #"{"type":"assistant_create_prepare",\#(base),"image":1}"#
        check("LI06 stale image cannot provision", try await refused(stale, "stale") && untouched())
        check("LI07 duplicate fields cannot provision", try await refused(malformed, "invalid") && untouched())

        if only == "local-solo-edit" {
            let page = request.replacingOccurrences(of: "assistant_create_prepare", with: "assistant_delete_prepare")
            let prepared = try await exchange(page, "assistant_delete_prepare_result")
            let view = try ComputerDirectory(json: fieldJSON(prepared, "directory"))
            guard let own = view.entries.first else { throw EnrollmentWait.owner }
            check("LS01 the only assistant's settings get a checked list and no registry", prepared.count == 4 &&
                  view.entries.count == 1 && view.revision == roster.revision && view.revision > 1 &&
                  own.name == installed.name && own.character == .ginger &&
                  own.identity.generation == installed.generation && !AssistantRegistry.exists())
            let op = try AssistantOperation(operationID: "rename", computer: view.computer, target: own.identity,
                                            revision: view.revision, action: .edit(name: "Nina", character: .mango))
            let body = Data(op.json.encoded().utf8).base64EncodedString()
            let line = #"{"type":"assistant_edit",\#(base),"operation":"\#(body)"}"#
            let done = try AssistantOperationResult(json: fieldJSON(await exchange(line, "assistant_edit_result"), "result"))
            let named = try owner.prepare().read()
            check("LS02 the only assistant takes a new name and character and stays the only one",
                  done.matches(op) && done.code == .applied && done.revision == view.revision + 1 &&
                  named.revision == view.revision + 1 && named.entries.count == 1 &&
                  named.entries[0].identity == own.identity && named.entries[0].name == "Nina" &&
                  named.entries[0].character == .mango && !AssistantRegistry.exists() && !CoordinationMode.active &&
                  KeychainHelper.load(key: KeychainHelper.assistantNameKey) == "Nina")
            let again = try AssistantOperationResult(json: fieldJSON(await exchange(line, "assistant_edit_result"), "result"))
            check("LS03 the same request again gives the same answer and changes nothing",
                  try again == done && owner.prepare().read() == named)
            return
        }

        let main = try PickerSelection(provider: "server:" + custom.id, model: model, effort: .medium)
        func operation(_ computer: LinkPublicKey, _ revision: Int64) throws -> AssistantOperation {
            let target = try AssistantIdentity(id: installed.id, generation: installed.generation, key: computer)
            return try AssistantOperation(operationID: "add", computer: computer, target: target, revision: revision,
                                          action: .create(name: "Work", character: .ginger, choice: nil))
        }
        func submit(_ op: AssistantOperation, _ basis: String) -> String {
            let body = Data(op.json.encoded().utf8).base64EncodedString()
            let shown = Data(main.json.encoded().utf8).base64EncodedString()
            return #"{"type":"assistant_create",\#(base),"operation":"\#(body)","basis":"\#(basis)","main":"\#(shown)"}"#
        }
        let foreign = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let guess = try operation(foreign, roster.revision)
        let basis = String(repeating: "a", count: 64)
        let query = try PickerHostQuery(context: .init(computer: foreign, target: guess.target, basis: basis), model: "lab/model")
        let encoded = Data(query.json.encoded().utf8).base64EncodedString()
        let lookup = #"{"type":"assistant_create_hosts",\#(base),"query":"\#(encoded)"}"#
        check("LI08 hosts cannot provision", try await refused(lookup, "unavailable", type: "assistant_create_hosts") && untouched())
        check("LI09 submit cannot provision", try await refused(submit(guess, basis), "unavailable", type: "assistant_create") && untouched())

        guard let token = writer.gate.acquireIfIdle() else { throw EnrollmentWait.owner }
        let busy = try await refused(request, "busy")
        writer.gate.release(token)
        check("LI10 busy writer blocks the first key", busy && untouched())
        let damaged = Data("{".utf8)
        try PhonePrivateFile.write(damaged, SettingsPendingStore.url)
        check("LI11 unreadable pending work blocks prepare without recovery",
              try await refused(request, "busy") && untouched() && Data(contentsOf: SettingsPendingStore.url) == damaged)
        try FileManager.default.removeItem(at: SettingsPendingStore.url)

        @MainActor func refusesStore(_ key: String, _ value: String) async throws -> Bool {
            var broken = original
            broken[key] = value
            let bytes = try JSONEncoder().encode(broken)
            try PhonePrivateFile.write(bytes, settings)
            let preserved = try await refused(request, "unavailable") && Data(contentsOf: settings) == bytes
            try PhonePrivateFile.write(before, settings)
            return preserved && untouched()
        }
        check("LI12 malformed switch is never treated as Off", try await refusesStore(enabled, "maybe"))
        check("LI13 damaged identity is never replaced", try await refusesStore(field, "broken"))
        let pairings = StoragePaths.dataRoot.appendingPathComponent(LinkFile.pairings.rawValue)
        try PhonePrivateFile.write(damaged, pairings)
        check("LI14 pairing residue forbids a replacement identity and asks for another reset",
              try await refused(request, "phone_reset") && untouched() && Data(contentsOf: pairings) == damaged)
        try FileManager.default.removeItem(at: pairings)
        let reset = PhoneLinkEpoch.url(StoragePaths.dataRoot)
        try PhonePrivateFile.write(damaged, reset)
        check("LI15 a link reset that can't be read prevents first provisioning and asks for another reset",
              try await refused(request, "phone_reset") && untouched() && Data(contentsOf: reset) == damaged)
        try FileManager.default.removeItem(at: reset)
        try PhonePrivateFile.write(damaged, epoch)
        check("LI16 damaged revocation epoch stays untouched",
              try await refused(request, "unavailable") && untouched() && Data(contentsOf: epoch) == damaged)
        try PhonePrivateFile.write(revoked, epoch)

        // Replace even a valid epoch with identical bytes during staging.
        let replaced = S4Flag()
        HostDir.beforeFinalLookForTesting = { name in
            if name == settings.lastPathComponent {
                replaced.set((try? PhonePrivateFile.write(revoked, epoch)) != nil)
            }
        }
        let refusedRace = try await refused(request, "unavailable")
        HostDir.beforeFinalLookForTesting = nil
        check("LI17 replacement at the final validation vetoes publication", replaced.value && refusedRace && untouched())

        let stopped = try JSONEncoder().encode(HostIntent.Record(desired: HostIntent.stopped, counter: 2, writer: "app", at: 2))
        HostDir.beforeFinalLookForTesting = { name in
            if name == settings.lastPathComponent { try? PhonePrivateFile.write(stopped, HostFiles.intent) }
        }
        let withdrawn = try await refused(request, "unavailable")
        HostDir.beforeFinalLookForTesting = nil
        check("LI18 losing the running host intent during staging prevents the rename",
              try withdrawn && untouched() && Data(contentsOf: HostFiles.intent) == stopped)
        let resumed = HostIntent.Record(desired: HostIntent.running, counter: 3, writer: "app", at: 3)
        try HostFiles.write(JSONEncoder().encode(resumed), to: HostFiles.intent)
        let epochStamp = try PhonePrivateFile.info(epoch).map(PhonePublicIdentity.fileStamp)
        let first = try await exchange(request, "assistant_create_prepare_result")
        let view = try ComputerDirectory(json: fieldJSON(first, "directory"))
        let snapshot = try PickerSnapshot(json: fieldJSON(first, "picker"))
        let op = try operation(view.computer, view.revision)
        check("LI19 prepare binds the installed solo generation and public identity",
              first.count == 5 && first["ref"] as? String == "one" && view.canCreate && view.revision == roster.revision &&
              view.entries.count == 1 && view.entries.first?.identity == op.target && view.entries.first?.name == installed.name &&
              view.entries.first?.character == installed.character && !AssistantRegistry.exists())
        check("LI20 fresh picker shows the active custom model and effort without an attached service",
              snapshot.context.target == op.target && snapshot.context.computer == view.computer &&
              snapshot.change == nil && PickerService.CreationDraft.isActive(main, in: snapshot) && writer.pickerService == nil)
        let keyed = try Data(contentsOf: settings)
        var saved = try ProviderAccounts.decode(keyed)
        guard let secret = saved.removeValue(forKey: field) else { throw EnrollmentWait.runtime }
        let physical = PhonePublicIdentity.stored(in: StoragePaths.configRoot)
        let stamp = try physical.verified(view.computer)
        check("LI21 the only settings change is one private identity",
              saved == original && saved[enabled] == "false" && KeychainHelper._testWriteCount == writes + 1)
        let visible = view.json.encoded() + snapshot.json.encoded()
        check("LI22 public reply omits private material", !visible.contains(secret) && !visible.contains(account) &&
              !visible.contains(endpoint) && !visible.contains(settings.path))
        let again = try await exchange(request, "assistant_create_prepare_result")
        let existing = MainIdentity.LocalCreation(caller: caller, operationID: "existing") { _, _ in true }
        let reused = try await owner.provisionForLocalCreation(existing)
        check("LI23 repeated prepare and ordinary proof reuse the installed key without writing",
              try ComputerDirectory(json: fieldJSON(again, "directory")) == view &&
              PickerSnapshot(json: fieldJSON(again, "picker")) == snapshot && reused == view.computer &&
              physical.stamp() == stamp && Data(contentsOf: settings) == keyed && KeychainHelper._testWriteCount == writes + 1)

        let line = submit(op, snapshot.context.basis)
        let created = try await exchange(line, "assistant_create_result")
        let result = try AssistantOperationResult(json: fieldJSON(created, "result"))
        let added = try owner.prepare().read()
        guard added.entries.count == 2, let child = added.entries.last else { throw EnrollmentWait.membership }
        let expected = try AssistantOperationResult(for: op, code: .applied, resolved: child.identity, revision: view.revision + 1)
        check("LI24 one real inherited creation retains the primary and publishes a keyless child",
              result == expected && created["ref"] as? String == "one" && added.entries.first?.identity == op.target &&
              added.revision == view.revision + 1 && child.name == "Work" && child.character == .ginger &&
              child.identity.key == nil && child.identity.generation != installed.generation)
        let raw = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(child.identity.id))
        let childView = try ProviderAccounts.extra(raw, main: KeychainHelper.strictSnapshot())
        let resolved = childView.store
        check("LI25 child resolves the shared custom account with the displayed model and effort",
              childView.scope(for: .custom) == .shared && raw[ProviderProfiles.activeProfileKey] == "custom" &&
              ProviderServers.activeServerID(resolved) == custom.id && resolved[KeychainHelper.openAICompatibleModelKey] == model &&
              resolved[KeychainHelper.openAICompatibleReasoningEffortKey] == "medium" &&
              resolved[KeychainHelper.openAICompatibleBaseURLKey] == endpoint && resolved[KeychainHelper.openAICompatibleApiKeyKey] == account)
        check("LI26 no phone switch, identity or account secret copied into the child",
              raw[field] == nil && raw[enabled] == nil && raw[ProviderServers.listKey] == nil &&
              raw[KeychainHelper.openAICompatibleApiKeyKey] == nil && raw[ProviderProfiles.customApiKeyKey] == nil)
        let retry = line.replacingOccurrences(of: #""ref":"one""#, with: #""ref":"retry""#)
        let replay = try await exchange(retry, "assistant_create_result")
        let after = try owner.prepare().read()
        check("LI27 reconnect replays the receipt without another child or revision",
              try AssistantOperationResult(json: fieldJSON(replay, "result")) == expected &&
              replay["ref"] as? String == "retry" && after.revision == added.revision &&
              after.entries.map(\.identity) == added.entries.map(\.identity) && MachineDirectory().status().members.count == 2)

        let off = try await exchange(#"{"type":"phone","ref":"off","action":"status"}"#, "nack")
        let final = try await exchange(statusLine, "host_status_result")
        let channels = final["channels"] as? Object
        let pairing = channels?["pairing"] as? Object
        check("LI28 phone requests remain disabled with no pairing offer",
              off["ref"] as? String == "off" && channels?["phone_switch_saved"] as? Bool == false &&
              channels?["phone_switch_running"] as? Bool == false && pairing?["open"] as? Bool == false &&
              pairing?["serial"] as? Int == 0 && !PhoneExperiment.isEnabled() && !PhoneExperiment.forcedOn())
        check("LI29 no phone service, channel or link files",
              manager.phoneLink == nil && manager.channels[.phone] == nil && PhoneLinkService.productionLinksMade == 0 &&
              PhonePhysicalStore.linkFiles.allSatisfy {
                  !FileManager.default.fileExists(atPath: StoragePaths.dataRoot.appendingPathComponent($0).path)
              })
        check("LI30 main settings and switch revocation stay byte for byte unchanged after prepare",
              try Data(contentsOf: settings) == keyed && physical.stamp() == stamp && Data(contentsOf: epoch) == revoked &&
              PhonePrivateFile.info(epoch).map(PhonePublicIdentity.fileStamp) == epochStamp && KeychainHelper._testWriteCount == writes + 1)
        check("LI31 writer and admissions drain without a provider request",
              !contacted.value && NoticeHTTPTransport.requestsStartedForTesting == 0 &&
              !AssistantControl.supervisorRunning(paths) && writer.pickerService == nil &&
              !writer.gate.isHeld && writer.gate.queued == 0 && manager.mainIdentityRequest == nil &&
              !manager.enrollmentPending && manager.assistantsMenuOperations == 0 && (try? SettingsPendingStore.read().isEmpty) == true)
    }
}
#endif
