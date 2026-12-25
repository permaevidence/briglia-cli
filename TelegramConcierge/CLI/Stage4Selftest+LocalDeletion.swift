#if os(macOS)
import BrigliaLink
import Darwin
import Foundation

extension Stage4Harness {
    func localDeletionSection() async {
        let fresh = (try? freshLocalDeletionHome()) == true
        check("LD01 unused private owner and profile roots", fresh)
        guard fresh else { return }
        let complete = (try? await exerciseLocalDeletion()) != nil
        check("LD02 completed without assistant starts or bot sends", complete && startedProfiles.isEmpty && api.sent.isEmpty)
    }

    private func freshLocalDeletionHome() throws -> Bool {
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
        guard only == "local-deletion", RuntimeSeams.isDev,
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

    private func exerciseLocalDeletion() async throws {
        let features = "unified_updates,host_api_max=1,runner_v1"
        unsetenv(AssistantProfile.experimentalKey)
        setenv(PhoneExperiment.key, "0", 1)
        setenv(HostContext.featuresKey, features, 1)
        setenv(Prefs.testSuitePrefixKey, Stage4Selftest.linkName + "-", 1)
        let contacted = S4Flag()
        KeyedHTTP.hopForTesting = { _ in contacted.set(true); throw EnrollmentWait.runtime }
        OpenRouterProviderPin.fetchOverride = { _, _ in contacted.set(true); throw EnrollmentWait.runtime }
        defer {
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
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { if lease.held { lease.release() } }
        let settings = HostStoredState.settingsFile
        try KeychainHelper.saveBatch([KeychainHelper.assistantNameKey: "Main", KeychainHelper.phoneAppEnabledKey: "false",
                                      ProviderAccounts.backendMigrated: "1"])
        let epoch = try Data(contentsOf: PhoneGrantEpoch.url)
        let solo = try MachineDirectory().prepare(wait: 0)
        let manager = ConversationManager()
        manager.turnResponseForTesting = { contacted.set(true); throw EnrollmentWait.runtime }
        manager.isPolling = true
        manager.runMode = .full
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

        typealias Object = [String: Any]
        let path = AppChatSocketServer.socketURL.path
        let prepare = "assistant_delete_prepare", submit = "assistant_delete"
        // Each exchange reconnects, including retries with a new ref.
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
        func field(_ reply: Object, _ name: String, ref: String = "one") throws -> LinkJSON {
            guard reply.count == 4, reply["ref"] as? String == ref, reply["ok"] as? Bool == true,
                  let value = reply[name] as? String, let data = Data(base64Encoded: value),
                  data.base64EncodedString() == value else { throw EnrollmentWait.runtime }
            let json = try LinkJSON.parse(bytes: Array(data), maximumBytes: 24_000)
            guard data == Data(json.encoded().utf8) else { throw EnrollmentWait.runtime }
            return json
        }
        @MainActor func refused(_ line: String, _ reason: String, type: String = "assistant_delete") async throws -> Bool {
            let reply = try await exchange(line, type + "_result")
            return reply.count == 4 && reply["ref"] as? String == "one" &&
                reply["ok"] as? Bool == false && reply["error"] as? String == reason
        }
        let before = try Data(contentsOf: settings)
        let status = try await exchange(#"{"type":"host_status","ref":"status"}"#, "host_status_result")
        guard let instance = status["instance_id"] as? String, let image = status["image"] as? Int,
              instance == launch.instanceID, image == launch.image else { throw EnrollmentWait.owner }
        let base = #""ref":"one","instance_id":"\#(instance)","image":\#(image)"#
        let request = #"{"type":"assistant_delete_prepare",\#(base)}"#
        check("LD03 status leaves identity absent",
              try Data(contentsOf: settings) == before && !AssistantRegistry.exists())

        // Ordinary provisioning initializes only private scratch profiles.
        // Neither the target nor any sibling is enabled for autostart.
        let name = "Café  Work"
        let home = LandingZone.defaultExtraHome("work")
        let keep = home.appendingPathComponent("keep")
        let content = Data("personal file".utf8)
        for id in ["work", "health", "coder", "w1", "w2", "assistant", "probe"] {
            try await AssistantControl.create(.init(profile: id, displayName: id == "work" ? name : id,
                                                     homeFolder: LandingZone.defaultExtraHome(id)), autostart: false)
        }
        try content.write(to: keep, options: .withoutOverwriting)
        let roster = try MachineDirectory().status()
        guard let child = roster.members.first(where: { $0.id == "work" }), roster.members.count == 8,
              roster.revision > 1, roster.members.first == solo.members.first else { throw EnrollmentWait.membership }
        let config = AssistantProfile.extraConfigRoot(child.id)
        let data = AssistantProfile.extraDataRoot(child.id)
        let leases = MemberLeases.extraDirectory(child.id, generation: child.generation)
        guard let installed = registry(), installed.record(child.id)?.autostart == false,
              AssistantProfile.readMetadata(child.id)?.homeFolder == home.path,
              try AssistantLifecycle.users(in: leases).isEmpty, UnleasedInstances.probe(data) == .free,
              Prefs.suiteName(profile: child.id)?.hasPrefix(Stage4Selftest.linkName + "-") == true,
              !AssistantControl.supervisorRunning(.live) else { throw EnrollmentWait.owner }
        let target = try AssistantIdentity(id: child.id, generation: child.generation, key: nil)
        let foreign = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        func line(_ data: Data, ref: String = "one") -> String {
            let fields = base.replacingOccurrences(of: #""ref":"one""#, with: #""ref":"\#(ref)""#)
            return #"{"type":"assistant_delete",\#(fields),"operation":"\#(data.base64EncodedString())"}"#
        }
        let guess = try AssistantOperation(operationID: "guess", computer: foreign, target: target,
                                            revision: roster.revision, action: .delete(confirmedName: name))
        let guessed = line(Data(guess.json.encoded().utf8))
        let unkeyed = try Data(contentsOf: settings)
        check("LD04 submit cannot install a key", try await refused(guessed, "unavailable") && Data(contentsOf: settings) == unkeyed)
        // Assistants from the menu or Telegram come before any key. Asking
        // for the list makes the first one, unless there may have been one.
        let keyField = KeychainHelper.phoneLinkKeyKey
        func keyless() throws -> Bool {
            try Data(contentsOf: settings) == unkeyed && MachineDirectory().status() == roster && registry() == installed
        }
        let old = request.replacingOccurrences(of: #""image":\#(image)"#, with: #""image":\#(image + 1)"#)
        let staleCaller = try await refused(old, "stale", type: prepare)
        check("LD57 a caller of another program makes no key", try staleCaller && keyless())
        var broken = try ProviderAccounts.decode(unkeyed)
        broken[keyField] = "broken"
        let damaged = try JSONEncoder().encode(broken)
        try PhonePrivateFile.write(damaged, settings)
        let keptDamaged = try await refused(request, "unavailable", type: prepare) && Data(contentsOf: settings) == damaged
        try PhonePrivateFile.write(unkeyed, settings)
        check("LD58 a damaged key is never replaced", try keptDamaged && keyless())
        let pairings = StoragePaths.dataRoot.appendingPathComponent(LinkFile.pairings.rawValue)
        let residue = Data("{".utf8)
        try PhonePrivateFile.write(residue, pairings)
        let keptPairing = try await refused(request, "phone_reset", type: prepare) && Data(contentsOf: pairings) == residue
        try FileManager.default.removeItem(at: pairings)
        check("LD59 a phone that was connected before forbids a new key", try keptPairing && keyless())
        try AssistantRegistry.withLock(.live) { (doc: inout AssistantRegistry.Document?) -> Void in
            doc?.directory?.digest = String(repeating: "a", count: 64)
        }
        let keptLost = try await refused(request, "unavailable", type: prepare) && Data(contentsOf: settings) == unkeyed
        try AssistantRegistry.withLock(.live) { (doc: inout AssistantRegistry.Document?) -> Void in doc = installed }
        check("LD60 a key that somebody has seen and that is lost is never replaced", try keptLost && keyless())

        let keyWrites = KeychainHelper._testWriteCount
        let made = try await exchange(request, prepare + "_result")
        let list = try ComputerDirectory(json: field(made, "directory"))
        let keyed = try Data(contentsOf: settings)
        var saved = try ProviderAccounts.decode(keyed)
        guard let secret = saved.removeValue(forKey: keyField) else { throw EnrollmentWait.runtime }
        let unkeyedStore = try ProviderAccounts.decode(unkeyed)
        let writes = KeychainHelper._testWriteCount
        let repeated = try await exchange(request, prepare + "_result")
        check("LD05 the list for a deletion makes the first key once and changes nothing else",
              try saved == unkeyedStore && writes == keyWrites + 1 && KeychainHelper._testWriteCount == writes &&
              ComputerDirectory(json: field(repeated, "directory")) == list && Data(contentsOf: settings) == keyed &&
              MachineDirectory().status() == roster && registry()?.records == installed.records)
        let expectedComputer = try LinkSecretKey(hex: secret).publicKey
        let owner = try DirectoryObservations.Owner(manager)
        let first = try await exchange(request, prepare + "_result")
        let view = try ComputerDirectory(json: field(first, "directory"))
        guard let primary = view.entries.first?.identity else { throw EnrollmentWait.owner }
        check("LD06 fresh full directory without a picker or private values",
              try view == owner.prepare().read() && view.entries.count == 8 && view.reason == .full &&
              view.entries.contains { $0.identity == target && $0.name == name } &&
              view.computer == expectedComputer && !view.json.encoded().contains(secret) &&
              first["picker"] == nil && writer.pickerService == nil)
        let newAssistant = request.replacingOccurrences(of: prepare, with: "assistant_create_prepare")
        check("LD07 create retains its full roster refusal", try await refused(newAssistant, "full", type: "assistant_create_prepare"))
        let stale = request.replacingOccurrences(of: #""image":\#(image)"#, with: #""image":\#(image + 1)"#)
        check("LD08 stale image", try await refused(stale, "stale", type: prepare))
        let otherInstance = String(repeating: instance.first == "a" ? "b" : "a", count: 32)
        check("LD09 different instance", try await refused(request.replacingOccurrences(of: instance, with: otherInstance),
                                                           "stale", type: prepare))
        check("LD10 duplicate field rejected from original line",
              try await refused(#"{"type":"assistant_delete_prepare","image":1,\#(base)}"#, "invalid", type: prepare))
        check("LD11 foreign computer", try await refused(guessed, "stale"))

        func operation(_ id: String, _ confirmed: String, row: AssistantIdentity? = nil,
                       revision: Int64? = nil) throws -> AssistantOperation {
            try AssistantOperation(operationID: id, computer: view.computer, target: row ?? target,
                                   revision: revision ?? view.revision, action: .delete(confirmedName: confirmed))
        }
        @MainActor func result(_ op: AssistantOperation, ref: String = "one") async throws -> AssistantOperationResult {
            let reply = try await exchange(line(Data(op.json.encoded().utf8), ref: ref), submit + "_result")
            let value = try AssistantOperationResult(json: field(reply, "result", ref: ref))
            guard value.matches(op) else { throw EnrollmentWait.runtime }
            return value
        }
        let op = try operation("remove", name)
        let body = op.json.encoded()
        let bytes = Data(body.utf8)
        let valid = line(bytes)
        let extra = String(valid.dropLast()) + #","authenticated":true}"#
        check("LD12 authentication flag cannot authorize", try await refused(extra, "invalid"))
        let surplus = String(body.dropLast()) + #","force":true}"#
        check("LD13 extra body field", try await refused(line(Data(surplus.utf8)), "invalid"))
        let duplicate = String(body.dropLast()) + #","action":"delete"}"#
        check("LD14 duplicate body field", try await refused(line(Data(duplicate.utf8)), "invalid"))
        check("LD15 noncompact body", try await refused(line(bytes + Data([32])), "invalid"))
        check("LD16 oversized body", try await refused(line(Data(repeating: 65, count: 4_097)), "invalid"))
        check("LD17 bad base64", try await refused(valid.replacingOccurrences(of: #""operation":""#,
                                                                             with: #""operation":"!"#), "invalid"))
        let main = body.replacingOccurrences(of: target.json.encoded(), with: primary.json.encoded())
        check("LD18 default cannot be deleted", try await refused(line(Data(main.utf8)), "invalid"))
        let edit = try AssistantOperation(operationID: "edit", computer: view.computer, target: target,
                                          revision: view.revision, action: .edit(name: "New", character: nil))
        check("LD19 edit is not a delete", try await refused(line(Data(edit.json.encoded().utf8)), "invalid"))
        let privateID = try operation("sk-fixture", name)
        check("LD20 credential-like operation id is withheld", try await refused(line(Data(privateID.json.encoded().utf8)), "unavailable"))
        guard let token = writer.gate.acquireIfIdle() else { throw EnrollmentWait.owner }
        let busy = try await refused(valid, "busy")
        writer.gate.release(token)
        check("LD21 writer exclusion before journal admission", busy &&
              !FileManager.default.fileExists(atPath: AssistantRegistry.Paths.live.machine.appendingPathComponent("assistant-operations").path))
        check("LD22 obsolete revision", try await result(operation("old", name, revision: view.revision - 1)).code == .stale)
        check("LD23 wrong name", try await result(operation("name", "Other")).code == .stale)
        check("LD24 changed spacing", try await result(operation("spaces", "Café Work")).code == .stale)
        check("LD25 different UTF-8 spelling", try await result(operation("unicode", "Cafe\u{301}  Work")).code == .stale)
        let moved = try AssistantIdentity(id: child.id, generation: primary.generation, key: nil)
        let wrongKey = try AssistantIdentity(id: child.id, generation: child.generation, key: foreign)
        check("LD26 wrong generation", try await result(operation("generation", name, row: moved)).code == .stale)
        check("LD27 wrong extra key", try await result(operation("key", name, row: wrongKey)).code == .stale)
        let childSettings = config.appendingPathComponent("secrets.json")
        let original = try Data(contentsOf: childSettings)
        let peer = AssistantProfile.extraConfigRoot("health").appendingPathComponent("secrets.json")
        let sibling = try Data(contentsOf: peer)
        check("LD28 all refusals leave the original roster and file", try MachineDirectory().status() == roster &&
              Data(contentsOf: keep) == content && Data(contentsOf: settings) == keyed)

        // A held scratch lock without a member or PID cannot select a
        // process. The real stop path must refuse and undo the reservation.
        let blocked = try operation("blocked", name)
        let failed: AssistantOperationResult
        do {
            let lock = try PhonePrivateFile.lock(data.appendingPathComponent("instance.lock"), exclusive: true, create: true)
            defer { lock.release() }
            guard UnleasedInstances.probe(data) == .held else { throw EnrollmentWait.owner }
            failed = try await result(blocked)
        }
        check("LD29 failed stop keeps private roots and active membership",
              try failed.code == .stopFailed && registry()?.record(child.id) == installed.record(child.id) &&
              MachineDirectory().status() == roster && Data(contentsOf: childSettings) == original && Data(contentsOf: keep) == content)
        check("LD30 stop failure remains final after release", try await result(blocked) == failed)
        guard try AssistantLifecycle.users(in: leases).isEmpty, UnleasedInstances.probe(data) == .free,
              registry()?.record(child.id) == installed.record(child.id) else { throw EnrollmentWait.owner }
        let expected = try AssistantOperationResult(for: op, code: .applied, revision: view.revision + 1)
        check("LD31 delete returns the committed operation and revision", try await result(op) == expected)
        let after = try owner.prepare().read()
        check("LD32 only target private roots and membership are gone",
              after.entries.map(\.identity) == view.entries.map(\.identity).filter { $0 != target } &&
              after.revision == view.revision + 1 && registry()?.record(child.id) == nil &&
              !FileManager.default.fileExists(atPath: config.path) && !FileManager.default.fileExists(atPath: data.path))
        check("LD33 files, main and sibling preserved", try Data(contentsOf: keep) == content &&
              Data(contentsOf: settings) == keyed && Data(contentsOf: peer) == sibling &&
              registry()?.records == installed.records.filter { $0.name != child.id })
        check("LD34 reconnect after removal recovers the original receipt", try await result(op, ref: "retry") == expected)
        let changed = try operation(op.operationID, "Other")
        check("LD35 changed body conflicts without a second effect",
              try await result(changed).code == .conflict && owner.prepare().read() == after)

        // Even a fresh profile with the same id and spelling is distinct.
        let newHome = home.deletingLastPathComponent().appendingPathComponent("replacement")
        guard try PhonePrivateFile.info(newHome) == nil else { throw EnrollmentWait.owner }
        try await AssistantControl.create(.init(profile: child.id, displayName: name, homeFolder: newHome), autostart: false)
        let replacement = try owner.prepare().read()
        guard let newRow = replacement.entries.first(where: { $0.identity.id == child.id }),
              newRow.identity.generation != child.generation else { throw EnrollmentWait.membership }
        check("LD36 original success replays across id reuse", try await result(op) == expected)
        let obsolete = try operation("obsolete", name, revision: replacement.revision)
        check("LD37 fresh revision cannot retarget the replacement",
              try await result(obsolete).code == .stale && owner.prepare().read() == replacement &&
              Data(contentsOf: keep) == content && AssistantProfile.readMetadata(child.id)?.homeFolder == newHome.path)
        let ping = try await exchange(#"{"type":"ping","ref":"legacy"}"#, "pong")
        check("LD38 ordinary chat ping still works", ping["ref"] as? String == "legacy")
        check("LD39 no phone or settings changes",
              try manager.phoneLink == nil && manager.channels[.phone] == nil && !PhoneExperiment.isEnabled() &&
              PhoneLinkService.productionLinksMade == 0 && Data(contentsOf: PhoneGrantEpoch.url) == epoch &&
              Data(contentsOf: settings) == keyed && KeychainHelper._testWriteCount == writes &&
              PhonePhysicalStore.linkFiles.allSatisfy {
                  !FileManager.default.fileExists(atPath: StoragePaths.dataRoot.appendingPathComponent($0).path)
              })
        check("LD40 work drained without a provider request",
              !contacted.value && NoticeHTTPTransport.requestsStartedForTesting == 0 && !writer.gate.isHeld &&
              writer.gate.queued == 0 && !manager.enrollmentPending && manager.mainIdentityRequest == nil &&
              manager.assistantsMenuOperations == 0 && !AssistantControl.supervisorRunning(.live))
        let badRef = try await exchange(line(bytes, ref: "bad ref"), submit + "_result")
        check("LD41 invalid correlation is never echoed", badRef.count == 3 && badRef["ref"] == nil &&
              badRef["ok"] as? Bool == false && badRef["error"] as? String == "invalid")
        var oldHost = launch
        oldHost.features.remove("runner_v1")
        HostContext.setForTesting(oldHost)
        check("LD42 reconnect needs live host admission even for a receipt", try await refused(valid, "unavailable"))
        HostContext.setForTesting(launch)
        let unsafe = try operation("unsafe", "Work sk-fixture")
        check("LD43 credential-like name component rejected before stale lookup",
              try await refused(line(Data(unsafe.json.encoded().utf8)), "unavailable"))
        let secrets = [KeychainHelper.serperApiKeyKey: name]
        check("LD44 public roster screen refuses a stored secret in a name",
              (try? HostLocalChange.screen(replacement, store: secrets)) == nil)

        // Edits share the connection, journal and receipts. Deleting one
        // assistant frees a character for them.
        guard let spare = replacement.entries.first(where: { $0.identity.id == "probe" }),
              let taken = replacement.entries.first(where: { $0.identity.id == "health" }),
              let coder = replacement.entries.first(where: { $0.identity.id == "coder" }),
              try await result(operation("spare", "probe", row: spare.identity, revision: replacement.revision)).code == .applied
        else { throw EnrollmentWait.membership }
        func change(_ id: String, _ row: AssistantIdentity, _ name: String?, _ character: AssistantCharacter? = nil,
                    revision: Int64? = nil) throws -> AssistantOperation {
            try AssistantOperation(operationID: id, computer: view.computer, target: row,
                                   revision: revision ?? owner.prepare().read().revision,
                                   action: .edit(name: name, character: character))
        }
        func editLine(_ op: AssistantOperation) -> String {
            line(Data(op.json.encoded().utf8)).replacingOccurrences(of: submit, with: "assistant_edit")
        }
        @MainActor func edited(_ op: AssistantOperation) async throws -> AssistantOperationResult {
            let value = try AssistantOperationResult(json: field(await exchange(editLine(op), "assistant_edit_result"), "result"))
            guard value.matches(op) else { throw EnrollmentWait.runtime }
            return value
        }
        check("LD45 a delete body cannot pass as an edit",
              try await refused(editLine(operation("mixed", "health", row: taken.identity)), "invalid", type: "assistant_edit"))
        let both = try change("both", coder.identity, "Café", spare.character)
        let listed = try owner.prepare().read()
        let done = try await edited(both)
        let named = try owner.prepare().read()
        check("LD46 an assistant that is off takes a new name and character in one revision",
              done.code == .applied && done.revision == listed.revision + 1 && named.revision == listed.revision + 1 &&
              named.entries.first { $0.identity == coder.identity }.map { $0.name == "Café" && $0.character == spare.character } == true &&
              self.secrets("coder")[KeychainHelper.assistantNameKey] as? String == "Café")
        check("LD47 the same request again gives the same answer and changes nothing",
              try await edited(both) == done && owner.prepare().read() == named)
        let sameName = try await edited(change("name-taken", coder.identity, "HEALTH"))
        let sameCharacter = try await edited(change("character-taken", coder.identity, nil, taken.character))
        let late = try await edited(change("old-list", coder.identity, "Late", revision: listed.revision))
        check("LD48 a taken name or character and an old list are refused with their reason",
              try sameName.code == .nameTaken && sameCharacter.code == .characterTaken && late.code == .stale &&
              owner.prepare().read() == named)
        let own = try await edited(change("first", primary, "Nina", coder.character))
        let renamed = try owner.prepare().read()
        check("LD49 the first assistant can be edited too", own.code == .applied &&
              renamed.entries[0].identity == primary && renamed.entries[0].name == "Nina" &&
              renamed.entries[0].character == coder.character &&
              KeychainHelper.load(key: KeychainHelper.assistantNameKey) == "Nina")
        check("LD50 edits start no assistant and leave the others alone", !AssistantControl.supervisorRunning(.live) &&
              renamed.entries.first { $0.identity == taken.identity } == taken)

        // A deletion that has begun, and a lock that lets it neither go on
        // nor back for longer than an answer may take.
        let begun = try operation("begun", "health", row: taken.identity, revision: renamed.revision)
        guard let row = registry()?.record("health"),
              let half = HostLocalChange(Data(begun.json.encoded().utf8), editing: false) else { throw EnrollmentWait.membership }
        let source = try owner.prepare()
        let scope = PickerService.Scope(computer: view.computer, target: primary)
        let binding = HostPickerRead.Binding(installationID: "fixture", callerID: "fixture", scope: scope)
        let caller = AssistantLifecycle.Caller.local(installation: "fixture", caller: "fixture")
        func standing() -> AssistantLifecycle.Standing {
            AssistantLifecycle.Journal.standing(begun, caller: caller, computer: view.computer)
        }
        var identityLock: ProfileFileLock?
        var service = source.lifecycle()
        service.stop = { _, _ in
            identityLock = try MachineDirectory.identityLock(.live)
            throw AssistantLifecycle.Refusal(.stopFailed)
        }
        let told = try? await half.submit(service, source, owner: owner, binding: binding) { true }
        check("LD51 a deletion that has begun is never told as refused", identityLock != nil && told == nil &&
              standing() == .open && registry()?.record("health")?.state == "removing")
        identityLock?.release()
        manager.settleAssistantChanges()
        for _ in 0..<150 where standing() == .open || manager.assistantsMenuOperations > 0 {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        check("LD52 it is undone without another request", try standing() == .closed(.failed) &&
              registry()?.record("health") == row && owner.prepare().read() == renamed && Data(contentsOf: peer) == sibling)

        // Nothing waits between the two moves.
        let machine = AssistantRegistry.Paths.live.machine, aside = machine.appendingPathExtension("aside")
        let plain = try? AssistantLifecycle.Journal.forReading()
        try FileManager.default.moveItem(at: machine, to: aside)
        try FileManager.default.createSymbolicLink(at: machine, withDestinationURL: aside)
        let linked = try? AssistantLifecycle.Journal.forReading()
        try FileManager.default.removeItem(at: machine)
        try FileManager.default.moveItem(at: aside, to: machine)
        check("LD61 the notes about changes are not read through a link in Briglia's data folder", plain != nil && linked == nil)

        // The same over the real connection. A deletion that has begun
        // stands still while somebody else has the runner's list, for less
        // than the second it waits there.
        let runner = try ExtrasRunner.directory(.live)
        try ExtrasRunner.edit(runner, initialize: true) { _ in }
        @MainActor func answer(_ op: AssistantOperation, halfway: () throws -> Void) async throws -> String? {
            let body = line(Data(op.json.encoded().utf8))
            let writing = try ExtrasRunner.lockWorkers(runner, wait: 2)
            defer { writing.release() }
            let sent = Task { @MainActor in
                let reply = try await exchange(body, submit + "_result")
                return reply["ok"] as? Bool == false ? reply["error"] as? String : nil
            }
            for _ in 0..<1_000 where registry()?.record(op.target.id)?.state != "removing" {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            guard registry()?.record(op.target.id)?.state == "removing" else { throw EnrollmentWait.runtime }
            try halfway()
            writing.release()
            return try await sent.value
        }
        @MainActor func rested() async throws -> Bool {
            for _ in 0..<150 where manager.assistantsMenuOperations > 0 || manager.assistantsSettleTries != nil {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            return manager.assistantsMenuOperations == 0 && manager.assistantsSettleTries == nil
        }
        guard try await rested() else { throw EnrollmentWait.runtime }
        let again = try operation("begun-2", "health", row: taken.identity, revision: owner.prepare().read().revision)
        var held: ProfileFileLock?
        let stuck = try await answer(again) { held = try MachineDirectory.identityLock(.live) }
        let state = registry()?.record("health")?.state
        held?.release()
        for _ in 0..<150 where registry()?.record("health")?.state != "active" {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        check("LD53 the app is told that a stuck deletion is not confirmed, and it is undone without another request",
              try stuck == "unavailable" && state == "removing" && registry()?.record("health") == row &&
              owner.prepare().read() == renamed)
        guard try await rested() else { throw EnrollmentWait.runtime }
        check("LD54 the same request again hears that nothing was deleted", try await result(again).code == .failed)

        // Something else begins before the answer is on its way.
        guard let last = renamed.entries.first(where: { $0.identity.id == "w1" }) else { throw EnrollmentWait.membership }
        let removal = try operation("late", last.name, row: last.identity, revision: owner.prepare().read().revision)
        let unsure = try await answer(removal) { manager.managedBotCreationTask = Task {} }
        manager.managedBotCreationTask = nil
        check("LD55 a deletion that is done is not told as refused", unsure == "unavailable" && registry()?.record("w1") == nil)
        check("LD56 the same request again hears that it is done", try await result(removal).code == .applied)
    }
}
#endif
