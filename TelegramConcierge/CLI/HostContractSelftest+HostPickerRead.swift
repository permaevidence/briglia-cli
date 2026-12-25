import BrigliaLink
import Foundation

@MainActor
enum HostContractPickerRead {
    typealias Binding = HostPickerRead.Binding
    typealias Grant = HostPickerRead.Grant

    static func run(_ log: HostCheckLog) async {
        guard HostContractRoutePicker.checkRoots(log) else { return }
        do {
            let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
            let other = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
            let target = try AssistantIdentity(id: "default", generation: "one", key: main)
            let captured = Binding(installationID: "lab-\u{e9}", callerID: "local-reader",
                                   scope: .init(computer: main, target: target))
            let grant = Grant(binding: captured, features: ["computer_v1", "picker_v2"])
            let reader = HostPickerRead(currentGrant: { grant })
            let model = "lab/current"
            var pins = OpenRouterPinMap.Map.fresh(iid: "lab")
            pins.models[model] = .init(hosts: ["lab"], by: .user, at: "2026-01-01")
            // A pre-profile install. The inferred active route must stay in memory.
            let fixture = [
                KeychainHelper.llmProviderKey: "openrouter", KeychainHelper.openRouterApiKeyKey: "fixture-router",
                KeychainHelper.openRouterModelKey: model, KeychainHelper.openRouterReasoningEffortKey: "xhigh",
                OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(pins),
                ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: "gpt-6.2-sol",
                ProviderProfiles.openaiEffortKey: "low"
            ]
            try HostContractRoutePicker.install(fixture)
            let before = HostContractLab.treeFingerprint(HostContractLab.roots)
            let expected = try PickerService.project(fixture, scope: captured.scope, epoch: 0).snapshot
            let bytes = try reader.read(captured).get()
            let snapshot = try decode(bytes)
            let text = String(decoding: bytes, as: UTF8.self)
            log.check("HP01 exact compact public picker round trip",
                      bytes == Data(expected.json.encoded().utf8) && snapshot == expected && bytes.count <= 20_000
                      && !text.contains("fixture-") && !text.contains(captured.callerID)
                      && !text.contains(captured.installationID))
            let router = snapshot.providers.first { $0.id == "openrouter" }
            let active = router?.models.first { $0.id == model }
            let preset = router?.models.first { $0.id == OpenRouterPresets.picker[0].id }
            log.check("HP02 current and inactive models retain efforts and per-model hosts",
                      snapshot.active == "openrouter" && snapshot.change == nil && router?.model == model
                      && router?.effort == .xhigh && active?.host == .company("lab")
                      && active?.efforts == [.minimal, .low, .medium, .high, .xhigh, .max]
                      && preset?.host == .preset && preset?.preset == "fireworks"
                      && snapshot.providers.first(where: { $0.id == "openai" })?.effort == .low)
            log.check("HP03 legacy settings and absent pending storage stay untouched",
                      before == HostContractLab.treeFingerprint(HostContractLab.roots))
            try await admission(log, grant, other)
            try changes(log, reader, grant, snapshot)
            try damaged(log, reader, captured, fixture)
        } catch { log.check("Host picker read fixture", false) }
    }

    private static func decode(_ data: Data) throws -> PickerSnapshot {
        try PickerSnapshot(json: LinkJSON.parse(bytes: Array(data), maximumBytes: 20_000))
    }

