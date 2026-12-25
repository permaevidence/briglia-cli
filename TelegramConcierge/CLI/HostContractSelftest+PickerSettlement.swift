import BrigliaLink
import Foundation

extension HostContractPickerV2 {
    static func pending(_ log: HostCheckLog, _ service: PickerService, _ access: Access,
                        _ device: LinkPublicKey) async throws {
        let host = FakeSettingsOwner()
        let writer = SettingsWriter(host: host)
        writer.pickerService = service
        let caller = UpgradeAuthority.phone(device: device.hex, pairing: "lab", generation: 1,
                                             link: access.scope.computer.hex, wipe: 0)
        let context = PhoneRequestContext(device: device, requestID: "one", pairingGeneration: 1,
                                          wipeGeneration: 0, validity: PhoneRequestValidity())
        let phone = try Access.phone(scope: access.scope, authority: caller, context: context)
        let wrong = PhoneRequestContext(device: device, requestID: "two", pairingGeneration: 2,
                                        wipeGeneration: 0, validity: PhoneRequestValidity())
        log.check("V2 transport epoch must match durable pairing",
                  (try? Access.phone(scope: access.scope, authority: caller, context: wrong)) == nil)
        let before = try KeychainHelper.strictSnapshot()
        let state = try service.snapshot(phone)
        host.busy = true
        let preset = OpenRouterPresets.picker[0].id
        let op = try operation("wait", state, "openrouter", preset, .max, .preset)
        let wait = try await writer.applyPicker(op, access: phone)
        let staged = try SettingsPendingStore.read().slots["ai"]?.staged
        let view = try service.snapshot(access)
        let waiting = try await writer.applyPicker(op, access: phone)
        let foreign = try await writer.applyPicker(op, access: access)
        log.check("V2 busy defers the complete operation, visible to sibling clients, receipt owned by signer",
                  wait.code == .pending && waiting == wait && foreign.code == .busy
                  && view.change?.status == .pending && view.change?.operationID == "wait"
                  && view.change?.selection.model == preset && view.change?.selection.host == .preset
                  && staged?.change.writes.isEmpty == true && staged?.change.deletes.isEmpty == true
                  && staged?.change.validRoutePickerChange == false && staged?.change.validFormat == true
                  && (try? KeychainHelper.strictSnapshot()) == before)
        // Simulate process loss after claim but before intent.
        try SettingsPendingStore.update { doc in
            guard let staged = doc.slots["ai"]?.staged else { throw PickerService.Refusal(.failed) }
            doc.slots["ai"] = .init(active: .init(ticket: staged.ticket, attempt: "lost", change: staged.change,
                                                  state: "claimed", claimedAt: staged.stagedAt))
        }
        let report = try SettingsRecovery.run(secrets: before, exclusive: true)
        let owner = SettingsWriter(host: host)
        host.busy = false
        let unavailable = await owner.applyStaged(category: "ai")
        owner.pickerService = service
        let settled = await owner.applyStaged(category: "ai")
        let replay = try await owner.applyPicker(op, access: phone)
        let snapshot = try service.snapshot(phone)
        let store = try KeychainHelper.strictSnapshot()
        log.check("V2 recovered owner waits for authority resolver then applies once at idle",
                  report.restaged == [staged?.ticket ?? ""] && unavailable == nil && settled?.state == .applied
                  && replay.code == .applied && snapshot.change?.status == .applied
                  && store[KeychainHelper.openRouterModelKey] == preset
                  && store[KeychainHelper.openRouterReasoningEffortKey] == "max"
                  && OpenRouterPinMap.effectivePin(store, model: preset) == ["fireworks"]
                  && OpenRouterPinMap.effectivePin(store, model: other) == ["lab"]
                  && host.reconciles.count == 1)
        host.busy = true
        let lost = try operation("lost-host", snapshot, "openrouter", original, .low, .remembered)
        let queued = try await owner.applyPicker(lost, access: phone)
        var disappeared = service
        disappeared.fetch = { _, _ in endpoints(["lab"]) }
        owner.pickerService = disappeared
        host.busy = false
        let gone = await owner.applyStaged(category: "ai")
        let failure = try await owner.applyPicker(lost, access: phone)
        log.check("V2 live settlement verifies every remembered host, no fallback on failure",
                  queued.code == .pending && gone?.state == .refused && failure.code == .unavailable
                  && (try? service.snapshot(access).change?.status) == .failed && (try? KeychainHelper.strictSnapshot()) == store)

        host.busy = true
        owner.pickerService = service
        let paired = try operation("paired", snapshot, "openai", api, .xhigh)
        let pending = try await owner.applyPicker(paired, access: phone)
        var revoked = service
        revoked.pairingValid = { _ in false }
        owner.pickerService = revoked
        host.busy = false
        let refused = await owner.applyStaged(category: "ai")
        log.check("V2 durable pairing authority checked again at settlement",
                  pending.code == .pending && refused?.code == "revoked" && (try? KeychainHelper.strictSnapshot()) == store)
        owner.pickerService = service
        let again = try await owner.applyPicker(paired, access: phone)
        let newPair = Access(scope: access.scope, authority: .phone(device: device.hex, pairing: "new", generation: 2,
                                                                     link: access.scope.computer.hex, wipe: 0))
        let different = try await owner.applyPicker(paired, access: newPair)
        log.check("V2 same operation ID under another pairing cannot inherit the prior receipt",
                  again.code == .revoked && different.code == .applied)

        let now = try service.snapshot(access)
        let serverPick = try operation("edit", now, "server:" + server, api, .high)
        host.busy = true
        let pendingServer = try await owner.applyPicker(serverPick, access: access)
        let stagedServer = try SettingsPendingStore.read().slots["ai"]?.staged?.change
        let serialized = try stagedServer?.encoded() ?? Data()
        try KeychainHelper.save(key: ProviderProfiles.openaiEffortKey, value: "medium")
        let edited = try KeychainHelper.strictSnapshot()
        host.busy = false
        _ = await owner.applyStaged(category: "ai")
        let stale = try await owner.applyPicker(serverPick, access: access)
        log.check("V2 server intent excludes keys and addresses, user edits win after staging",
                  pendingServer.code == .pending && !serialized.isEmpty
                  && !String(decoding: serialized, as: UTF8.self).contains("fixture-")
                  && !String(decoding: serialized, as: UTF8.self).contains("example.invalid")
                  && stale.code == .stale && (try? service.snapshot(access).change?.status) == .stale
                  && (try? KeychainHelper.strictSnapshot()) == edited)
    }

