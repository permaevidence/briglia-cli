import BrigliaLink
import Foundation

/// Runs last in the route-picker child. Neither discovery nor settlement
/// may fall through to a real endpoint lookup.
@MainActor
enum HostContractPickerV2 {
    typealias Access = PickerService.Access
    typealias Store = PickerService.Store
    static let other = "lab/proposed"
    static let original = "lab/original"
    static let api = "gpt-6.2-sol"
    static let server = "srv-00000001"

    nonisolated static func endpoints(_ tags: [String]) -> PhoneStateSnapshot.ListingFetch {
        .ok(tags.map { .init(providerName: $0, tag: $0, promptUSDPerM: nil, completionUSDPerM: nil,
                             cacheReadUSDPerM: nil, contextLength: nil, uptimeLast30m: nil, status: nil) })
    }

    static func operation(_ id: String, _ snapshot: PickerSnapshot, _ provider: String, _ model: String,
                          _ effort: PickerEffort, _ host: PickerHost? = nil) throws -> AssistantOperation {
        let selection = try PickerSelection(provider: provider, model: model, effort: effort, host: host)
        return try AssistantOperation(operationID: id, computer: snapshot.context.computer,
            target: snapshot.context.target, revision: nil,
            action: .pick(.init(basis: snapshot.context.basis, selection: selection)))
    }

    static func run(_ log: HostCheckLog) async {
        guard HostContractRoutePicker.checkRoots(log) else { return }
        do {
            let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
            let extra = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
            let target = try AssistantIdentity(id: "default", generation: "one", key: main)
            let scope = PickerService.Scope(computer: main, target: target)
            let sibling = PickerService.Scope(computer: main, target: try .init(id: "side", generation: "two", key: extra))
            let access = Access(scope: scope, authority: .app)
            let allowed = PhoneRequestValidity()
            let service = PickerService(current: { scope }, authorized: { _, _ in allowed.isValid },
                fetch: { model, _ in
                    if model == "lab/timeout" { return .timeout }
                    if model == "lab/large" { return endpoints((0...40).map { "host-\($0)" }) }
                    if model == "lab/error" { return .failed("upstream-private") }
                    if model == "lab/empty" { return .ok([]) }
                    return endpoints(["fireworks", "together", "lab", "lab", "auto"])
                }, pairingValid: { _ in true })
            try HostContractRoutePicker.install([:])
            let empty = try service.snapshot(access)
            let unavailable = try operation("empty", empty, "server:" + server, "missing", .high)
            let offline = OfflineOwner.writer
            let previous = offline.pickerService
            offline.pickerService = service
            defer { offline.pickerService = previous }
            let denied = try await offline.applyPicker(unavailable, access: access)
            log.check("V2 no implicit provider on an empty install",
                      empty.providers.isEmpty && empty.active == nil && denied.code == .unavailable)

            let saved = ProviderServers.Server(id: server, name: "Lab", baseURL: "https://example.invalid/v1",
                apiKey: "fixture-server", model: api, effort: "medium", textOnly: false, wireProtocol: "responses")
            var pins = OpenRouterPinMap.Map.fresh(iid: "lab")
            pins.models[original] = .init(hosts: ["lab", "together"], by: .user, at: "2026-01-01")
            let fixture: Store = [
                KeychainHelper.openRouterApiKeyKey: "fixture-router", KeychainHelper.openRouterModelKey: original,
                KeychainHelper.openRouterReasoningEffortKey: "medium", OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(pins),
                ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: api,
                ProviderProfiles.openaiEffortKey: "low", ProviderServers.listKey: ProviderServers.encode([saved])
            ]
            try HostContractRoutePicker.install(fixture)
            try ProviderProfiles.activate(.openai)
            let snapshot = try service.snapshot(access)
            let router = snapshot.providers.first { $0.id == "openrouter" }
            let preset = OpenRouterPresets.picker[0].id
            let levels = snapshot.providers.first { $0.id == "openai" }?.models.first?.efforts
            let wire = snapshot.json.encoded()
            log.check("V2 configured active and inactive routes, exact efforts, preset and complex pin",
                      snapshot.active == "openai" && snapshot.providers.count == 3 && router?.effort == .medium
                      && router?.models.first(where: { $0.id == original })?.host == .remembered
                      && router?.models.first(where: { $0.id == preset })?.host == .preset
                      && router?.models.first(where: { $0.id == preset })?.preset == "fireworks"
                      && levels == [.providerDefault, .low, .medium, .high, .xhigh, .max]
                      && !wire.contains("fixture-") && !wire.contains("example.invalid")
                      && (try? PickerSnapshot(json: snapshot.json)) == snapshot)
            try await refusals(log, service, offline, access, sibling, snapshot)
            let pick = try operation("first", snapshot, "openrouter", other, .xhigh, .company("lab"))
            let result = try await SettingsClient.applyPickerOffline(pick, access: access, service: service)
            let after = try KeychainHelper.strictSnapshot()
            let replay = try await SettingsClient.applyPickerOffline(pick, access: access, service: service)
            let conflict = try await offline.applyPicker(operation("first", snapshot, "openrouter", other, .low, .automatic),
                                                          access: access)
            log.check("V2 offline one choice, original pin unchanged, durable replay before stale check",
                      result.code == .applied && replay == result && conflict.code == .conflict
                      && after[ProviderProfiles.activeProfileKey] == "openrouter"
                      && after[KeychainHelper.openRouterModelKey] == other
                      && after[KeychainHelper.openRouterReasoningEffortKey] == "xhigh"
                      && OpenRouterPinMap.effectivePin(after, model: other) == ["lab"]
                      && OpenRouterPinMap.effectivePin(after, model: original) == ["lab", "together"]
                      && (try? KeychainHelper.strictSnapshot()) == after)
            try await suspended(log, service, access, sibling)
            try await siblingActive(log, service, access, sibling)
            try await pending(log, service, access, extra)
            try await recovery(log, service, access)
            allowed.revoke()
            let revoked = try await offline.applyPicker(pick, access: access)
            log.check("V2 revoked caller cannot replay a valid receipt", revoked.code == .revoked)
        } catch { log.check("V2 picker fixture", false, String(describing: type(of: error))) }
    }

