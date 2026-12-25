import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct only. Replace the owner and writer in this process, keeping the
/// actual staged document. This does not simulate an OS or process restart.
@MainActor
enum HostContractPickerRestart {
    private typealias V2 = HostContractPickerV2
    private enum Fault: Error { case fixture }

    private static func lab() -> Bool {
        let process = ProcessInfo.processInfo
        let env = process.environment
        guard adaCLIVersion.hasSuffix("-dev"), process.processName != "briglia",
              let home = env["HOME"], home.hasPrefix("/tmp/bhc-"), home.count > "/tmp/bhc-".count,
              !home.dropFirst("/tmp/bhc-".count).contains("/"),
              env["XDG_CONFIG_HOME"] == home + "/c", env["XDG_DATA_HOME"] == home + "/d",
              AssistantProfile.isDefault else { return false }
        let c = home + "/c", d = home + "/d"
        let config = c + "/briglia", data = d + "/briglia"
        var info = stat()
        guard lstat(home, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        for path in [c, d, config, data, d + "/briglia-shared"] {
            guard lstat(path, &info) == 0 ? info.st_mode & S_IFMT == S_IFDIR : errno == ENOENT else { return false }
        }
        guard StoragePaths.configRoot.path == config, StoragePaths.dataRoot.path == data,
              KeychainHelper.secretStorePath == config + "/secrets.json",
              HostStoredState.settingsFile.path == KeychainHelper.secretStorePath,
              SettingsPendingStore.url.path == config + "/settings-pending.json",
              ReplacementEpoch.url.path == data + "/replacement-epoch", !CoordinationMode.multi else { return false }
        for path in [KeychainHelper.secretStorePath, SettingsPendingStore.url.path, ReplacementEpoch.url.path,
                     config + "/secrets.lock", SettingsPendingStore.lockURL.path, SettingsSupersede.tombstoneURL.path,
                     config + "/" + SubscriptionEndpoint.storeName] {
            guard lstat(path, &info) != 0, errno == ENOENT else { return false }
        }
        return true
    }

    static func run(_ log: HostCheckLog) async {
        let isolated = lab()
        log.check("PR01 private dev lab with fresh default settings", isolated)
        guard isolated else { return }
        let direct = !HostContractSelftest.groups.contains("picker-restart")
        log.check("PR02 direct group only", direct)
        guard direct else { return }
        let completed = (try? await withFixture(log)) != nil
        finish(log, completed)
    }

    private static func withFixture(_ log: HostCheckLog) async throws {
        let config = StoragePaths.configRoot
        let base = config.deletingLastPathComponent()
        let createdBase = mkdir(base.path, 0o700) == 0
        guard createdBase || errno == EEXIST else { throw Fault.fixture }
        defer { if createdBase { _ = rmdir(base.path) } }
        let createdConfig = mkdir(config.path, 0o700) == 0
        guard createdConfig || errno == EEXIST else { throw Fault.fixture }
        defer { if createdConfig { _ = rmdir(config.path) } }
        let file = HostStoredState.settingsFile
        let store = [
            ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: V2.api,
            ProviderProfiles.openaiEffortKey: "low", KeychainHelper.openRouterApiKeyKey: "fixture-router",
            KeychainHelper.openRouterModelKey: V2.original, KeychainHelper.openRouterReasoningEffortKey: "medium"
        ]
        try PrivateStorage.writeExclusive(JSONEncoder().encode(store), to: file)
        defer {
            _ = unlink(file.path)
            _ = unlink(config.appendingPathComponent("secrets.lock").path)
            _ = unlink(SettingsPendingStore.url.path)
            _ = unlink(SettingsPendingStore.lockURL.path)
        }
        try ProviderProfiles.activate(.openai)
        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let target = try AssistantIdentity(id: "default", generation: "one", key: computer)
        let scope = PickerService.Scope(computer: computer, target: target)
        let valid = PhoneRequestValidity()
        let first = caller(scope, "first", valid)
        let before = try KeychainHelper.strictSnapshot()
        let writes = KeychainHelper._testWriteCount
        let pending = try await stage(log, first, valid, before, writes)
        try await replace(log, first, pending, before, writes)
    }

    private struct Caller {
        let captured: HostPickerRead.Binding
        let currentGrant: HostPickerOwner.CurrentGrant
    }

    private static func caller(_ scope: PickerService.Scope, _ id: String, _ valid: PhoneRequestValidity) -> Caller {
        let binding = HostPickerRead.Binding(installationID: "fixture-install", callerID: id, scope: scope)
        let grant = HostPickerRead.Grant(binding: binding, features: ["computer_v1", "picker_v2"])
        return Caller(captured: binding, currentGrant: { valid.isValid ? grant : nil })
    }

    private static func install(_ writer: SettingsWriter, _ api: Caller, _ fetches: LockedCounter,
                                authorizations: LockedCounter = LockedCounter()) -> HostPickerOwner {
        let scope = api.captured.scope
        let proposed = V2.other
        writer.pickerService = PickerService(current: { scope }, authorized: { candidate, authority in
            guard candidate == scope, authority == .app else { return false }
            authorizations.increment()
            return true
        }, fetch: { model, key in
            fetches.increment()
            guard model == proposed, key == "fixture-router" else { return nil }
            return V2.endpoints(["lab"])
        }, pairingValid: { _ in false })
        return HostPickerOwner(writer: writer, captured: api.captured, currentGrant: api.currentGrant, fetch: { _, _ in nil })
    }

    private static func readInput(_ api: Caller) -> Data {
        let scope = api.captured.scope
        return Data(#"{"v":2,"computer":"\#(scope.computer.hex)","target":\#(scope.target.json.encoded())}"#.utf8)
    }

    private static func snapshot(_ api: Caller, _ endpoint: HostPickerOwner) async throws -> PickerSnapshot {
        let bytes = try await endpoint.handle(.read, readInput(api)).get()
        return try PickerSnapshot(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 20_000))
    }

    private struct Pending {
        let initial: PickerSnapshot
        let pick: AssistantOperation
        let ticket: String
        let journal: Data

        func matches(_ doc: SettingsPendingStore.Document, state: String) -> Bool {
            let intent = PickerIntent(pick, authority: .app)
            guard let id = intent.receiptID(for: pick), doc.callerRequests?.count == 1,
                  let record = doc.callerRequests?.first else { return false }
            return record.id == id && record.digest == intent.digest && record.ticket == ticket
                && record.state == state && record.code == state && record.phonePicker == nil
                && doc.picker?.id == id && doc.picker?.body == intent.body && doc.picker?.code == state
        }
    }

    private static func stage(_ log: HostCheckLog, _ api: Caller, _ valid: PhoneRequestValidity,
                              _ before: PickerService.Store, _ writes: Int) async throws -> Pending {
        let owner = FakeSettingsOwner()
        owner.busy = true
        let writer = SettingsWriter(host: owner)
        let fetches = LockedCounter()
        let endpoint = install(writer, api, fetches)
        let initial = try await snapshot(api, endpoint)
        let active = initial.providers.first { $0.id == initial.active }
        log.check("PR03 read the original route and selected target",
                  initial.context.computer == api.captured.scope.computer && initial.context.target == api.captured.scope.target
                  && initial.active == "openai" && active?.model == V2.api && active?.effort == .low && initial.change == nil)
        let pick = try V2.operation("restart", initial, "openrouter", V2.other, .xhigh, .company("lab"))
        let request = Data(pick.json.encoded().utf8)
        let expected = try AssistantOperationResult(for: pick, code: .pending)
        let bytes = try await endpoint.handle(.choose, request).get()
        let result = try AssistantOperationResult(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 4_096))
        log.check("PR04 one submission while busy answers with the matching pending reply", result == expected)
        let doc = try SettingsPendingStore.read()
        guard let staged = doc.slots["ai"]?.staged, let intent = staged.change.pickerIntent else { throw Fault.fixture }
        let pending = Pending(initial: initial, pick: pick, ticket: staged.ticket,
                              journal: try Data(contentsOf: SettingsPendingStore.url))
        log.check("PR05 busy writer retains the complete app intent and original receipt",
                  !staged.ticket.isEmpty && intent.authority == .app && intent.phone == nil && intent.operation == pick
                  && intent.matches(staged.change) && staged.change.writes.isEmpty && staged.change.deletes.isEmpty
                  && doc.slots.count == 1 && doc.slots["ai"]?.active == nil && doc.attempts.isEmpty
                  && doc.lastResults.isEmpty && pending.matches(doc, state: "pending"))
        log.check("PR06 admission leaves effective settings unchanged",
                  try KeychainHelper.strictSnapshot() == before && KeychainHelper._testWriteCount == writes
                  && owner.reconciles.isEmpty && fetches.value == 1)
        valid.revoke()
        writer.host = nil
        writer.pickerService = nil
        return pending
    }