    private static func admission(_ log: HostCheckLog, _ grant: Grant, _ other: LinkPublicKey) async throws {
        let captured = grant.binding
        let reader = HostPickerRead(currentGrant: { grant })
        let computer = captured.scope.computer
        func binding(_ key: LinkPublicKey, _ target: AssistantIdentity) -> Binding {
            Binding(installationID: captured.installationID, callerID: captured.callerID,
                    scope: .init(computer: key, target: target))
        }
        let side = binding(computer, try .init(id: "side", generation: "two", key: other))
        let wrongProfile = HostPickerRead(currentGrant: { Grant(binding: side, features: grant.features) })
        log.check("HP04 even matching bindings cannot select a sibling's settings",
                  wrongProfile.read(side) == .failure(.denied))
        log.check("HP05 wrong computer key", reader.read(binding(other, captured.scope.target)) == .failure(.denied))
        let wrongKey = binding(computer, try .init(id: "default", generation: "one", key: other))
        log.check("HP06 wrong registered assistant key", reader.read(wrongKey) == .failure(.denied))
        let equivalent = Binding(installationID: "lab-e\u{301}", callerID: captured.callerID, scope: captured.scope)
        log.check("HP07 opaque installation IDs compare byte for byte", reader.read(equivalent) == .failure(.denied))
        let caller = Binding(installationID: captured.installationID, callerID: "another-reader", scope: captured.scope)
        log.check("HP08 caller mismatch", reader.read(caller) == .failure(.denied))
        let old = HostPickerRead(currentGrant: { Grant(binding: captured, features: ["computer_v1", "route_picker_v1"]) })
        let partial = HostPickerRead(currentGrant: { Grant(binding: captured, features: ["picker_v2"]) })
        log.check("HP09 legacy picker support alone cannot opt in", old.read(captured) == .failure(.unsupported))
        log.check("HP10 computer support is independently required", partial.read(captured) == .failure(.unsupported))
        let failed = HostPickerRead(currentGrant: { throw SettingsPendingStore.Damaged(description: "fixture-private") })
        log.check("HP11 local lookup errors carry no diagnostics", failed.read(captured) == .failure(.unavailable))

        // The first three lookups admit the read, resolve the service scope
        // and check the app grant. Change evidence as the snapshot returns.
        let replacement = binding(computer, try .init(id: "default", generation: "replacement", key: computer))
        let revoked = changing(grant, after: 3) { nil }
        let replaced = changing(grant, after: 3) { Grant(binding: replacement, features: grant.features) }
        log.check("HP12 revoked during projection", revoked.read(captured) == .failure(.denied))
        log.check("HP13 same profile and keys with a new generation", replaced.read(captured) == .failure(.denied))
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return reader.read(captured)
        }.value
        log.check("HP14 already cancelled", cancelled == .failure(.cancelled))
        let late = await Task { @MainActor in
            let source = changing(grant, after: 5) {
                withUnsafeCurrentTask { $0?.cancel() }
                return grant
            }
            return source.read(captured)
        }.value
        log.check("HP15 cancellation at delivery discards encoded bytes", late == .failure(.cancelled))
    }

    private static func changing(_ grant: Grant, after count: Int,
                                 then next: @escaping @Sendable () -> Grant?) -> HostPickerRead {
        let reads = LockedCounter()
        return HostPickerRead(currentGrant: {
            reads.increment()
            return reads.value <= count ? grant : next()
        })
    }

    private static func changes(_ log: HostCheckLog, _ reader: HostPickerRead, _ grant: Grant,
                                _ snapshot: PickerSnapshot) throws {
        let captured = grant.binding
        let model = OpenRouterPresets.picker[0].id
        let op = try HostContractPickerV2.operation("waiting", snapshot, "openrouter", model, .max, .preset)
        let intent = PickerIntent(op, authority: .app)
        guard let id = intent.receiptID(for: op) else { throw HostPickerRead.Failure.unavailable }
        try SettingsPendingStore.update { $0.picker = PickerReceipt(id: id, body: intent.body) }
        let before = HostContractLab.treeFingerprint(HostContractLab.roots)
        let waiting = try decode(reader.read(captured).get())
        log.check("HP16 busy read keeps the pending choice separate from the active route",
                  waiting.providers == snapshot.providers && waiting.active == snapshot.active
                  && waiting.change?.status == .pending && waiting.change?.operationID == "waiting"
                  && waiting.change?.selection.model == model && waiting.change?.selection.effort == .max
                  && waiting.change?.selection.host == .preset && before == HostContractLab.treeFingerprint(HostContractLab.roots))
        let main = captured.scope.computer
        let target = try AssistantIdentity(id: "default", generation: "two", key: main)
        let next = Binding(installationID: captured.installationID, callerID: captured.callerID,
                           scope: .init(computer: main, target: target))
        let replacement = HostPickerRead(currentGrant: { Grant(binding: next, features: grant.features) })
        let fresh = try decode(replacement.read(next).get())
        log.check("HP17 a new generation does not inherit the previous pending choice",
                  fresh.context.target == target && fresh.context.basis != waiting.context.basis && fresh.change == nil)
        try SettingsPendingStore.update { $0.picker?.code = "stale" }
        let stale = try decode(reader.read(captured).get())
        log.check("HP18 stale outcome stays visible without becoming current",
                  stale.change?.status == .stale && stale.change?.selection == waiting.change?.selection
                  && stale.providers == snapshot.providers && stale.active == snapshot.active)
    }

    private static func damaged(_ log: HostCheckLog, _ reader: HostPickerRead, _ captured: Binding,
                                _ fixture: PickerService.Store) throws {
        var large = OpenRouterPinMap.Map.fresh(iid: "large")
        for index in 0..<45 {
            let model = "lab/" + String(repeating: "m", count: 220) + String(index)
            large.models[model] = .init(hosts: ["lab"], by: .user, at: "2026-01-01")
        }
        var store = fixture
        store[OpenRouterPinMap.storageKey] = OpenRouterPinMap.encode(large)
        try HostContractRoutePicker.install(store)
        log.check("HP19 oversized complete picker never returns a subset", reader.read(captured) == .failure(.unavailable))
        store[OpenRouterPinMap.storageKey] = "{"
        try HostContractRoutePicker.install(store)
        log.check("HP20 malformed hosts never become automatic", reader.read(captured) == .failure(.unavailable))
        try HostContractRoutePicker.install(fixture)
        let file = HostStoredState.settingsFile
        let saved = try Data(contentsOf: file)
        try Data("{".utf8).write(to: file)
        let damaged = HostContractLab.treeFingerprint(HostContractLab.roots)
        log.check("HP21 damaged settings cannot fall back to cached choices or trigger repair",
                  reader.read(captured) == .failure(.unavailable) && damaged == HostContractLab.treeFingerprint(HostContractLab.roots))
        try saved.write(to: file)
        try Data("fixture-private".utf8).write(to: SettingsPendingStore.url)
        let before = HostContractLab.treeFingerprint(HostContractLab.roots)
        log.check("HP22 unreadable pending document is neither ignored nor repaired",
                  reader.read(captured) == .failure(.unavailable) && before == HostContractLab.treeFingerprint(HostContractLab.roots))
    }
}
