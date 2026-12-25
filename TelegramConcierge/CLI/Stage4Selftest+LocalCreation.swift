#if os(macOS)
import BrigliaLink
import Darwin
import Foundation

extension Stage4Harness {
    func localCreationSection() async {
        let fresh = (try? freshLocalCreationHome()) == true
        check("LC01 fresh private development installation", fresh)
        guard fresh else { return }
        let complete: Bool
        do {
            try await exerciseLocalCreation()
            complete = true
        } catch { complete = false }
        check("LC02 completed without starts or bot sends", complete && startedProfiles.isEmpty && api.sent.isEmpty)
    }

    private func freshLocalCreationHome() throws -> Bool {
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let paths = AssistantRegistry.Paths.live
        let unused = [HostStoredState.settingsFile, SettingsPendingStore.url, paths.firstAssistant,
                      paths.machine.appendingPathComponent("assistant-operations"), ReplacementEpoch.url,
                      AssistantProfile.extraConfigRoot("probe").deletingLastPathComponent(),
                      AssistantProfile.extraDataRoot("probe").deletingLastPathComponent(),
                      HostFiles.directory, AppChatSocketServer.socketURL]
        guard only == "local-creation", adaCLIVersion.hasSuffix("-dev"),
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

    private func exerciseLocalCreation() async throws {
        let features = "unified_updates,host_api_max=1,runner_v1"
        unsetenv(AssistantProfile.experimentalKey)
        unsetenv(PhoneExperiment.key)
        setenv(HostContext.featuresKey, features, 1)
        defer {
            HostContext.setForTesting(nil)
            unsetenv(HostContext.featuresKey)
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
        let manager = ConversationManager()
        manager.isPolling = true
        manager.runMode = .full
        manager.startupRecoveryDone = true
        manager.activateUpgradeWorker(lease, kind: "daemon")
        let writer = manager.settingsWriter
        SettingsClient.inProcessWriter = writer
        let server = AppChatSocketServer.shared
        defer {
            server.stop()
            SettingsSupersede.uninstall()
            SettingsClient.inProcessWriter = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }
        let model = "lab/original"
        var pins = OpenRouterPinMap.Map.fresh(iid: "lab")
        pins.models[model] = .init(hosts: ["lab", "together"], by: .user, at: "2026-01-01")
        try KeychainHelper.saveBatch([
            KeychainHelper.openRouterApiKeyKey: "fixture-router", KeychainHelper.openRouterModelKey: model,
            KeychainHelper.openRouterReasoningEffortKey: "medium", OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(pins),
            ProviderAccounts.backendMigrated: "1"
        ])
        try ProviderProfiles.activate(.openrouter)
        SettingsSupersede.install()
        let settings = HostStoredState.settingsFile
        let before = try Data(contentsOf: settings)
        let roster = try MachineDirectory().prepare(wait: 0)
        let intent = HostIntent.Record(desired: HostIntent.running, counter: 1, writer: "app", at: 1)
        try HostFiles.write(JSONEncoder().encode(intent), to: HostFiles.intent)
        try PhonePrivateFile.lock(HostFiles.intentLock, exclusive: true, create: true).release()
        server.start(manager: manager)

        typealias Object = [String: Any]
        let prepare = "assistant_create_prepare", create = "assistant_create"
        let path = AppChatSocketServer.socketURL.path
        // A new connection for every exchange. A pipelined ping allows
        // the client to discard a result without racing publication.
        func exchange(_ line: String, _ type: String) async throws -> Object {
            let data = try await PhoneEnrollmentSocket.io {
                guard var client = TestChatClient.connect(path: path) else { throw EnrollmentWait.owner }
                defer { client.closeConnection() }
                client.sendRaw(line + "\n")
                guard let event = client.readEvent(ofType: type, timeoutSeconds: 30) else { throw EnrollmentWait.runtime }
                return try JSONSerialization.data(withJSONObject: event)
            }
            guard let reply = try JSONSerialization.jsonObject(with: data) as? Object else { throw EnrollmentWait.runtime }
            return reply
        }
        func field(_ object: Object, _ key: String) throws -> LinkJSON {
            guard object["ok"] as? Bool == true, let value = object[key] as? String,
                  let bytes = Data(base64Encoded: value), bytes.base64EncodedString() == value
            else { throw EnrollmentWait.runtime }
            let json = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 24_000)
            guard bytes == Data(json.encoded().utf8) else { throw EnrollmentWait.runtime }
            return json
        }
        func refused(_ line: String, _ code: String, type: String = "assistant_create_prepare") async throws -> Bool {
            let result = try await exchange(line, type + "_result")
            return result.count == 4 && result["ref"] as? String == "one" &&
                result["ok"] as? Bool == false && result["error"] as? String == code
        }
        let status = try await exchange(#"{"type":"host_status","ref":"status"}"#, "host_status_result")
        guard let instance = status["instance_id"] as? String, let image = status["image"] as? Int else {
            throw EnrollmentWait.owner
        }
        check("LC03 ordinary status leaves the unpaired solo store alone",
              instance == launch.instanceID && image == launch.image && (try? Data(contentsOf: settings)) == before)
        let base = #""ref":"one","instance_id":"\#(instance)","image":\#(image)"#
        let request = #"{"type":"assistant_create_prepare",\#(base)}"#
        check("LC04 duplicate field", try await refused(#"{"type":"assistant_create_prepare","image":1,\#(base)}"#, "invalid"))
        check("LC05 boolean image", try await refused(String(request.dropLast(2)) + "true}", "invalid"))
        check("LC06 fractional image", try await refused(String(request.dropLast()) + ".0}", "invalid"))
        check("LC07 extra field", try await refused(String(request.dropLast()) + #","extra":"untrusted"}"#, "invalid"))
        check("LC08 other instance", try await refused(request.replacingOccurrences(of: instance,
              with: String(repeating: instance.first == "a" ? "b" : "a", count: 32)), "stale"))
        check("LC09 other image", try await refused(String(request.dropLast(2)) + "2}", "stale"))
        guard let token = writer.gate.acquireIfIdle() else { throw EnrollmentWait.owner }
        let busy = try await refused(request, "busy")
        writer.gate.release(token)
        check("LC10 busy writer refuses before provisioning", busy && (try? Data(contentsOf: settings)) == before)
        let first = try await exchange(request, prepare + "_result")
        let view = try ComputerDirectory(json: field(first, "directory"))
        let snapshot = try PickerSnapshot(json: field(first, "picker"))
        guard let primary = view.entries.first?.identity else { throw EnrollmentWait.owner }
        check("LC11 eligible keyed solo retains the installed generation",
              first.count == 5 && first["ref"] as? String == "one" && view.canCreate && view.entries.count == 1 &&
              primary.generation == roster.members.first?.generation && primary.key == view.computer)
        let main = try PickerSelection(provider: "openrouter", model: model, effort: .medium, host: .remembered)
        check("LC12 actual displayed selection", snapshot.context.target == primary && snapshot.context.computer == view.computer &&
              PickerService.CreationDraft.isActive(main, in: snapshot))
        let keyed = try Data(contentsOf: settings)
        var publicChange = try ProviderAccounts.decode(keyed)
        publicChange.removeValue(forKey: KeychainHelper.phoneLinkKeyKey)
        let same = try await exchange(request, prepare + "_result")
        check("LC13 repeated prepare changes only the missing identity once",
              try publicChange == ProviderAccounts.decode(before) && same["directory"] as? String == first["directory"] as? String &&
              same["picker"] as? String == first["picker"] as? String && Data(contentsOf: settings) == keyed)

        func operation(_ id: String, _ name: String, target: AssistantIdentity? = nil) throws -> AssistantOperation {
            try AssistantOperation(operationID: id, computer: view.computer, target: target ?? primary, revision: view.revision,
                                   action: .create(name: name, character: .ginger, choice: nil))
        }
        func submit(_ body: Data, mainSelection: PickerSelection? = nil, basis: String? = nil) -> String {
            let selection = Data((mainSelection ?? main).json.encoded().utf8).base64EncodedString()
            let shown = basis ?? snapshot.context.basis
            return #"{"type":"assistant_create",\#(base),"operation":"\#(body.base64EncodedString())","basis":"\#(shown)","main":"\#(selection)"}"#
        }
        func result(_ line: String, ref: String = "one") async throws -> AssistantOperationResult {
            let reply = try await exchange(line, create + "_result")
            guard reply.count == 4, reply["ref"] as? String == ref else { throw EnrollmentWait.runtime }
            return try AssistantOperationResult(json: field(reply, "result"))
        }
        let op = try operation("first", "Work")
        let bytes = Data(op.json.encoded().utf8)
        let line = submit(bytes)
        check("LC14 oversized operation", try await refused(submit(Data(repeating: 65, count: 4_097)), "invalid", type: create))
        check("LC15 noncompact operation", try await refused(submit(bytes + Data([10])), "invalid", type: create))
        check("LC16 malformed main", try await refused(line.replacingOccurrences(of: #""main":""#, with: #""main":"!"#),
                                                        "invalid", type: create))
        let moved = try AssistantIdentity(id: primary.id, generation: "other", key: view.computer)
        let wrong = try operation("first", "Work", target: moved)
        check("LC17 stale primary cannot claim the operation", try await refused(submit(Data(wrong.json.encoded().utf8)),
                                                                                "stale", type: create))
        let obsolete = try PickerSelection(provider: "openrouter", model: "lab/obsolete", effort: .medium, host: .remembered)
        let stale = try operation("stale", "Old")
        let outdated = try await result(submit(Data(stale.json.encoded().utf8), mainSelection: obsolete))
        check("LC18 wrong displayed model gives typed stale", try outdated == AssistantOperationResult(for: stale, code: .stale))
        let pong = try await exchange(line + "\n" + #"{"type":"ping","ref":"after"}"#, "pong")
        let added = try DirectoryObservations.Owner(manager).prepare().read()
        guard added.entries.count == 2, let child = added.entries.last else { throw EnrollmentWait.membership }
        check("LC19 ignored reply still publishes once before the ordinary pong", pong["ref"] as? String == "after" &&
              child.name == "Work" && child.character == .ginger && child.identity.key == nil && added.revision == view.revision + 1)
        let expected = try AssistantOperationResult(for: op, code: .applied, resolved: child.identity, revision: added.revision)
        let retry = line.replacingOccurrences(of: #""ref":"one""#, with: #""ref":"retry""#)
        check("LC20 new connection and ref recover the confirmed result", try await result(retry, ref: "retry") == expected)
        let inherited = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(child.identity.id))
        check("LC21 child inherits model effort and ordered pins through a shared binding",
              inherited[ProviderProfiles.activeProfileKey] == "openrouter" && inherited[KeychainHelper.openRouterModelKey] == model &&
              inherited[KeychainHelper.openRouterReasoningEffortKey] == "medium" && inherited[ProviderAccounts.bindingKey] != nil &&
              inherited[KeychainHelper.openRouterApiKeyKey] == nil && OpenRouterPinMap.effectivePin(inherited, model: model) == ["lab", "together"])
        check("LC22 main settings and writer remain unchanged", (try? Data(contentsOf: settings)) == keyed &&
              writer.pickerService == nil && !writer.gate.isHeld && (try? SettingsPendingStore.read().isEmpty) == true)
        let conflict = try operation("first", "Other")
        check("LC23 same ID with another body conflicts", try await result(submit(Data(conflict.json.encoded().utf8))).code == .conflict)
        let shown = try await exchange(request, prepare + "_result")
        let next = try PickerSnapshot(json: field(shown, "picker"))
        let second = try AssistantOperation(operationID: "next", computer: view.computer, target: primary,
            revision: added.revision, action: .create(name: "Next", character: .tofu, choice: nil))
        let confirmed = submit(Data(second.json.encoded().utf8), basis: next.context.basis)
        try KeychainHelper.save(key: KeychainHelper.openRouterModelKey, value: "lab/changed")
        check("LC24 model change does not prevent committed replay", try await result(line) == expected)
        check("LC25 actual model change blocks a new confirmed creation", try await result(confirmed).code == .stale)
        let lookup = try await exchange(#"{"type":"settings_result","ref":"legacy","request_id":"first"}"#, "settings_result")
        check("LC26 legacy settings lookup remains independent", lookup["ref"] as? String == "legacy" &&
              lookup["state"] as? String == "uncertain" && lookup["result"] == nil)
        let badRef = try await exchange(request.replacingOccurrences(of: "one", with: "bad ref"), prepare + "_result")
        check("LC27 malformed correlation is not echoed", badRef.count == 3 && badRef["ref"] == nil &&
              badRef["ok"] as? Bool == false && badRef["error"] as? String == "invalid")
        var oldHost = launch
        oldHost.features.remove("runner_v1")
        HostContext.setForTesting(oldHost)
        check("LC28 old host cannot prepare", try await refused(request, "unavailable"))
        HostContext.setForTesting(launch)
        let upper = submit(bytes, basis: String(repeating: "A", count: 64))
        check("LC29 malformed basis cannot retrieve a receipt", try await refused(upper, "invalid", type: create))
        // An AI change waits for the running task to end. The app then says
        // that the computer is busy, not that Briglia may be off.
        let query = try PickerHostQuery(context: next.context, model: model)
        let hosts = #"{"type":"assistant_create_hosts",\#(base),"query":"\#(Data(query.json.encoded().utf8).base64EncodedString())"}"#
        let pick = try HostContractPickerV2.operation("waiting", next, "openrouter", model, .high, .automatic)
        let choice = PickerIntent(pick, authority: .app)
        guard let receipt = choice.receiptID(for: pick) else { throw EnrollmentWait.runtime }
        var change = PreparedChange(id: receipt, origin: "picker_v2", label: "AI selection", epoch: 0)
        change.routePickerProvider = "openrouter"
        change.acceptPending = true
        change.routeDigest = "route"
        change.requestDigest = choice.digest
        change.pickerIntent = choice
        change.version = .pickerV2
        try SettingsPendingStore.update { doc in
            doc.callerRequests = [.init(id: receipt, digest: choice.digest, state: "in_flight", at: Date())]
        }
        manager.activeRunId = UUID()
        let ticket = try SettingsWriter.stage(change)
        let prepareWaits = try await refused(request, "busy")
        await manager.settingsApplyTask?.value
        let hostsWait = try await refused(hosts, "busy", type: "assistant_create_hosts")
        await manager.settingsApplyTask?.value
        let kept = try SettingsPendingStore.read().slots["ai"]?.staged?.ticket == ticket
        _ = try SettingsWriter.cancelStaged(ticket: ticket)
        // Still working, but nothing waits any more.
        let free = try await exchange(request, prepare + "_result")
        manager.activeRunId = nil
        check("LC32 a waiting AI change answers busy, a running task alone doesn't",
              prepareWaits && hostsWait && kept && free["ok"] as? Bool == true)
        try SettingsPendingStore.update { doc in
            doc.attempts["local"] = .init(attempt: "local", operation: "commit", category: "ai",
                clientRequestId: "test", label: "test", authEffect: false, secretsKeys: [],
                steps: ["intent"], startedAt: Date(timeIntervalSince1970: 1))
        }
        let pending = try Data(contentsOf: SettingsPendingStore.url)
        let blocked = try await refused(confirmed, "busy", type: create)
        check("LC30 unfinished settings commit is preserved", blocked && (try? Data(contentsOf: SettingsPendingStore.url)) == pending)
        check("LC31 still one child and no phone", try MachineDirectory().status().members.count == 2 &&
              manager.phoneLink == nil && manager.channels[.phone] == nil && manager.assistantsMenuOperations == 0)

        // The first assistant runs on a server that 0.2.86 saved with a key
        // at a plain address. No new one can be saved there.
        try SettingsPendingStore.update { doc in doc.attempts["local"] = nil }
        let box = ProviderServers.Server(id: "srv-00000001", name: "Lab", baseURL: "http://gpu-box:8000/v1",
            apiKey: "fixture-server", model: "lab-model", effort: "high", textOnly: false, wireProtocol: nil)
        var older = try ProviderAccounts.decode(Data(contentsOf: settings))
        older[ProviderServers.listKey] = ProviderServers.encode([box])
        _ = try ProviderServers.use(box.id, in: &older)
        let written = Data(try ProviderAccounts.encoded(older).utf8)
        try PhonePrivateFile.write(written, settings)
        let plain = try await exchange(request, prepare + "_result")
        check("LC33 New assistant opens while the first one uses a server at a plain address", plain["ok"] as? Bool == true)
        guard plain["ok"] as? Bool == true else { return }
        let listed = try ComputerDirectory(json: field(plain, "directory"))
        let offered = try PickerSnapshot(json: field(plain, "picker"))
        guard let row = offered.providers.first(where: { $0.id == offered.active }), let firstNow = listed.entries.first
        else { throw EnrollmentWait.runtime }
        check("LC34 that server is shown as the AI in use, without its address",
              row.id == "server:" + box.id && row.label == "Lab" && row.model == box.model && row.effort == .high &&
              !offered.json.encoded().contains("gpu-box"))
        let third = try AssistantOperation(operationID: "third", computer: listed.computer, target: firstNow.identity,
            revision: listed.revision, action: .create(name: "Third", character: .tofu, choice: nil))
        let outcome = try await result(submit(Data(third.json.encoded().utf8),
            mainSelection: PickerSelection(provider: row.id, model: row.model, effort: row.effort), basis: offered.context.basis))
        let new = try DirectoryObservations.Owner(manager).prepare().read().entries.first { $0.name == "Third" }
        check("LC35 an assistant with the same AI is created", outcome.code == .applied && new != nil)
        guard let made = new else { return }
        let file = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(made.identity.id))
        let resolved = try ProviderAccounts.extra(file, main: KeychainHelper.strictSnapshot()).store
        check("LC36 it uses the same address and key, stored only once",
              ProviderServers.activeServerID(resolved) == box.id &&
              resolved[KeychainHelper.openAICompatibleBaseURLKey] == box.baseURL &&
              resolved[KeychainHelper.openAICompatibleApiKeyKey] == box.apiKey &&
              !file.values.contains { $0.contains("fixture-server") } && (try? Data(contentsOf: settings)) == written)
    }
}
#endif
