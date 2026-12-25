#if os(macOS)
import BrigliaLink
import Darwin
import Foundation

extension Stage4Harness {
    func localCreationHostsSection() async {
        let fresh = (try? freshLocalHostsHome()) == true
        check("LH01 isolated development owner with unused creation paths", fresh)
        guard fresh else { return }
        let completed = (try? await exerciseLocalHosts()) != nil
        check("LH02 completed without starts or bot sends", completed && startedProfiles.isEmpty && api.sent.isEmpty)
    }

    private func freshLocalHostsHome() throws -> Bool {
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
        guard only == "local-creation-hosts", RuntimeSeams.isDev,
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

    private func exerciseLocalHosts() async throws {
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
            writer.pickerService = nil
            SettingsSupersede.uninstall()
            SettingsClient.inProcessWriter = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }
        let original = "lab/original"
        var pins = OpenRouterPinMap.Map.fresh(iid: "lab")
        pins.models[original] = .init(hosts: ["together"], by: .user, at: "2026-01-01")
        try KeychainHelper.saveBatch([
            KeychainHelper.openRouterApiKeyKey: "fixture-router", KeychainHelper.openRouterModelKey: original,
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

        let wire = LocalHostsWire(instance: launch.instanceID, image: launch.image)
        let foreign = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let guessed = try PickerHostQuery(context: .init(computer: foreign,
            target: .init(id: "default", generation: "guess", key: foreign), basis: String(repeating: "a", count: 64)),
            model: "lab/proposed")
        let missing = try await wire.refused(wire.line(guessed), "unavailable")
        check("LH03 lookup cannot provision a missing primary key",
              missing && (try? Data(contentsOf: settings)) == before && !AssistantRegistry.exists())

        let (directory, snapshot) = try await wire.prepare()
        let context = snapshot.context
        let main = try PickerSelection(provider: "openrouter", model: original, effort: .medium, host: .company("together"))
        check("LH04 prepare displays the existing pin on the original primary",
              directory.entries.count == 1 && directory.canCreate && context.computer == directory.computer &&
              context.target == directory.entries.first?.identity && context.target.generation == roster.members.first?.generation &&
              PickerService.CreationDraft.isActive(main, in: snapshot))
        let keyed = try Data(contentsOf: settings)
        let solo = try Data(contentsOf: AssistantRegistry.Paths.live.firstAssistant)
        let scope = PickerService.Scope(computer: context.computer, target: context.target)
        let script = LocalHostsScript()
        guard writer.pickerService == nil else { throw EnrollmentWait.owner }
        writer.pickerService = PickerService(current: { scope }, authorized: { $0 == scope && $1 == .app },
            fetch: { await script.fetch($0, $1) }, pairingValid: { _ in false })
        let query = try PickerHostQuery(context: context, model: "lab/proposed")
        let line = wire.line(query)
        let encoded = Data(query.json.encoded().utf8).base64EncodedString()
        let duplicate = String(line.dropLast()) + #","qu\u0065ry":"\#(encoded)"}"#
        check("LH05 duplicate query after unescaping", try await wire.refused(duplicate, "invalid"))
        let extra = String(line.dropLast()) + #","basis":"old"}"#
        check("LH06 extra outer field", try await wire.refused(extra, "invalid"))
        let wrongType = line.replacingOccurrences(of: #""\#(encoded)""#, with: "false")
        check("LH07 nonstring query", try await wire.refused(wrongType, "invalid"))
        let image = #""image":\#(launch.image)"#
        check("LH08 boolean image", try await wire.refused(line.replacingOccurrences(of: image, with: #""image":true"#), "invalid"))
        check("LH09 wrong image", try await wire.refused(line.replacingOccurrences(of: image, with: #""image":2"#), "stale"))
        let different = String(repeating: launch.instanceID.first == "a" ? "b" : "a", count: 32)
        check("LH10 wrong process", try await wire.refused(line.replacingOccurrences(of: launch.instanceID, with: different), "stale"))
        let badRef = try await wire.exchange(line.replacingOccurrences(of: "lookup", with: "bad ref"))
        check("LH11 malformed ref is withheld", badRef.members?.count == 3 && badRef.member("ref") == nil &&
              badRef.member("ok") == .bool(false) && badRef.member("error") == .string("invalid"))
        check("LH12 empty query", try await wire.refused(wire.request(""), "invalid"))
        // Force one byte in the last quantum. Set a discarded pad bit
        // while keeping the decoded JSON unchanged on lenient decoders.
        let fill = (4 - query.json.encoded().utf8.count % 3) % 3
        let variant = try PickerHostQuery(context: context, model: query.model + String(repeating: "x", count: fill))
        let canonical = Data(variant.json.encoded().utf8).base64EncodedString()
        guard canonical.hasSuffix("fQ==") else { throw EnrollmentWait.runtime }
        let alias = String(canonical.dropLast(3)) + "R=="
        check("LH13 noncanonical base64 padding bits", try await wire.refused(wire.request(alias), "invalid"))
        let expanded = query.json.encoded().replacingOccurrences(of: #""v":2"#, with: #""v":2,"v":2"#)
        check("LH14 duplicate inner version", try await wire.refused(wire.request(Data(expanded.utf8).base64EncodedString()), "invalid"))
        let spaced = " " + query.json.encoded()
        check("LH15 noncompact query", try await wire.refused(wire.request(Data(spaced.utf8).base64EncodedString()), "invalid"))
        // Extend only the encoding of valid fields so the byte cap is
        // the reason for refusal, independent of the model length limit.
        let escaped = query.json.encoded().replacingOccurrences(of: context.computer.hex,
            with: context.computer.hex.utf8.map { "\\u00" + String($0, radix: 16) }.joined())
        let remaining = 2_049 - escaped.utf8.count
        let suffix = String(repeating: #"\u0078"#, count: remaining / 6) + String(repeating: "x", count: remaining % 6)
        let oversized = Data(escaped.replacingOccurrences(of: query.model, with: query.model + suffix).utf8)
        guard oversized.count == 2_049,
              (try? PickerHostQuery(json: LinkJSON.parse(bytes: Array(oversized), maximumBytes: 2_049))) != nil
        else { throw EnrollmentWait.runtime }
        check("LH16 oversized query", try await wire.refused(wire.request(oversized.base64EncodedString()), "invalid"))
        let padded = line + String(repeating: " ", count: 4_096 - line.utf8.count)
        check("LH17 oversized raw line", try await wire.refused(padded + " ", "invalid"))
        let moved = try AssistantIdentity(id: "default", generation: "other", key: context.computer)
        let otherGeneration = try PickerHostQuery(context: .init(computer: context.computer, target: moved,
            basis: context.basis), model: query.model)
        check("LH18 wrong primary generation", try await wire.refused(wire.line(otherGeneration), "stale"))
        let otherKey = try AssistantIdentity(id: "default", generation: context.target.generation, key: foreign)
        let otherComputer = try PickerHostQuery(context: .init(computer: foreign, target: otherKey,
            basis: context.basis), model: query.model)
        check("LH19 wrong computer", try await wire.refused(wire.line(otherComputer), "stale"))
        let obsolete = String(repeating: context.basis.first == "a" ? "b" : "a", count: 64)
        let stale = try PickerHostQuery(context: .init(computer: context.computer, target: context.target,
            basis: obsolete), model: query.model)
        check("LH20 stale display gets only a correlated typed failure",
              try await wire.hosts(wire.line(stale)) == PickerHosts(query: stale, failure: .stale))
        guard let token = writer.gate.acquireIfIdle() else { throw EnrollmentWait.owner }
        let busy = try await wire.refused(line, "busy")
        writer.gate.release(token)
        check("LH21 busy writer refuses lookup", busy)
        check("LH22 no fetch for malformed, foreign, stale or busy requests", script.calls == 0)

        script.step = .failed
        check("LH23 listing failure drops the raw reason at the exact line limit",
              try await wire.hosts(padded) == PickerHosts(query: query, failure: .unavailable) && script.calls == 1)
        script.step = .timeout
        check("LH24 timeout remains typed", try await wire.hosts(line) == PickerHosts(query: query, failure: .timeout) &&
              script.calls == 2)
        script.step = .cancel
        check("LH25 cancelled lookup returns no listing", try await wire.refused(line, "unavailable") && script.calls == 3)
        script.step = .replace
        check("LH26 replacing and restoring the picker during fetch revokes the reply",
              try await wire.refused(line, "unavailable") && script.calls == 4)
        script.step = .available
        let hosts = try await wire.hosts(line)
        check("LH27 proposed model returns only supported rows", hosts.query == query && hosts.failure == nil &&
              hosts.model?.id == query.model && hosts.rows.map(\.slug) == ["fireworks", "together"] && script.calls == 5)
        let journal = AssistantRegistry.Paths.live.machine.appendingPathComponent("assistant-operations")
        check("LH28 lookup leaves settings, roster and creation journal untouched",
              try Data(contentsOf: settings) == keyed && Data(contentsOf: AssistantRegistry.Paths.live.firstAssistant) == solo &&
              PhonePrivateFile.info(journal) == nil && !AssistantRegistry.exists() && manager.assistantsMenuOperations == 0)

        let choice = try PickerSelection(provider: "openrouter", model: query.model, effort: .high, host: .company("fireworks"))
        func create(_ id: String) async throws -> AssistantOperationResult {
            let operation = try AssistantOperation(operationID: id, computer: context.computer, target: context.target,
                revision: directory.revision, action: .create(name: "Work", character: .ginger,
                    choice: .init(basis: context.basis, selection: choice)))
            return try await wire.create(operation, context.basis, main)
        }
        script.step = .withdrawn
        let withdrawn = try await create("withdrawn")
        check("LH29 create verifies again and refuses a withdrawn host",
              withdrawn.code == .invalid && script.calls == 6 && !AssistantRegistry.exists())
        script.step = .available
        let created = try await create("chosen")
        let added = try MachineDirectory().status()
        check("LH30 verified explicit choice publishes exactly one new generation",
              created.code == .applied && created.revision == directory.revision + 1 && added.members.count == 2 &&
              added.members.last?.id == created.target.id && added.members.last?.generation == created.target.generation &&
              script.calls == 7)
        guard created.code == .applied else { throw EnrollmentWait.membership }
        let child = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(created.target.id))
        check("LH31 child saves exactly the offered host with its model and effort",
              child[ProviderProfiles.activeProfileKey] == "openrouter" && child[KeychainHelper.openRouterModelKey] == query.model &&
              child[KeychainHelper.openRouterReasoningEffortKey] == "high" && child[ProviderAccounts.bindingKey] != nil &&
              child[KeychainHelper.openRouterApiKeyKey] == nil && OpenRouterPinMap.effectivePin(child, model: query.model) == ["fireworks"])
        check("LH32 main settings are byte identical with no phone or pending work",
              try Data(contentsOf: settings) == keyed && manager.phoneLink == nil && manager.channels[.phone] == nil &&
              SettingsPendingStore.read().isEmpty && !writer.gate.isHeld)
        script.step = .failed
        check("LH33 replay uses the receipt without another host lookup", try await create("chosen") == created && script.calls == 7)

        let (_, next) = try await wire.prepare()
        let current = try PickerHostQuery(context: next.context, model: query.model)
        script.step = .change
        let changed = try await wire.refused(wire.line(current), "unavailable")
        check("LH34 main setup changed during lookup suppresses the successful provider answer",
              changed && script.changed && script.calls == 8)
        check("LH35 changed basis fails before another fetch",
              try await wire.hosts(wire.line(current)) == PickerHosts(query: current, failure: .stale) && script.calls == 8)
        let (_, refreshed) = try await wire.prepare()
        let refreshedLine = wire.line(try PickerHostQuery(context: refreshed.context, model: query.model))
        check("LH36 preparing a fresh basis never looks up hosts", refreshed.context != next.context && script.calls == 8)
        script.step = .concurrent(wire, refreshedLine)
        let fresh = try await wire.hosts(refreshedLine)
        check("LH37 another socket gets busy while the first fetch is suspended",
              script.busy && fresh.failure == nil && fresh.query.context == refreshed.context && script.calls == 9)
        script.step = .intent
        check("LH38 replacing the running intent revokes the outstanding lookup",
              try await wire.refused(refreshedLine, "unavailable") && script.calls == 10)
        check("LH39 admissions drain with the same two assistants and no phone",
              try MachineDirectory().status() == added && manager.assistantsMenuOperations == 0 &&
              manager.phoneLink == nil && manager.channels[.phone] == nil && !writer.gate.isHeld && script.expected)
    }
}

@MainActor
private final class LocalHostsScript {
    enum Step {
        case failed, timeout, cancel, replace, available, withdrawn, change, intent
        case concurrent(LocalHostsWire, String)
    }
    var step: Step = .failed
    var calls = 0
    var expected = true
    var changed = false
    var busy = false

    func fetch(_ model: String, _ key: String) async -> PhoneStateSnapshot.ListingFetch? {
        calls += 1
        guard model == "lab/proposed", key == "fixture-router" else { expected = false; return nil }
        await Task.yield()
        switch step {
        case .failed: return .failed("fixture-router raw error")
        case .timeout: return .timeout
        case .cancel: withUnsafeCurrentTask { $0?.cancel() }
        case .replace:
            guard let writer = SettingsClient.inProcessWriter else { expected = false; return nil }
            let installed = writer.pickerService
            writer.pickerService = nil
            writer.pickerService = installed
        case .available: break
        case .withdrawn: return HostContractPickerV2.endpoints(["together"])
        case .concurrent(let wire, let line):
            step = .failed
            busy = (try? await wire.refused(line, "busy")) == true
        case .intent:
            let intent = HostIntent.Record(desired: HostIntent.running, counter: 2, writer: "app", at: 2)
            do { try HostFiles.write(JSONEncoder().encode(intent), to: HostFiles.intent) }
            catch { expected = false }
        case .change:
            do {
                try KeychainHelper.save(key: KeychainHelper.openRouterModelKey, value: "lab/changed")
                changed = true
            } catch { expected = false }
        }
        return HostContractPickerV2.endpoints(["fireworks", "together"])
    }
}

private struct LocalHostsWire {
    let instance: String
    let image: Int
    var base: String { #""ref":"lookup","instance_id":"\#(instance)","image":\#(image)"# }

    func request(_ encoded: String) -> String {
        #"{"type":"assistant_create_hosts",\#(base),"query":"\#(encoded)"}"#
    }

    func line(_ query: PickerHostQuery) -> String {
        request(Data(query.json.encoded().utf8).base64EncodedString())
    }

    func exchange(_ line: String, _ command: String = "assistant_create_hosts") async throws -> LinkJSON {
        let path = AppChatSocketServer.socketURL.path
        let type = command + "_result"
        return try await PhoneEnrollmentSocket.io {
            guard var client = TestChatClient.connect(path: path) else { throw EnrollmentWait.owner }
            defer { client.closeConnection() }
            client.sendRaw(line + "\n")
            guard let event = client.readEvent(ofType: type, timeoutSeconds: 30) else { throw EnrollmentWait.runtime }
            let data = try JSONSerialization.data(withJSONObject: event)
            return try LinkJSON.parse(bytes: Array(data), maximumBytes: 96_000)
        }
    }

    func refused(_ line: String, _ code: String) async throws -> Bool {
        let reply = try await exchange(line)
        return reply.members?.count == 4 && reply.member("ref") == .string("lookup") &&
            reply.member("ok") == .bool(false) && reply.member("error") == .string(code)
    }

    private func field(_ reply: LinkJSON, _ key: String, limit: Int) throws -> LinkJSON {
        guard reply.member("ref") == .string("lookup"), reply.member("ok") == .bool(true),
              let encoded = reply.member(key)?.stringValue, let data = Data(base64Encoded: encoded),
              data.base64EncodedString() == encoded else { throw EnrollmentWait.runtime }
        let value = try LinkJSON.parse(bytes: Array(data), maximumBytes: limit)
        guard Data(value.encoded().utf8) == data else { throw EnrollmentWait.runtime }
        return value
    }

    func prepare() async throws -> (ComputerDirectory, PickerSnapshot) {
        let reply = try await exchange(#"{"type":"assistant_create_prepare",\#(base)}"#, "assistant_create_prepare")
        guard reply.members?.count == 5 else { throw EnrollmentWait.runtime }
        return try (ComputerDirectory(json: field(reply, "directory", limit: 24_000)),
                    PickerSnapshot(json: field(reply, "picker", limit: 20_000)))
    }

    func hosts(_ line: String) async throws -> PickerHosts {
        let reply = try await exchange(line)
        guard reply.members?.count == 4 else { throw EnrollmentWait.runtime }
        let value = try field(reply, "hosts", limit: 20_000)
        let result = try PickerHosts(json: value)
        guard result.json == value else { throw EnrollmentWait.runtime }
        return result
    }

    func create(_ operation: AssistantOperation, _ basis: String, _ main: PickerSelection) async throws -> AssistantOperationResult {
        let body = Data(operation.json.encoded().utf8).base64EncodedString()
        let shown = Data(main.json.encoded().utf8).base64EncodedString()
        let line = #"{"type":"assistant_create",\#(base),"operation":"\#(body)","basis":"\#(basis)","main":"\#(shown)"}"#
        let reply = try await exchange(line, "assistant_create")
        guard reply.members?.count == 4 else { throw EnrollmentWait.runtime }
        let result = try AssistantOperationResult(json: field(reply, "result", limit: 4_096))
        guard result.matches(operation) else { throw EnrollmentWait.runtime }
        return result
    }
}
#endif
