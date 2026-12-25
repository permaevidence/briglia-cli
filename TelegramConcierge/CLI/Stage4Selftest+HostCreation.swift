import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

@MainActor
private struct HostCreationFixture {
    typealias Reply = Result<Data, HostAssistantCreation.Failure>
    let owner: DirectoryObservations.Owner
    let source: DirectoryObservations
    let writer: SettingsWriter
    let lifecycle: AssistantLifecycle
    let grant: HostPickerRead.Grant
    var binding: HostPickerRead.Binding { grant.binding }
    let picker: PickerService
    let listings: LockedCounter
    let publications: LockedCounter

    func handler(_ service: AssistantLifecycle? = nil,
                 resolve: HostAssistantCreation.CurrentGrant? = nil) -> HostAssistantCreation {
        HostAssistantCreation(owner: owner, lifecycle: service ?? lifecycle, writer: writer,
                              currentGrant: resolve ?? { [grant] in grant })
    }

    func submit(_ op: AssistantOperation, via endpoint: HostAssistantCreation? = nil) async -> Reply {
        await (endpoint ?? handler()).handle(Data(op.json.encoded().utf8), captured: binding)
    }

    func operation(_ id: String, _ revision: Int64, name: String = "Other", character: AssistantCharacter = .tofu,
                   choice: AssistantOperation.Choice? = nil) throws -> AssistantOperation {
        try AssistantOperation(operationID: id, computer: binding.scope.computer, target: binding.scope.target,
                               revision: revision, action: .create(name: name, character: character, choice: choice))
    }

    func decoded(_ response: Reply, for op: AssistantOperation) -> AssistantOperationResult? {
        guard case .success(let bytes) = response, bytes.count <= 4_096,
              let value = try? LinkJSON.parse(bytes: Array(bytes), maximumBytes: 4_096),
              let result = try? AssistantOperationResult(json: value), result.matches(op),
              Data(result.json.encoded().utf8) == bytes else { return nil }
        return result
    }
}