    private static func replace(_ log: HostCheckLog, _ first: Caller, _ pending: Pending,
                                _ before: PickerService.Store, _ writes: Int) async throws {
        let recovery = try SettingsRecovery.run(secrets: KeychainHelper.strictSnapshot(), exclusive: true,
                                                read: { _ in throw Fault.fixture })
        log.check("PR07 exclusive recovery preserves the unclaimed stage",
                  try recovery == .init() && Data(contentsOf: SettingsPendingStore.url) == pending.journal)
        let owner = FakeSettingsOwner()
        let writer = SettingsWriter(host: owner)
        let blocked = await writer.applyStaged(category: "ai")
        log.check("PR08 idle writer without a resolver leaves the ticket and route untouched",
                  try blocked == nil && owner.barriersTaken == 0 && owner.reconciles.isEmpty
                  && Data(contentsOf: SettingsPendingStore.url) == pending.journal
                  && KeychainHelper.strictSnapshot() == before && KeychainHelper._testWriteCount == writes)

        let next = caller(first.captured.scope, "second", PhoneRequestValidity())
        let fetches = LockedCounter(), authorizations = LockedCounter()
        let endpoint = install(writer, next, fetches, authorizations: authorizations)
        // Neither the retired caller nor the new grant with the old binding
        // can read through the replacement owner.
        let retired = HostPickerOwner(writer: writer, captured: first.captured, currentGrant: first.currentGrant,
                                      fetch: { _, _ in nil })
        let stale = HostPickerOwner(writer: writer, captured: first.captured, currentGrant: next.currentGrant,
                                    fetch: { _, _ in nil })
        let request = readInput(first)
        let refused = await retired.handle(.read, request)
        let denied = await stale.handle(.read, request)
        log.check("PR09 retired caller cannot read through the replacement",
                  refused == .failure(.denied) && denied == .failure(.denied))
        guard case .pick(let choice) = pending.pick.action else { throw Fault.fixture }
        let waiting = try await snapshot(next, endpoint)
        log.check("PR10 new caller sees the exact pending choice against the original route",
                  waiting.context == pending.initial.context && waiting.providers == pending.initial.providers
                  && waiting.active == pending.initial.active && waiting.change?.status == .pending
                  && waiting.change?.operationID == pending.pick.operationID && waiting.change?.selection == choice.selection
                  && fetches.value == 0)

        let checks = authorizations.value
        let applied = await writer.applyStaged(category: "ai")
        log.check("PR11 replacement checks app authority and reconciles once at idle",
                  applied?.state == .applied && authorizations.value > checks && fetches.value == 1 && owner.reconciles.count == 1
                  && owner.reconciles.first?.routeChanged == true && KeychainHelper._testWriteCount == writes + 1)
        let current = try await snapshot(next, endpoint)
        let router = current.providers.first { $0.id == "openrouter" }
        log.check("PR12 fresh read shows all four choices and the original applied operation",
                  current.context.computer == pending.pick.computer && current.context.target == pending.pick.target
                  && current.context.basis != choice.basis && current.active == "openrouter"
                  && router?.model == V2.other && router?.effort == .xhigh
                  && router?.models.first(where: { $0.id == V2.other })?.host == .company("lab")
                  && current.change?.status == .applied && current.change?.selection == choice.selection
                  && current.change?.operationID == pending.pick.operationID)
        let doc = try SettingsPendingStore.read()
        let result = doc.lastResults.first
        log.check("PR13 single applied result settles the original ticket and digest",
                  pending.matches(doc, state: "applied") && doc.lastResults.count == 1
                  && result?.state == "applied" && result?.category == "ai" && result?.ticket == pending.ticket
                  && result?.clientRequestId == doc.picker?.id && doc.slots.values.allSatisfy(\.isEmpty) && doc.attempts.isEmpty)
        let saved = try KeychainHelper.strictSnapshot()
        log.check("PR14 saved route includes the proposed model, effort and host",
                  saved[ProviderProfiles.activeProfileKey] == "openrouter" && saved[KeychainHelper.openRouterModelKey] == V2.other
                  && saved[KeychainHelper.openRouterReasoningEffortKey] == "xhigh"
                  && OpenRouterPinMap.effectivePin(saved, model: V2.other) == ["lab"])
        let journal = try Data(contentsOf: SettingsPendingStore.url)
        let again = await writer.applyStaged(category: "ai")
        log.check("PR15 another idle pass leaves the single settlement unchanged",
                  try again == nil && fetches.value == 1 && owner.reconciles.count == 1
                  && KeychainHelper._testWriteCount == writes + 1 && KeychainHelper.strictSnapshot() == saved
                  && Data(contentsOf: SettingsPendingStore.url) == journal)
    }

    private static func finish(_ log: HostCheckLog, _ completed: Bool) {
        log.check("PR16 all exchanges completed", completed)
        log.check("PR17 private fixture removed", lab())
    }
}