    static func recovery(_ log: HostCheckLog, _ service: PickerService, _ access: Access) async throws {
        let host = FakeSettingsOwner()
        let owner = SettingsWriter(host: host)
        owner.pickerService = service
        let state = try service.snapshot(access)
        let request = try operation("recover", state, "server:" + server, api, .xhigh)
        let prior = SettingsPendingStore.afterWriteForTesting
        var interrupted: SettingsPendingStore.Document?
        SettingsPendingStore.afterWriteForTesting = { doc in
            if !doc.attempts.isEmpty, interrupted == nil { interrupted = doc }
        }
        defer { SettingsPendingStore.afterWriteForTesting = prior }
        let answer = try await owner.applyPicker(request, access: access)
        SettingsPendingStore.afterWriteForTesting = prior
        guard let interrupted else { throw PickerService.Refusal(.failed) }
        let persisted = try KeychainHelper.strictSnapshot()
        // Restore only the journal as it was before recording completion.
        try SettingsPendingStore.update { $0 = interrupted }
        let recovered = try SettingsRecovery.run(secrets: persisted, exclusive: true)
        let restarted = SettingsWriter(host: host)
        restarted.pickerService = service
        let replay = try await restarted.applyPicker(request, access: access)
        let after = try service.snapshot(access)
        log.check("V2 immediate write recovered from marker, server and compatible effort agree",
                  answer.code == .applied && replay == answer && recovered.persisted.count == 1
                  && after.change?.status == .applied && after.active == "server:" + server
                  && ProviderServers.activeServer()?.effort == "xhigh"
                  && persisted[KeychainHelper.openAICompatibleReasoningEffortKey] == "xhigh"
                  && (try? KeychainHelper.strictSnapshot()) == persisted && host.reconciles.count == 1)
        let oldFailure = KeychainHelper._testFailWrites
        KeychainHelper._testFailWrites = true
        defer { KeychainHelper._testFailWrites = oldFailure }
        let failing = try operation("write-failure", after, "openrouter", original, .high, .automatic)
        let failure = try await restarted.applyPicker(failing, access: access)
        KeychainHelper._testFailWrites = oldFailure
        let retry = try await restarted.applyPicker(failing, access: access)
        log.check("V2 failed writer cannot partially update a pin, effort or provider and failure replays",
                  failure.code == .failed && retry == failure && (try? KeychainHelper.strictSnapshot()) == persisted)
    }
}
