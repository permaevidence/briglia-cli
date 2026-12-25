import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    /// A never-multi installation, real lifecycle and init child. Only the
    /// authenticated inputs and proposed-model host listings are synthetic.
    func assistantChoiceSection() async throws {
        typealias Op = AssistantOperation
        typealias Service = AssistantLifecycle
        let paths = AssistantRegistry.Paths.live
        guard [paths.root, paths.machine, StoragePaths.configRoot, StoragePaths.dataRoot,
               AssistantProfile.extraDataRoot("probe"), AssistantProfile.extraConfigRoot("probe")].allSatisfy({
            $0.path.contains(Stage4Selftest.rootPrefix)
        }), !AssistantRegistry.exists() else { throw MachineDirectory.Failure.unavailable }
        unsetenv(AssistantProfile.experimentalKey)
        defer { setenv(AssistantProfile.experimentalKey, "1", 1) }
        guard !CoordinationMode.active, SoloPublication.enter() else { throw EnrollmentWait.owner }
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { lease.release() }
        let manager = ConversationManager()
        manager.isPolling = true
        manager.runMode = .full
        manager.activateUpgradeWorker(lease, kind: "daemon")
        defer {
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
            AssistantControl.afterProvisionalForTesting = nil
            ProfileProvisioning.activateFaultForTesting = nil
        }

        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let device = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let original = "lab/original", proposed = "lab/proposed", api = "gpt-6.2-sol"
        let server = ProviderServers.Server(id: "srv-00000001", name: "Lab", baseURL: "https://example.invalid/v1",
            apiKey: "fixture-server", model: api, effort: "medium", textOnly: false, wireProtocol: "responses")
        var pins = OpenRouterPinMap.Map.fresh(iid: "lab")
        pins.models[original] = .init(hosts: ["lab", "together"], by: .user, at: "2026-01-01")
        try KeychainHelper.saveBatch([
            KeychainHelper.openRouterApiKeyKey: "fixture-router", KeychainHelper.openRouterModelKey: original,
            KeychainHelper.openRouterReasoningEffortKey: "medium", OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(pins),
            ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: api,
            ProviderProfiles.openaiEffortKey: "low", ProviderServers.listKey: ProviderServers.encode([server]),
            KeychainHelper.serperApiKeyKey: "fixture-search", KeychainHelper.openRouterToolSpendLimitDailyUSDKey: "31"
        ])
        try ProviderProfiles.activate(.openai)
        let directory = MachineDirectory(readMain: { .value(computer) })
        _ = try directory.prepare()
        let input = MachineDirectory.Inputs(computer: computer, name: "Desk", creation: .available)
        let main = try directory.build(input).entries[0].identity
        let scope = PickerService.Scope(computer: computer, target: main)
        let local = Service.Access(computer: computer, caller: .local(installation: "scratch", caller: "starter")) {
            _, key in key == computer
        }
        let app = PickerService.Access(scope: scope, authority: .app)
        let context = PhoneRequestContext(device: device, requestID: "one", pairingGeneration: 7,
                                          wipeGeneration: 2, validity: PhoneRequestValidity())
        let phone = Service.Access(computer: computer, caller: .phone(context)) { _, key in key == computer }
        let grant = UpgradeAuthority.phone(device: device.hex, pairing: "lab", generation: 7, link: computer.hex, wipe: 2)
        let link = try PickerService.Access.phone(scope: scope, authority: grant, context: context)
        let revoked = S4Flag(), provisional = S4Flag(), recursed = S4Flag(), fetched = S4Flag()
        let picker = PickerService(current: {
            if provisional.value { recursed.set(true); return nil }
            return scope
        }, authorized: { $0 == scope && ($1 == .app || $1 == grant) }, fetch: { model, key in
            guard key == "fixture-router" else { return .failed("wrong account") }
            if model == proposed { fetched.set(true) }
            return HostContractPickerV2.endpoints(["fireworks", "together", "lab"])
        }, pairingValid: { $0 == grant && !revoked.value })
        let homes = scratch("choices")
        func service(_ source: PickerService, _ access: PickerService.Access, _ owner: Service.Access) -> Service {
            var value = Service(directory: directory, inputs: { _ in input })
            value.home = { homes.appendingPathComponent($0) }
            value.reconcile = {}
            value.choose = source.creationChoice(access: access, for: owner)
            return value
        }
        @MainActor func request(_ id: String, _ selection: PickerSelection?, _ character: AssistantCharacter = .verdi) throws -> Op {
            let view = try directory.build(input)
            let choice = try selection.map {
                try Op.Choice(basis: picker.snapshot(app).context.basis, selection: $0)
            }
            return try Op(operationID: id, computer: computer, target: main, revision: view.revision,
                          action: .create(name: id, character: character, choice: choice))
        }
        func router(_ model: String, _ host: PickerHost) throws -> PickerSelection {
            try .init(provider: "openrouter", model: model, effort: .xhigh, host: host)
        }
        @MainActor func raw(_ result: AssistantOperationResult) throws -> PickerService.Store {
            guard result.code == .applied, !result.target.isMain else { throw Service.Refusal(result.code) }
            let store = try ProviderAccounts.read(AssistantProfile.extraConfigRoot(result.target.id))
            let text = try ProviderAccounts.encoded(store)
            check("child contains shared bindings without credentials \(result.target.id)",
                  store[ProviderAccounts.bindingKey] != nil && store[ProviderServers.listKey] == nil &&
                  store[KeychainHelper.openRouterToolSpendLimitDailyUSDKey] == nil &&
                  !text.contains("fixture-") && !text.contains("example.invalid"))
            return store
        }
        let mainFile = HostStoredState.settingsFile
        let before = try Data(contentsOf: mainFile)
        let proposedChoice = try router(proposed, .company("lab"))
        let first = try request("Office", proposedChoice, .ginger)
        var remote = service(picker, link, phone)
        AssistantControl.afterProvisionalForTesting = { _ in provisional.set(true) }
        remote.checkpoint = {
            if $0 == .afterPublication { provisional.set(false) }
        }
        let created = try await remote.apply(first, access: phone)
        AssistantControl.afterProvisionalForTesting = nil
        let office = try raw(created)
        let replay = try await remote.apply(first, access: phone)
        check("first add selects an inactive provider and proposed host, replay creates no second child",
              fetched.value && !recursed.value && replay == created && registry()?.records.count == 2 &&
              office[ProviderProfiles.activeProfileKey] == "openrouter" && office[KeychainHelper.openRouterModelKey] == proposed &&
              office[KeychainHelper.openRouterReasoningEffortKey] == "xhigh" &&
              OpenRouterPinMap.effectivePin(office, model: proposed) == ["lab"] &&
              OpenRouterPinMap.effectivePin(office, model: original) == ["lab", "together"])
        let siblingFile = AssistantProfile.extraConfigRoot(created.target.id).appendingPathComponent("secrets.json")
        let sibling = try Data(contentsOf: siblingFile)
        let lifecycle = service(picker, app, local)
        let inherited = try raw(await lifecycle.apply(request("Same", nil, .tofu), access: local))
        check("omitted choice inherits the original active route",
              inherited[ProviderProfiles.activeProfileKey] == "openai" &&
              inherited[KeychainHelper.openAICompatibleModelKey] == api &&
              inherited[KeychainHelper.openAICompatibleReasoningEffortKey] == "low")
        let named = try PickerSelection(provider: "server:" + server.id, model: api, effort: .high)
        let custom = try raw(await lifecycle.apply(request("Named", named, .domino), access: local))
        let mainStore = try KeychainHelper.strictSnapshot()
        let resolved = try ProviderAccounts.extra(custom, main: mainStore).store
        check("named server gets child effort and the computer account",
              ProviderServers.activeServerID(resolved) == server.id && ProviderServers.activeServer(resolved)?.effort == "high" &&
              resolved[KeychainHelper.openAICompatibleReasoningEffortKey] == "high" &&
              resolved[KeychainHelper.openAICompatibleApiKeyKey] == server.apiKey &&
              ProviderServers.decode(mainStore) == [server])

        let preset = OpenRouterPresets.picker[0].id
        let policies: [(String, AssistantCharacter, String, PickerHost, [String])] = [
            ("Auto", .rigatoni, preset, .automatic, []), ("Preset", .hugo, preset, .preset, ["fireworks"]),
            ("Remember", .mango, original, .remembered, ["lab", "together"])
        ]
        for (id, character, model, host, expected) in policies {
            let op = try request(id, router(model, host), character)
            let store = try raw(await lifecycle.apply(op, access: local))
            check("exact host policy \(id)", (OpenRouterPinMap.effectivePin(store, model: model) ?? []) == expected &&
                  OpenRouterPinMap.state(store).map?.models[model]?.hosts == expected &&
                  (try? PickerService.routerModel(model, store).host) == host)
        }
        check("explicit creation leaves settings and picker receipts untouched",
              (try? Data(contentsOf: mainFile)) == before && (try? Data(contentsOf: siblingFile)) == sibling &&
              (try? SettingsPendingStore.read().isEmpty) == true)

        let invalid = try [
            request("Effort", .init(provider: "openai", model: api, effort: .minimal)),
            request("Model", .init(provider: "openai", model: "unknown", effort: .high)),
            request("Host", router(proposed, .company("absent"))),
            request("Policy", router(proposed, .remembered)),
            request("Unsafe", router("../path", .automatic))
        ]
        for op in invalid {
            let result = try await lifecycle.apply(op, access: local)
            check("refuses unsupported choice \(op.operationID)", result.code == .invalid)
        }
        let missing = try request("Missing", .init(provider: "server:gone", model: api, effort: .low))
        let unavailable = try await lifecycle.apply(missing, access: local)
        var offline = picker
        offline.fetch = { _, _ in .timeout }
        let failed = try await service(offline, app, local).apply(request("Timeout", proposedChoice), access: local)
        offline.fetch = { _, _ in HostContractPickerV2.endpoints(["lab"]) }
        let absent = service(offline, app, local)
        let noPreset = try await absent.apply(request("NoPreset", router(preset, .preset)), access: local)
        let partial = try await absent.apply(request("Partial", router(original, .remembered)), access: local)
        check("missing server, timeout and unserved preset or remembered pins fail closed",
              unavailable.code == .unavailable && failed.code == .unavailable &&
              noPreset.code == .unavailable && partial.code == .unavailable)

        let planRequest = try request("Plan", named)
        let choose = picker.creationChoice(access: app, for: local)
        let plan = try await choose(planRequest, local)
        var changed = mainStore
        changed[ProviderProfiles.openaiModelKey] = "changed"
        var rotated = mainStore
        rotated[KeychainHelper.openRouterApiKeyKey] = "fixture-next"
        check("projection rejects a changed main setting and a rotated inactive account",
              (try? plan.project(changed)) == nil && (try? plan.project(rotated)) == nil &&
              (try? plan.project(mainStore)) != nil)
        let other = Service.Access(computer: computer, caller: .local(installation: "scratch", caller: "other")) { _, _ in true }
        let crossed = try await lifecycle.apply(request("Crossed", named), access: other)
        let mixed = try await remote.apply(request("Mixed", named), access: local)
        let another = PhoneRequestContext(device: device, requestID: "two", pairingGeneration: 7,
                                          wipeGeneration: 2, validity: PhoneRequestValidity())
        let different = Service.Access(computer: computer, caller: .phone(another)) { _, _ in true }
        let swapped = try await service(picker, link, different).apply(request("Swapped", named), access: different)
        let pick = try HostContractPickerV2.operation("pick", picker.snapshot(app), "openai", api, .high)
        let wrongKind = try? await choose(pick, local)
        let overlay = SettingsCaptureBox(base: mainStore)
        let nested = try? await SettingsCapture.$current.withValue(overlay) { try await choose(planRequest, local) }
        check("mixed callers, another request, pick operations and inherited captures are refused",
              crossed.code == .revoked && mixed.code == .revoked && swapped.code == .revoked &&
              wrongKind == nil && nested == nil && overlay.snapshot() == mainStore)

        let moved = S4Flag()
        let replaced = PickerService.Scope(computer: computer, target: try .init(id: "default", generation: "next", key: computer))
        let moving = PickerService(current: { moved.value ? replaced : scope }, authorized: picker.authorized,
                                   fetch: { _, _ in
            await Task.yield()
            moved.set(true)
            return HostContractPickerV2.endpoints(["lab"])
        })
        let generation = try await service(moving, app, local).apply(request("Generation", proposedChoice), access: local)
        let denied = S4Flag()
        let starter = Service.Access(computer: computer, caller: local.caller) { _, _ in !denied.value }
        var losing = picker
        losing.fetch = { _, _ in
            await Task.yield()
            denied.set(true)
            return HostContractPickerV2.endpoints(["lab"])
        }
        let lostCaller = try await service(losing, app, starter).apply(request("Caller", proposedChoice), access: starter)
        check("listing rechecks the main generation and lifecycle caller",
              generation.code == .stale && lostCaller.code == .revoked)

        var delayed = picker
        delayed.fetch = { _, _ in
            await Task.yield()
            revoked.set(true)
            return HostContractPickerV2.endpoints(["lab"])
        }
        let lost = try await service(delayed, link, phone).apply(request("Revoked", proposedChoice), access: phone)
        revoked.set(false)
        var late = service(picker, link, phone)
        late.checkpoint = { if $0 == .beforePublication { revoked.set(true) } }
        let lateResult = try await late.apply(request("Late", named), access: phone)
        revoked.set(false)
        let cancelOp = try request("Cancel", proposedChoice)
        var cancelling = picker
        cancelling.fetch = { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return HostContractPickerV2.endpoints(["lab"])
        }
        let cancellable = service(cancelling, app, local)
        let cancelled = try await Task { try await cancellable.apply(cancelOp, access: local) }.value
        check("pairing loss during listing, late revocation and cancellation cannot activate",
              lost.code == .revoked && lateResult.code == .revoked && cancelled.code == .revoked &&
              registry()?.records.count == 7 && (try? Data(contentsOf: mainFile)) == before)

        ProfileProvisioning.activateFaultForTesting = {
            try KeychainHelper.save(key: SettingsWriter.attemptMarkerKey("ai"), value: "later")
        }
        let attempt = try await lifecycle.apply(request("Attempt", named), access: local)
        ProfileProvisioning.activateFaultForTesting = nil
        check("activation rechecks the picker attempt marker omitted from the ordinary store digest",
              attempt.code == .stale && registry()?.records.count == 7)
        try KeychainHelper.delete(key: SettingsWriter.attemptMarkerKey("ai"))
        let staleRequest = try request("Stale", named)
        AssistantControl.afterProvisionalForTesting = { _ in
            try KeychainHelper.save(key: KeychainHelper.openRouterApiKeyKey, value: "fixture-next")
        }
        let mismatch = try await lifecycle.apply(request("Concurrent", proposedChoice), access: local)
        AssistantControl.afterProvisionalForTesting = nil
        let stale = try await lifecycle.apply(staleRequest, access: local)
        var next = server
        next.apiKey = "fixture-next-server"
        try KeychainHelper.saveBatch([ProviderServers.listKey: ProviderServers.encode([next]),
                                      ProviderProfiles.opencodeApiKeyKey: "fixture-new-provider"])
        try KeychainHelper.save(key: ProviderProfiles.opencodeApiKeyKey, value: "fixture-rotated-provider")
        let updated = try KeychainHelper.strictSnapshot()
        let routerView = try ProviderAccounts.extra(office, main: updated).store
        let serverView = try ProviderAccounts.extra(custom, main: updated).store
        check("rotations stale the plan and the prior snapshot, children follow only account changes",
              mismatch.code == .stale && stale.code == .stale && registry()?.records.count == 7 &&
              routerView[KeychainHelper.openRouterApiKeyKey] == "fixture-next" &&
              routerView[ProviderProfiles.opencodeApiKeyKey] == "fixture-rotated-provider" &&
              OpenRouterPinMap.effectivePin(routerView, model: proposed) == ["lab"] &&
              serverView[KeychainHelper.openAICompatibleApiKeyKey] == next.apiKey &&
              serverView[KeychainHelper.openAICompatibleReasoningEffortKey] == "high" &&
              (try? Data(contentsOf: siblingFile)) == sibling && (try? SettingsPendingStore.read().isEmpty) == true)

        let login = SubscriptionAuthStore()
        let credential = SubscriptionCredential(access: "fixture-access", refresh: "fixture-refresh",
            expires: Date(timeIntervalSince1970: 4_102_444_800), account: "fixture-account")
        let state = SubscriptionAuthState(generation: UUID().uuidString, credential: credential)
        try login.write(state)
        try KeychainHelper.saveBatch([ProviderProfiles.subscriptionModelKey: api,
                                      ProviderProfiles.subscriptionGenerationKey: state.generation])
        let loginMain = try KeychainHelper.strictSnapshot()
        let subscription = try request("Subscription", .init(provider: "chatgpt", model: api, effort: .high))
        let shared = try await choose(subscription, local)
        let projected = try shared.project(loginMain)
        let compact = try ProviderAccounts.compact(ProfileProvisioning.copyableSecrets(from: projected),
                                                   main: loginMain, inherit: true)
        let serialized = try ProviderAccounts.encoded(compact)
        check("shared login retains a generation and account fingerprint without the login",
              compact[KeychainHelper.openAICompatibleApiKeyKey] == state.generation &&
              compact[SubscriptionSharing.accountFingerprintKey] == SubscriptionSharing.fingerprint(credential.account) &&
              !serialized.contains("fixture-"))
        AssistantControl.afterProvisionalForTesting = { _ in
            var other = state
            other.credential?.account = "fixture-another-account"
            try login.write(other)
        }
        let replacedLogin = try await lifecycle.apply(subscription, access: local)
        AssistantControl.afterProvisionalForTesting = nil
        check("a changed login with the same generation refuses the child",
              replacedLogin.code == .stale && (try? shared.project(loginMain)) == nil && registry()?.records.count == 7)
        try login.write(state)

        let host = FakeSettingsOwner()
        host.busy = true
        let writer = SettingsWriter(host: host)
        writer.pickerService = picker
        let pending = try HostContractPickerV2.operation("waiting", picker.snapshot(app), "openai", api, .high)
        let deferred = try await writer.applyPicker(pending, access: app)
        let receipt = try Data(contentsOf: SettingsPendingStore.url)
        let active = try request("Active", .init(provider: "openai", model: api, effort: .xhigh))
        let last = try raw(await lifecycle.apply(active, access: local))
        check("active provider effort for the child leaves a busy main pick and its receipts intact",
              deferred.code == .pending && last[KeychainHelper.openAICompatibleReasoningEffortKey] == "xhigh" &&
              last[ProviderProfiles.openaiEffortKey] == "xhigh" && (try? KeychainHelper.strictSnapshot()) == loginMain &&
              (try? Data(contentsOf: SettingsPendingStore.url)) == receipt && (try? Data(contentsOf: siblingFile)) == sibling)
    }
}