    static func refusals(_ log: HostCheckLog, _ service: PickerService, _ writer: SettingsWriter, _ access: Access,
                         _ sibling: PickerService.Scope, _ snapshot: PickerSnapshot) async throws {
        let store = try KeychainHelper.strictSnapshot()
        let siblingState = try PickerService.project(store, scope: sibling, epoch: ReplacementEpoch.read()).snapshot
        let wrong = try operation("wrong", siblingState, "openai", api, .xhigh)
        let rejected = try await writer.applyPicker(wrong, access: access)
        let query = try PickerHostQuery(context: snapshot.context, model: other)
        let listing = await service.hosts(query, access: access)
        let crossed = await service.hosts(try .init(context: siblingState.context, model: other), access: access)
        log.check("V2 proposed model while another provider runs, no cross-assistant reuse",
                  rejected.code == .stale && crossed?.failure == .stale && snapshot.context.basis != siblingState.context.basis
                  && listing?.query == query && listing?.model?.id == other && listing?.rows.map(\.slug) == ["fireworks", "together", "lab"])
        let unsafe = await service.hosts(try .init(context: snapshot.context, model: "sk-accidental"), access: access)
        log.check("V2 no echo of a credential pasted in a model field", unsafe == nil)
        let failures: [(String, PickerHosts.Failure)] = [("lab/timeout", .timeout), ("lab/large", .unavailable),
            ("lab/error", .unavailable), ("lab/empty", .unavailable), ("../path", .invalid)]
        for (model, expected) in failures {
            let reply = await service.hosts(try .init(context: snapshot.context, model: model), access: access)
            log.check("V2 bounded lookup refusal \(model)", reply?.failure == expected && reply?.rows.isEmpty == true
                      && reply?.json.encoded().contains("upstream-private") == false)
        }
        let invalid = try [
            operation("bad-effort", snapshot, "openai", api, .minimal),
            operation("bad-pin", snapshot, "openrouter", other, .high, .company("absent")),
            operation("bad-reset", snapshot, "openrouter", other, .high, .preset),
            operation("bad-saved", snapshot, "openrouter", other, .high, .remembered)
        ]
        for op in invalid {
            let result = try await writer.applyPicker(op, access: access)
            log.check("V2 unsupported effort or host \(op.operationID)", result.code == .invalid
                      && (try? KeychainHelper.strictSnapshot()) == store)
        }
        var rotated = store
        rotated[KeychainHelper.openRouterApiKeyKey] = "fixture-rotated"
        try HostContractRoutePicker.install(rotated)
        let stale = await service.hosts(query, access: access)
        log.check("V2 account rotation invalidates query while legacy basis stays exact",
                  stale?.failure == .stale && RoutePicker.snapshot(store).basis == RoutePicker.snapshot(rotated).basis)
        var removed = store
        removed[ProviderServers.listKey] = nil
        try HostContractRoutePicker.install(removed)
        let missing = try await writer.applyPicker(operation("missing", snapshot, "server:" + server, api, .high), access: access)
        log.check("V2 removed server is stale, never recreated", missing.code == .stale && (try? KeychainHelper.strictSnapshot()) == removed)
        try HostContractRoutePicker.install(store)
    }