extension Stage4Harness {
    // The full suite re-execs this section with its own never-multi home.
    // Refuse a reused home before installing any synthetic settings.
    private func freshHostCreationHome() throws -> Bool {
        let process = ProcessInfo.processInfo
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let env = process.environment
        let paths = AssistantRegistry.Paths.live
        guard adaCLIVersion.hasSuffix("-dev"), process.processName == Stage4Selftest.linkName,
              root.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix), AssistantProfile.isDefault,
              env["HOME"] == home, env["CFFIXED_USER_HOME"] == home,
              env["XDG_CONFIG_HOME"] == home + "/.config", env["XDG_DATA_HOME"] == home + "/.local/share",
              env["TMPDIR"] == root.path + "/tmp/", env[LandingZone.testRootKey] == root.path + "/landing",
              LandingZone.root.resolvingSymlinksInPath().path == root.path + "/landing/default",
              StoragePaths.configRoot.path == home + "/.config/briglia",
              StoragePaths.dataRoot.path == home + "/.local/share/briglia",
              [paths.root, paths.machine, HostStoredState.settingsFile, SettingsPendingStore.url,
               AssistantProfile.extraConfigRoot("probe"), AssistantProfile.extraDataRoot("probe")].allSatisfy({
                  $0.resolvingSymlinksInPath().path.hasPrefix(home + "/")
              }), !InstanceLease.isHeldInThisProcess, MemberEntry.current == nil, !AssistantRegistry.exists(),
              SettingsClient.inProcessWriter == nil, AssistantControl.startOverride != nil else { return false }
        for file in [HostStoredState.settingsFile, SettingsPendingStore.url, paths.firstAssistant,
                     paths.machine.appendingPathComponent("assistant-operations"), ReplacementEpoch.url,
                     AssistantProfile.extraConfigRoot("probe").deletingLastPathComponent(),
                     AssistantProfile.extraDataRoot("probe").deletingLastPathComponent()] {
            guard try PhonePrivateFile.info(file) == nil else { return false }
        }
        return true
    }

    func hostCreationSection() async throws {
        let fresh = (try? freshHostCreationHome()) == true
        check("HC01 fresh isolated development installation", fresh)
        guard fresh else { return }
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
            writer.pickerService = nil
            SettingsClient.inProcessWriter = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }

        let owner = try DirectoryObservations.Owner(manager)
        try KeychainHelper.saveBatch([
            KeychainHelper.phoneLinkKeyKey: String(repeating: "1", count: 64),
            ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: "gpt-6.2-sol",
            ProviderProfiles.openaiEffortKey: "low", KeychainHelper.openRouterApiKeyKey: "fixture-router",
            KeychainHelper.openRouterModelKey: "lab/original", KeychainHelper.openRouterReasoningEffortKey: "medium"
        ])
        try ProviderProfiles.activate(.openai)
        let settings = HostStoredState.settingsFile
        let original = try Data(contentsOf: settings)
        let source = try owner.prepare()
        let solo = try source.read()
        guard solo.canCreate, solo.entries.count == 1, let main = solo.entries.first else { throw EnrollmentWait.owner }
        let scope = PickerService.Scope(computer: solo.computer, target: main.identity)
        let binding = HostPickerRead.Binding(installationID: "dépôt", callerID: "café", scope: scope)
        let grant = HostPickerRead.Grant(binding: binding, features: ["computer_v1", "picker_v2"])
        let listings = LockedCounter(), publications = LockedCounter()
        let picker = PickerService(current: { scope }, authorized: { $0 == scope && $1 == .app }, fetch: { model, key in
            listings.increment()
            guard model == "lab/proposed", key == "fixture-router" else { return nil }
            return HostContractPickerV2.endpoints(["lab", "together"])
        }, pairingValid: { _ in false })
        let homes = UpgradeService.installDir.appendingPathComponent("landing")
        var service = source.lifecycle()
        service.home = { homes.appendingPathComponent($0) }
        service.reconcile = { publications.increment() }
        service.removal.disableUnit = { _ in }
        service.removal.removePreferences = { _ in }
        let lab = HostCreationFixture(owner: owner, source: source, writer: writer, lifecycle: service,
                                      grant: grant, picker: picker, listings: listings, publications: publications)
        let name = "Café \"Luna\" \\ 東京"
        let first = try lab.operation("first", solo.revision, name: name, character: .ginger)
        check("HC02 no default picker on the owner", await lab.submit(first) == .failure(.unavailable))
        writer.pickerService = picker
        try await hostCreationAdmission(lab, first)
        let (added, inherited) = try await hostCreationReplay(lab, first, solo, original)
        try await hostCreationChoices(lab, added)
        try await hostCreationFinish(lab, first, added, inherited, original, manager)
    }

    private func hostCreationAdmission(_ lab: HostCreationFixture, _ first: AssistantOperation) async throws {
        let binding = lab.binding
        let text = first.json.encoded()
        let lookups = LockedCounter()
        let endpoint = lab.handler(resolve: { lookups.increment(); return nil })
        func refused(_ value: String, _ expected: HostAssistantCreation.Failure = .invalid) async -> Bool {
            let result = await endpoint.handle(Data(value.utf8), captured: binding)
            return value != text && result == .failure(expected) && lookups.value == 0
        }
        func replace(_ value: String, _ other: String) -> String {
            text.replacingOccurrences(of: value, with: other)
        }
        let version = #""v":1"#
        let generation = first.target.generation
        let key = first.computer.hex
        let other = try LinkSecretKey(hex: String(repeating: "2", count: 64)).publicKey
        let edit = try AssistantOperation(operationID: "rename", computer: first.computer, target: first.target,
                                          revision: first.revision, action: .edit(name: "New", character: nil))
        let phone = try first.request(id: "item", pairing: 1)
        check("HC03 escaped duplicate member", await refused(replace(version, version + #","\u0076":1"#)))
        check("HC04 untrusted caller field", await refused(replace(version, version + #","caller":"local""#)))
        check("HC05 unknown nested member", await refused(replace(#""id":"default""#, #""id":"default","extra":0"#)))
        check("HC06 wrong version", await refused(replace(version, #""v":2"#)))
        check("HC07 fractional number", await refused(replace(version, #""v":1.0"#)))
        check("HC08 zero revision", await refused(replace(#""revision":1"#, #""revision":0"#)))
        check("HC09 structural whitespace", await refused(replace(version, #""v": 1"#)))
        check("HC10 trailing whitespace", await refused(text + "\n"))
        check("HC11 second document", await refused(text + "{}"))
        check("HC12 valid edit", await refused(edit.json.encoded()))
        check("HC13 phone envelope", await refused(phone.encoded()))
        check("HC14 reserved name", await refused(try lab.operation("name", 1).json.encoded()
            .replacingOccurrences(of: "Other", with: "Confirm")))
        check("HC15 missing primary key", await refused(replace(#","key":"\#(key)""#, "")))
        check("HC16 different generation", await refused(replace(generation, "other"), .denied))
        check("HC17 different computer", await refused(replace(key, other.hex), .denied))
        // A single grapheme can carry many escaped combining marks. Expand
        // the hex keys too, staying inside the decoded name byte limit.
        func expand(_ value: String) -> String {
            value.utf8.map { #"\u00"# + String($0, radix: 16) }.joined()
        }
        let base = try lab.operation("limit", 1, name: "X").json.encoded()
            .replacingOccurrences(of: key, with: expand(key))
            .replacingOccurrences(of: generation, with: expand(generation))
        let padding = 4_097 - base.utf8.count
        guard padding > 0 else { throw EnrollmentWait.runtime }
        let fill = String(repeating: #"\u0301"#, count: padding / 6) + String(repeating: "a", count: padding % 6)
        let oversize = Data(base.replacingOccurrences(of: "X", with: "X" + fill).utf8)
        let decoded = try AssistantOperation(json: LinkJSON.parse(bytes: Array(oversize), maximumBytes: 4_097))
        let denied = await endpoint.handle(oversize, captured: binding)
        check("HC18 valid oversized operation refused before lookup",
              decoded.operationID == "limit" && oversize.count == 4_097 && denied == .failure(.invalid) && lookups.value == 0)

        typealias Grant = HostPickerRead.Grant
        typealias Binding = HostPickerRead.Binding
        let features = lab.grant.features
        func submit(_ grant: Grant?) async -> HostCreationFixture.Reply {
            await lab.submit(first, via: lab.handler(resolve: { grant }))
        }
        let caller = Binding(installationID: binding.installationID, callerID: "cafe\u{301}", scope: binding.scope)
        let install = Binding(installationID: "de\u{301}pôt", callerID: binding.callerID, scope: binding.scope)
        let extra = try AssistantIdentity(id: "other", generation: "extra", key: other)
        let moved = Binding(installationID: binding.installationID, callerID: binding.callerID,
                            scope: .init(computer: first.computer, target: extra))
        check("HC19 missing live grant", await submit(nil) == .failure(.denied))
        check("HC20 missing picker capability",
              await submit(Grant(binding: binding, features: ["computer_v1"])) == .failure(.unsupported))
        check("HC21 missing computer capability",
              await submit(Grant(binding: binding, features: ["picker_v2"])) == .failure(.unsupported))
        check("HC22 byte-distinct caller", await submit(Grant(binding: caller, features: features)) == .failure(.denied))
        check("HC23 byte-distinct installation", await submit(Grant(binding: install, features: features)) == .failure(.denied))
        check("HC24 switched selection", await submit(Grant(binding: moved, features: features)) == .failure(.denied))
        let failing = lab.handler(resolve: { throw SettingsPendingStore.Damaged(description: "fixture-private") })
        check("HC25 resolver diagnostic withheld", await lab.submit(first, via: failing) == .failure(.unavailable))
        let detached = lab.handler()
        lab.writer.pickerService = nil
        lab.writer.pickerService = lab.picker
        check("HC26 restored attachment cannot revive an old endpoint",
              await lab.submit(first, via: detached) == .failure(.unavailable))
        guard let token = lab.writer.gate.acquireIfIdle() else { throw EnrollmentWait.owner }
        let occupied = await lab.submit(first)
        lab.writer.gate.release(token)
        check("HC27 no submission under the settings token", occupied == .failure(.unavailable))
        let model = try PickerSelection(provider: "openai", model: "sk-synthetic", effort: .high)
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64), selection: model)
        check("HC28 stored credential as operation ID",
              await lab.submit(try lab.operation("fixture-api", 1)) == .failure(.unavailable))
        check("HC29 embedded credential in name",
              await lab.submit(try lab.operation("name", 1, name: "Team fixture-router")) == .failure(.unavailable))
        check("HC30 unsafe model before journal admission",
              await lab.submit(try lab.operation("choice", 1, choice: choice)) == .failure(.unavailable))
    }

    private func hostCreationReplay(_ lab: HostCreationFixture, _ first: AssistantOperation, _ solo: ComputerDirectory,
                                    _ original: Data) async throws -> (ComputerDirectory, PickerService.Store) {
        let settings = HostStoredState.settingsFile
        let source = lab.source
        let listings = lab.listings, publications = lab.publications
        guard case .create(let name, _, _) = first.action, let main = solo.entries.first else { throw EnrollmentWait.owner }
        let journal = AssistantRegistry.Paths.live.machine.appendingPathComponent("assistant-operations")
        check("HC31 refused inputs never reached the journal or settings",
              !FileManager.default.fileExists(atPath: journal.path) && !AssistantRegistry.exists() &&
              listings.value == 0 && publications.value == 0 && (try? Data(contentsOf: settings)) == original)

        let response = await lab.submit(first)
        let added = try source.read()
        guard let result = lab.decoded(response, for: first), result.code == .applied,
              added.entries.count == 2, let child = added.entries.last else { throw EnrollmentWait.membership }
        let expected = try AssistantOperationResult(for: first, code: .applied, resolved: child.identity,
                                                    revision: solo.revision + 1)
        check("HC32 compact correlated create returns the new unkeyed identity",
              response == .success(Data(expected.json.encoded().utf8)) && child.identity.key == nil &&
              added.revision == expected.revision && added.entries.first == main && child.character == .ginger &&
              LinkText.same(child.name, name))
        let inherited = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(child.identity.id))
        check("HC33 omitted choice inherits the active AI without copying accounts",
              inherited[ProviderProfiles.activeProfileKey] == "openai" &&
              inherited[KeychainHelper.openAICompatibleModelKey] == "gpt-6.2-sol" &&
              inherited[KeychainHelper.openAICompatibleReasoningEffortKey] == "low" &&
              inherited[ProviderAccounts.bindingKey] != nil && inherited[ProviderProfiles.openaiApiKeyKey] == nil &&
              listings.value == 0 && publications.value == 1)

        let escaped = first.json.encoded().replacingOccurrences(of: "Café", with: #"Caf\u00e9"#)
        let replay = await lab.handler().handle(Data(escaped.utf8), captured: lab.binding)
        check("HC34 same decoded body on a new submission replays without another child",
              replay == response && publications.value == 1 && (try? source.read()) == added)
        let changed = try lab.operation("first", solo.revision, name: "Changed")
        let conflict = try AssistantOperationResult(for: changed, code: .conflict)
        check("HC35 changed body conflicts with no name or diagnostics in the reply",
              await lab.submit(changed) == .success(Data(conflict.json.encoded().utf8)))
        let stale = try lab.operation("stale", solo.revision)
        check("HC36 stale revision stays a correlated lifecycle refusal",
              lab.decoded(await lab.submit(stale), for: stale)?.code == .stale)
        let taken = try lab.operation("taken", added.revision, name: name)
        check("HC37 original name conflict rules still apply",
              lab.decoded(await lab.submit(taken), for: taken)?.code == .nameTaken)
        return (added, inherited)
    }

    private func hostCreationChoices(_ lab: HostCreationFixture, _ added: ComputerDirectory) async throws {
        let grant = lab.grant
        let scope = grant.binding.scope
        let snapshot = try lab.picker.snapshot(.init(scope: scope, authority: .app))
        let selection = try PickerSelection(provider: "openrouter", model: "lab/proposed",
                                            effort: .xhigh, host: .company("lab"))
        let choice = try AssistantOperation.Choice(basis: snapshot.context.basis, selection: selection)
        let old = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64), selection: selection)
        let stale = try lab.operation("old", added.revision, choice: old)
        check("HC38 stale choice cannot fall back to inheritance",
              lab.decoded(await lab.submit(stale), for: stale)?.code == .stale && lab.listings.value == 0)

        let replacement = try AssistantIdentity(id: "default", generation: "next", key: scope.computer)
        let moved = HostPickerRead.Grant(binding: .init(installationID: grant.binding.installationID,
            callerID: grant.binding.callerID, scope: .init(computer: scope.computer, target: replacement)),
            features: grant.features)
        let calls = LockedCounter(), afterFetch = LockedCounter()
        var transient = lab.picker
        transient.fetch = { _, _ in
            await Task.yield()
            calls.increment()
            return HostContractPickerV2.endpoints(["lab"])
        }
        lab.writer.pickerService = transient
        let interrupted = lab.handler(resolve: {
            if calls.value > 0 {
                afterFetch.increment()
                if afterFetch.value == 1 { return moved }
            }
            return grant
        })
        let switched = try lab.operation("switch", added.revision, choice: choice)
        let lost = await lab.submit(switched, via: interrupted)
        check("HC39 transient generation change during listing stays denied",
              lost == .failure(.denied) && calls.value == 1 && afterFetch.value == 1)

        var cancelling = lab.picker
        cancelling.fetch = { _, _ in
            calls.increment()
            withUnsafeCurrentTask { $0?.cancel() }
            return HostContractPickerV2.endpoints(["lab"])
        }
        lab.writer.pickerService = cancelling
        let cancel = try lab.operation("cancel", added.revision, choice: choice)
        let cancelled = await Task { @MainActor in await lab.submit(cancel) }.value
        check("HC40 cancellation during listing suppresses the outcome",
              cancelled == .failure(.cancelled) && calls.value == 2)
        lab.writer.pickerService = lab.picker

        let before = LockedCounter(), withdrawn = LockedCounter()
        var early = lab.lifecycle
        early.checkpoint = { if $0 == .beforePublication { before.increment() } }
        let revoking = lab.handler(early, resolve: {
            if before.value > 0 {
                withdrawn.increment()
                if withdrawn.value == 1 { return nil }
            }
            return grant
        })
        let denied = await lab.submit(try lab.operation("withdraw", added.revision), via: revoking)
        check("HC41 grant loss at publication blocks activation even if restored",
              before.value == 1 && withdrawn.value == 1 && denied == .failure(.denied))
        check("HC42 no failed choice or revoked submission published or retried",
              (try? lab.source.read()) == added && lab.publications.value == 1 && lab.listings.value == 0)

        let explicit = try lab.operation("explicit", added.revision, name: "Research", choice: choice)
        let response = await lab.submit(explicit)
        guard let result = lab.decoded(response, for: explicit), result.code == .applied else { throw EnrollmentWait.owner }
        let selected = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(result.target.id))
        let latest = try lab.source.read()
        check("HC43 explicit choice projects the model, effort and host into the new child",
              latest.entries.count == 3 && latest.entries.last?.identity == result.target &&
              selected[ProviderProfiles.activeProfileKey] == "openrouter" &&
              selected[KeychainHelper.openRouterModelKey] == "lab/proposed" &&
              selected[KeychainHelper.openRouterReasoningEffortKey] == "xhigh" &&
              OpenRouterPinMap.effectivePin(selected, model: "lab/proposed") == ["lab"] &&
              selected[KeychainHelper.openRouterApiKeyKey] == nil)
        check("HC44 explicit replay skips selection and publication",
              await lab.submit(explicit) == response && lab.listings.value == 1 && lab.publications.value == 2)

        // current runs again outside the lifecycle after apply returns.
        // Withdraw only then, after the terminal receipt and reconciliation.
        let publications = lab.publications
        let delivery = S4Flag(), lateChecks = LockedCounter()
        lab.writer.pickerService = PickerService(current: {
            if publications.value == 3 { delivery.set(true) }
            return scope
        }, authorized: lab.picker.authorized, fetch: lab.picker.fetch, pairingValid: { _ in false })
        let late = lab.handler(resolve: {
            if delivery.value {
                lateChecks.increment()
                if lateChecks.value == 1 { return nil }
            }
            return grant
        })
        let last = try lab.operation("lost", latest.revision, name: "Study", character: .domino)
        let withheld = await lab.submit(last, via: late)
        let final = try lab.source.read()
        check("HC45 lost grant suppresses the committed reply without repeating the create",
              withheld == .failure(.denied) && lateChecks.value == 1 && publications.value == 3 &&
              final.entries.count == 4 && final.entries.last?.name == "Study")
        lab.writer.pickerService = lab.picker
        let recovered = lab.decoded(await lab.submit(last), for: last)
        check("HC46 fresh authorized replay returns the original committed identity",
              recovered?.code == .applied && recovered?.target == final.entries.last?.identity &&
              recovered?.revision == final.revision && publications.value == 3 && (try? lab.source.read()) == final)
        let writer = lab.writer, original = lab.picker
        let detached = LockedCounter()
        var replacing = original
        replacing.fetch = { _, _ in
            await MainActor.run {
                writer.pickerService = nil
                writer.pickerService = original
                detached.increment()
            }
            return HostContractPickerV2.endpoints(["lab"])
        }
        writer.pickerService = replacing
        let changed = try lab.operation("detached", final.revision, name: "Travel", character: .hugo, choice: choice)
        let refused = await lab.submit(changed)
        check("HC47 owner replacement during listing blocks provisioning",
              detached.value == 1 && refused == .failure(.unavailable) && (try? lab.source.read()) == final)
        writer.pickerService = original
    }

    private func hostCreationFinish(_ lab: HostCreationFixture, _ first: AssistantOperation,
                                    _ added: ComputerDirectory, _ inherited: PickerService.Store,
                                    _ original: Data, _ manager: ConversationManager) async throws {
        let settings = HostStoredState.settingsFile
        guard let child = added.entries.last else { throw EnrollmentWait.membership }
        check("HC48 main settings, inherited child and pending picker work are unchanged",
              (try? Data(contentsOf: settings)) == original && (try? SettingsPendingStore.read().isEmpty) == true &&
              (try? ProviderAccounts.read(AssistantProfile.extraConfigRoot(child.identity.id))) == inherited &&
              startedProfiles.isEmpty && api.sent.isEmpty)
        // A creation that has begun, and a lock that lets it neither go on
        // nor back for longer than an answer may take.
        let before = try lab.source.read()
        let begun = try lab.operation("begun", before.revision, name: "Begun", character: .hugo)
        var registryLock: ProfileFileLock?
        AssistantControl.afterProvisionalForTesting = { _ in
            guard case .acquired(let lock) = ProfileFileLock.take(AssistantRegistry.Paths.live.lock, waitSeconds: 3)
            else { throw EnrollmentWait.runtime }
            registryLock = lock
            throw AssistantLifecycle.Refusal(.busy)
        }
        let untold = await lab.submit(begun)
        AssistantControl.afterProvisionalForTesting = nil
        let half = registry()?.records.contains { $0.state == "adding" } == true
        registryLock?.release()
        check("HC48a a creation that has begun is never told as refused",
              registryLock != nil && half && untold == .failure(.unavailable))
        check("HC48b asking again undoes it and gives its end",
              lab.decoded(await lab.submit(begun), for: begun)?.code == .failed && (try? lab.source.read()) == before)
        let endpoint = lab.handler()
        manager.isPolling = false
        check("HC49 a stopped owner with a retained endpoint cannot disclose a receipt",
              await lab.submit(first, via: endpoint) == .failure(.unavailable))
    }
}
