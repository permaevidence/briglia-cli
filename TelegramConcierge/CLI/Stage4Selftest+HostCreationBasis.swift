import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    // Direct-only, fresh installation. Check the physical roots before
    // installing synthetic settings or taking ownership of the writer.
    private func freshCreationBasisHome() throws -> Bool {
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let paths = AssistantRegistry.Paths.live
        let configs = AssistantProfile.extraConfigRoot("probe").deletingLastPathComponent()
        let data = AssistantProfile.extraDataRoot("probe").deletingLastPathComponent()
        let unused = [HostStoredState.settingsFile, SettingsPendingStore.url, paths.firstAssistant,
                      paths.machine.appendingPathComponent("assistant-operations"), ReplacementEpoch.url, configs, data]
        guard only == "host-creation-basis", adaCLIVersion.hasSuffix("-dev"),
              process.processName == Stage4Selftest.linkName, root.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix),
              env["HOME"] == home, env["CFFIXED_USER_HOME"] == home,
              env["XDG_CONFIG_HOME"] == home + "/.config", env["XDG_DATA_HOME"] == home + "/.local/share",
              env["TMPDIR"] == root.path + "/tmp/", env[LandingZone.testRootKey] == root.path + "/landing",
              LandingZone.root.resolvingSymlinksInPath().path == root.path + "/landing/default",
              StoragePaths.configRoot.path == home + "/.config/briglia",
              StoragePaths.dataRoot.path == home + "/.local/share/briglia",
              (unused + [paths.root, paths.machine]).allSatisfy({
                  $0.resolvingSymlinksInPath().path.hasPrefix(home + "/")
              }), AssistantProfile.isDefault, !InstanceLease.isHeldInThisProcess,
              MemberEntry.current == nil, !AssistantRegistry.exists(), SettingsClient.inProcessWriter == nil,
              AssistantControl.startOverride != nil else { return false }
        for url in unused {
            guard try PhonePrivateFile.info(url) == nil else { return false }
        }
        return true
    }

    private func exerciseCreationBasis() async throws {
        typealias Draft = PickerService.CreationDraft
        typealias Op = AssistantOperation
        typealias Reply = Result<Data, HostAssistantCreation.Failure>
        let fresh = (try? freshCreationBasisHome()) == true
        check("CB01 fresh private development home", fresh)
        guard fresh else { throw EnrollmentWait.owner }
        unsetenv(AssistantProfile.experimentalKey)
        HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
        defer {
            HostContext.setForTesting(nil)
            setenv(AssistantProfile.experimentalKey, "1", 1)
        }
        guard !CoordinationMode.active, SoloPublication.enter() else { throw EnrollmentWait.owner }
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { if lease.held { lease.release() } }
        let manager = ConversationManager()
        manager.isPolling = true
        manager.runMode = .full
        manager.startupRecoveryDone = true
        manager.activateUpgradeWorker(lease, kind: "daemon")
        let writer = manager.settingsWriter
        SettingsClient.inProcessWriter = writer
        defer {
            ProfileProvisioning.activateFaultForTesting = nil
            AssistantControl.afterProvisionalForTesting = nil
            writer.pickerService = nil
            SettingsClient.inProcessWriter = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }

        let owner = try DirectoryObservations.Owner(manager)
        let original = "lab/original", proposed = "lab/proposed"
        var pins = OpenRouterPinMap.Map.fresh(iid: "lab")
        pins.models[original] = .init(hosts: ["lab", "together"], by: .user, at: "2026-01-01")
        try KeychainHelper.saveBatch([
            KeychainHelper.openRouterApiKeyKey: "fixture-router", KeychainHelper.openRouterModelKey: original,
            KeychainHelper.openRouterReasoningEffortKey: "medium", OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(pins),
            ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: "gpt-6.2-sol",
            ProviderProfiles.openaiEffortKey: "low", ProviderAccounts.backendMigrated: "1"
        ])
        try ProviderProfiles.activate(.openrouter)
        let settings = HostStoredState.settingsFile
        let before = try Data(contentsOf: settings)
        // Keep identity independent of the settings file's inode so the
        // ordinary directory stamp cannot mask a missing AI digest check.
        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let directory = MachineDirectory(readMain: { .value(computer) })
        _ = try directory.prepare()
        let input = MachineDirectory.Inputs(computer: computer, name: "Desk", creation: .available)
        let solo = try directory.build(input)
        let scope = PickerService.Scope(computer: computer, target: solo.entries[0].identity)
        let binding = HostPickerRead.Binding(installationID: "scratch", callerID: "starter", scope: scope)
        let grant = HostPickerRead.Grant(binding: binding, features: ["computer_v1", "picker_v2"])
        let listings = LockedCounter(), publications = LockedCounter()
        let picker = PickerService(current: { scope }, authorized: { $0 == scope && $1 == .app }, fetch: { model, _ in
            listings.increment()
            return model == proposed ? HostContractPickerV2.endpoints(["lab"]) : nil
        }, pairingValid: { _ in false })
        writer.pickerService = picker
        let homes = UpgradeService.installDir.appendingPathComponent("landing")
        var service = AssistantLifecycle(directory: directory, inputs: { _ in input })
        service.home = { homes.appendingPathComponent($0) }
        service.reconcile = { publications.increment() }
        service.removal.disableUnit = { _ in }
        service.removal.removePreferences = { _ in }

        let access = PickerService.Access(scope: scope, authority: .app)
        let main = try PickerSelection(provider: "openrouter", model: original, effort: .medium, host: .remembered)
        let other = try PickerSelection(provider: "openrouter", model: proposed, effort: .xhigh, host: .company("lab"))
        @MainActor func shown() throws -> Draft { Draft(context: try picker.snapshot(access).context, main: main) }
        func operation(_ id: String, _ revision: Int64, _ character: AssistantCharacter = .ginger,
                       choice: Op.Choice? = nil) throws -> Op {
            try Op(operationID: id, computer: computer, target: scope.target, revision: revision,
                   action: .create(name: id, character: character, choice: choice))
        }
        @MainActor func submit(_ op: Op, _ draft: Draft?, loseSecond: Bool = false) async -> Reply {
            let endpoint = HostAssistantCreation(owner: owner, lifecycle: service, writer: writer, currentGrant: {
                loseSecond && publications.value == 2 ? nil : grant
            })
            let bytes = Data(op.json.encoded().utf8)
            guard let draft else { return await endpoint.handle(bytes, captured: binding) }
            return await endpoint.handleBound(bytes, captured: binding, draft: draft)
        }
        @MainActor func result(_ op: Op, _ draft: Draft?) async throws -> AssistantOperationResult {
            let bytes = try await submit(op, draft).get()
            let reply = try AssistantOperationResult(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 4_096))
            guard reply.matches(op) else { throw EnrollmentWait.membership }
            return reply
        }
        func child(_ id: String) throws -> PickerService.Store {
            try ProviderAccounts.read(AssistantProfile.extraConfigRoot(id))
        }
        func childRoots() throws -> [[String]] {
            try [AssistantProfile.extraConfigRoot("probe"), AssistantProfile.extraDataRoot("probe")].map {
                try FileManager.default.contentsOfDirectory(atPath: $0.deletingLastPathComponent().path).sorted()
            }
        }
        let first = try shown()
        let moved = try AssistantIdentity(id: "default", generation: "next", key: computer)
        let foreign = try PickerBasis(computer: computer, target: moved, basis: first.context.basis)
        let prior = try PickerBasis(computer: computer, target: scope.target, basis: String(repeating: "a", count: 64))
        let stale = Draft(context: prior, main: main)
        let wrongHost = Draft(context: first.context, main: try .init(provider: "openrouter", model: original,
                                                                    effort: .medium, host: .automatic))
        let wrongEffort = Draft(context: first.context, main: try .init(provider: "openrouter", model: original,
                                                                      effort: .high, host: .remembered))
        let wrongModel = Draft(context: first.context, main: try .init(provider: "openrouter", model: "lab/Original",
                                                                     effort: .medium, host: .remembered))
        let inactive = Draft(context: first.context, main: try .init(provider: "openai", model: "gpt-6.2-sol", effort: .low))
        let choice = try Op.Choice(basis: first.context.basis, selection: other)
        let revision = solo.revision
        check("CB02 different draft generation denied despite matching digest",
              await submit(try operation("Scope", revision), Draft(context: foreign, main: main)) == .failure(.denied))
        check("CB03 stale picker basis", try await result(operation("Basis", revision), stale).code == .stale)
        check("CB04 inactive provider", try await result(operation("Provider", revision), inactive).code == .stale)
        check("CB05 exact model spelling", try await result(operation("Model", revision), wrongModel).code == .stale)
        check("CB06 wrong effective effort", try await result(operation("Effort", revision), wrongEffort).code == .stale)
        check("CB07 wrong model host", try await result(operation("Host", revision), wrongHost).code == .stale)
        check("CB08 current explicit choice conflicts with displayed basis",
              try await result(operation("Conflict", revision, choice: choice), stale).code == .stale)
        check("CB09 explicit choice still checks displayed main",
              try await result(operation("Mismatch", revision, choice: choice), wrongHost).code == .stale)
        check("CB10 refusals leave solo settings and roster untouched without listings",
              !AssistantRegistry.exists() && (try? directory.build(input)) == solo && listings.value == 0 &&
              publications.value == 0 && (try? Data(contentsOf: settings)) == before)

        let one = try await result(operation("First", revision), first)
        let added = try directory.build(input)
        guard one.code == .applied, let last = added.entries.last else { throw EnrollmentWait.membership }
        let inherited = try child(one.target.id)
        check("CB11 first inheritance crosses into shared accounts with exact AI",
              added.entries.count == 2 && last.identity == one.target && added.revision == revision + 1 &&
              inherited[ProviderProfiles.activeProfileKey] == "openrouter" &&
              inherited[KeychainHelper.openRouterModelKey] == original &&
              inherited[KeychainHelper.openRouterReasoningEffortKey] == "medium" &&
              OpenRouterPinMap.effectivePin(inherited, model: original) == ["lab", "together"] &&
              inherited[ProviderAccounts.bindingKey] != nil && inherited[KeychainHelper.openRouterApiKeyKey] == nil &&
              inherited[ProviderProfiles.openaiApiKeyKey] == nil && publications.value == 1)
        let next = try shown()
        let second = try operation("Second", added.revision, .tofu)
        let lost = await submit(second, next, loseSecond: true)
        let pair = try directory.build(input)
        guard let sibling = pair.entries.last else { throw EnrollmentWait.membership }
        var expected = inherited
        expected[KeychainHelper.assistantNameKey] = "Second"
        check("CB12 subsequent inheritance commits once before delivery loses authority",
              lost == .failure(.denied) && pair.entries.count == 3 && publications.value == 2 &&
              (try? child(sibling.identity.id)) == expected && listings.value == 0)
        let explicit = try operation("Chosen", pair.revision, .domino,
                                     choice: .init(basis: next.context.basis, selection: other))
        let chosen = try await result(explicit, next)
        guard chosen.code == .applied else { throw EnrollmentWait.membership }
        let selected = try child(chosen.target.id)
        let roster = try directory.build(input)
        check("CB13 explicit selection uses a listing and preserves the original model pins",
              listings.value == 1 && publications.value == 3 && selected[ProviderProfiles.activeProfileKey] == "openrouter" &&
              selected[KeychainHelper.openRouterModelKey] == proposed &&
              selected[KeychainHelper.openRouterReasoningEffortKey] == "xhigh" &&
              OpenRouterPinMap.effectivePin(selected, model: proposed) == ["lab"] &&
              OpenRouterPinMap.effectivePin(selected, model: original) == ["lab", "together"])
        check("CB14 creations leave main bytes unchanged", (try? Data(contentsOf: settings)) == before)

        let marker = SettingsWriter.attemptMarkerKey("ai")
        let ordinaryDigest = SettingsDigest.ofStore(try KeychainHelper.strictSnapshot())
        let roots = try childRoots()
        let late = try operation("Late", roster.revision, .hugo)
        let reached = S4Flag()
        ProfileProvisioning.activateFaultForTesting = {
            try KeychainHelper.save(key: marker, value: "later")
            reached.set(true)
        }
        let refused = try await result(late, next)
        ProfileProvisioning.activateFaultForTesting = nil
        let refreshed = try shown()
        check("CB15 attempt marker alone prevents final publication",
              reached.value && refused.code == .stale && refreshed.context != next.context &&
              (try? SettingsDigest.ofStore(KeychainHelper.strictSnapshot())) == ordinaryDigest &&
              (try? directory.build(input)) == roster && (try? childRoots()) == roots && publications.value == 3)
        AssistantControl.afterProvisionalForTesting = { _ in
            try KeychainHelper.save(key: KeychainHelper.openRouterModelKey, value: proposed)
        }
        let changed = try await result(operation("During", roster.revision, .hugo), refreshed)
        AssistantControl.afterProvisionalForTesting = nil
        check("CB16 changed model during provisioning rolls back",
              changed.code == .stale && (try? directory.build(input)) == roster && (try? childRoots()) == roots &&
              (try? KeychainHelper.strictSnapshot()[KeychainHelper.openRouterModelKey]) == proposed)
        check("CB17 display predating the model change cannot inherit the replacement",
              try await result(operation("After", roster.revision, .hugo), refreshed).code == .stale)
        let replay = try await result(second, next)
        check("CB18 same ID reconciles the lost reply after main changed without another creation",
              replay.code == .applied && replay.target == sibling.identity && replay.revision == pair.revision &&
              (try? directory.build(input)) == roster && publications.value == 3 && listings.value == 1)
        check("CB19 changed body still conflicts",
              try await result(operation("Second", added.revision, .hugo), next).code == .conflict)
        let legacy = try await result(operation("Legacy", roster.revision, .hugo), nil)
        check("CB20 unbound inheritance still takes the current main model",
              legacy.code == .applied && (try? child(legacy.target.id)[KeychainHelper.openRouterModelKey]) == proposed)
        check("CB21 siblings and picker work untouched",
              (try? child(one.target.id)) == inherited && (try? child(sibling.identity.id)) == expected &&
              (try? child(chosen.target.id)) == selected && (try? SettingsPendingStore.read().isEmpty) == true)
    }

    func hostCreationBasisSection() async {
        let completed: Bool
        do {
            try await exerciseCreationBasis()
            completed = true
        } catch { completed = false }
        check("CB22 completed without starts or sends", completed && startedProfiles.isEmpty && api.sent.isEmpty)
    }
}