    static func suspended(_ log: HostCheckLog, _ service: PickerService, _ access: Access,
                          _ sibling: PickerService.Scope) async throws {
        let host = FakeSettingsOwner()
        let writer = SettingsWriter(host: host)
        let before = try KeychainHelper.strictSnapshot()
        let state = try service.snapshot(access)
        let request = try operation("cancel", state, "openrouter", original, .low, .remembered)
        var delayed = service
        let validity = PhoneRequestValidity()
        delayed.fetch = { _, _ in
            await Task.yield()
            validity.revoke()
            return endpoints(["lab", "together"])
        }
        writer.pickerService = delayed
        let cancelled = try await writer.applyPicker(request, access: .init(scope: access.scope, authority: .app,
                                                                            stillValid: { try validity.check() }))
        log.check("V2 authority lost during fetch saves nothing", cancelled.code == .revoked
                  && (try? KeychainHelper.strictSnapshot()) == before)
        let changed = PhoneRequestValidity()
        delayed = PickerService(current: { changed.isValid ? access.scope : sibling },
                                authorized: service.authorized, fetch: service.fetch)
        delayed.fetch = { _, _ in
            await Task.yield()
            changed.revoke()
            return endpoints(["lab", "together"])
        }
        writer.pickerService = delayed
        let moved = try await writer.applyPicker(operation("moved", state, "openrouter", original, .low, .remembered), access: access)
        log.check("V2 changed owner during host suspension refuses old target",
                  moved.code == .stale && (try? KeychainHelper.strictSnapshot()) == before)
        writer.pickerService = service
        let atCommit = PhoneRequestValidity()
        writer.beforeDecisionPointForTesting = { atCommit.revoke() }
        let refused = try await writer.applyPicker(operation("commit", state, "openai", api, .xhigh),
            access: .init(scope: access.scope, authority: .app, stillValid: { try atCommit.check() }))
        log.check("V2 caller lost at writer decision", refused.code == .revoked && (try? KeychainHelper.strictSnapshot()) == before)

        writer.beforeDecisionPointForTesting = nil
        var rotating = service
        rotating.fetch = { _, _ in
            await Task.yield()
            do { try KeychainHelper.save(key: KeychainHelper.openRouterApiKeyKey, value: "fixture-new-account") }
            catch { return .failed("fixture") }
            return endpoints(["lab", "together"])
        }
        writer.pickerService = rotating
        let stale = try await writer.applyPicker(operation("rotate", state, "openrouter", original, .low, .remembered), access: access)
        var expected = before
        expected[KeychainHelper.openRouterApiKeyKey] = "fixture-new-account"
        log.check("V2 suspended listing cannot authorize a different account",
                  stale.code == .stale && (try? KeychainHelper.strictSnapshot()) == expected)
        try HostContractRoutePicker.install(before)
    }

    static func siblingActive(_ log: HostCheckLog, _ service: PickerService, _ access: Access,
                              _ sibling: PickerService.Scope) async throws {
        let main = try KeychainHelper.strictSnapshot()
        var separate = main
        separate[KeychainHelper.openRouterReasoningEffortKey] = "low"
        let local = try ProviderAccounts.compact(separate, main: main)
        let state = try service.snapshot(access)
        let viewingOriginal = PhoneRequestValidity()
        var delayed = service
        delayed.fetch = { _, _ in
            await Task.yield()
            // Only the client's visible chat changes. The owner and
            // authorization of the submitted request are unchanged.
            viewingOriginal.revoke()
            return endpoints(["lab", "together"])
        }
        let host = FakeSettingsOwner()
        let writer = SettingsWriter(host: host)
        writer.pickerService = delayed
        let result = try await writer.applyPicker(operation("sibling", state, "openrouter", original, .high, .remembered),
                                                  access: access)
        let changed = try KeychainHelper.strictSnapshot()
        let resolved = try ProviderAccounts.extra(local, main: changed).store
        let side = try PickerService.project(resolved, scope: sibling, epoch: 0).snapshot
        let otherRow = side.providers.first { $0.id == "openrouter" }
        log.check("V2 sibling still active on its own model, host and effort after a suspended selection",
                  result.code == .applied && !viewingOriginal.isValid && side.active == "openrouter"
                  && otherRow?.model == other && otherRow?.effort == .low
                  && otherRow?.models.first(where: { $0.id == other })?.host == .company("lab")
                  && changed[KeychainHelper.openRouterModelKey] == original
                  && OpenRouterPinMap.effectivePin(changed, model: original) == ["lab", "together"])
        let back = try await writer.applyPicker(operation("auto", service.snapshot(access), "openrouter", original, .medium, .automatic),
                                                access: access)
        let automatic = try KeychainHelper.strictSnapshot()
        log.check("V2 explicit automatic clears only the destination",
                  back.code == .applied && OpenRouterPinMap.effectivePin(automatic, model: original) == nil
                  && OpenRouterPinMap.effectivePin(automatic, model: other) == ["lab"])
        try HostContractRoutePicker.install(main)
    }
}
