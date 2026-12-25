import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. Use the same fresh default-profile lab as picker-owner.
@MainActor
enum HostContractPickerAttachment {
    private typealias V2 = HostContractPickerV2
    private typealias Reply = Result<Data, HostPickerOwner.Failure>

    private static func lab(_ log: HostCheckLog) -> Bool {
        let process = ProcessInfo.processInfo
        guard adaCLIVersion.hasSuffix("-dev"), process.processName != "briglia",
              HostContractRoutePicker.checkRoots(log), AssistantProfile.isDefault,
              let home = process.environment["HOME"], home.count > "/tmp/bhc-".count,
              !home.dropFirst("/tmp/bhc-".count).contains("/") else { return false }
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
                     config + "/secrets.lock", SettingsPendingStore.lockURL.path, SettingsSupersede.tombstoneURL.path] {
            guard lstat(path, &info) != 0, errno == ENOENT else { return false }
        }
        return true
    }

    static func run(_ log: HostCheckLog) async {
        let isolated = lab(log)
        log.check("PA01 private dev lab with fresh main settings", isolated)
        guard isolated else { return }
        let completed = (try? await withFixture(log)) != nil
        checkCleanup(log, completed)
    }

    private static func withFixture(_ log: HostCheckLog) async throws {
        let config = StoragePaths.configRoot
        let base = config.deletingLastPathComponent()
        let createdBase = mkdir(base.path, 0o700) == 0
        defer { if createdBase { _ = rmdir(base.path) } }
        let createdConfig = mkdir(config.path, 0o700) == 0
        defer { if createdConfig { _ = rmdir(config.path) } }
        let file = HostStoredState.settingsFile
        let store = [
            ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: V2.api,
            ProviderProfiles.openaiEffortKey: "low", KeychainHelper.openRouterApiKeyKey: "fixture-router",
            KeychainHelper.openRouterModelKey: V2.original, KeychainHelper.openRouterReasoningEffortKey: "medium"
        ]
        try JSONEncoder().encode(store).write(to: file, options: .withoutOverwriting)
        defer {
            _ = unlink(file.path)
            _ = unlink(config.appendingPathComponent("secrets.lock").path)
            _ = unlink(SettingsPendingStore.url.path)
            _ = unlink(SettingsPendingStore.lockURL.path)
        }
        try ProviderProfiles.activate(.openai)
        try await choices(log)
    }

    @MainActor
    private final class Owner: SettingsOwnerHost, SettingsApplyKicking {
        lazy var writer = SettingsWriter(host: self)
        let isDaemon = true
        let toolSwitches = SettingsToolSwitches(subagents: true, webSubagent: true)
        var busy = false
        var held = false
        var barriers = 0
        var releases = 0
        var reconciles: [Bool] = []
        var atBarrier: (() -> Void)?
        var atDelivery: (() -> Void)?

        func beginRouteBarrier() async -> Bool {
            // Like the daemon, raising the barrier invalidates rename tickets
            // even if the barrier then has to yield to a busy assistant.
            writer.renameAdmission.invalidate()
            barriers += 1
            atBarrier?()
            atBarrier = nil
            held = !busy
            return held
        }

        func endRouteBarrier() { held = false }
        func kickSettingsApply() { releases += 1 }
        func reconcile(after change: PreparedChange, routeChanged: Bool) async {
            reconciles.append(held && routeChanged)
        }

        func admissionRefusal() -> String? {
            if !writer.gate.isHeld, let change = atDelivery {
                atDelivery = nil
                change()
            }
            return nil
        }
    }

    @MainActor
    private final class Validation {
        var calls = 0
        var interrupt: (@MainActor @Sendable () -> Void)?

        func fetch(_ model: String, _ key: String) async -> PhoneStateSnapshot.ListingFetch? {
            calls += 1
            guard key == "fixture-router", model == V2.other || model == V2.original else { return nil }
            if let change = interrupt {
                interrupt = nil
                // One synchronous actor turn. It can only start once this
                // fetch suspends and must finish before validation resumes.
                await Task { @MainActor in change() }.value
            }
            return V2.endpoints(["lab"])
        }
    }

    private static func choices(_ log: HostCheckLog) async throws {
        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let target = try AssistantIdentity(id: "default", generation: "one", key: computer)
        let scope = PickerService.Scope(computer: computer, target: target)
        let binding = HostPickerRead.Binding(installationID: "fixture-install", callerID: "fixture-caller", scope: scope)
        let grant = HostPickerRead.Grant(binding: binding, features: ["computer_v1", "picker_v2"])
        let owner = Owner()
        let replacement = FakeSettingsOwner()
        let writer = owner.writer
        let validation = Validation()
        defer {
            validation.interrupt = nil
            owner.atBarrier = nil
            owner.atDelivery = nil
        }
        let service = PickerService(current: { scope }, authorized: { $0 == scope && $1 == .app },
            fetch: { await validation.fetch($0, $1) }, pairingValid: { _ in false })
        writer.pickerService = service
        let endpoint = HostPickerOwner(writer: writer, captured: binding, currentGrant: { grant }, fetch: { _, _ in nil })
        let access = PickerService.Access(scope: scope, authority: .app)
        let initial = try service.snapshot(access)
        let original = try KeychainHelper.strictSnapshot()
        let writes = KeychainHelper._testWriteCount
        log.check("PA02 initial route has no waiting selection", initial.active == "openai" && initial.change == nil)

        @MainActor func pick(_ id: String) throws -> AssistantOperation {
            try V2.operation(id, initial, "openrouter", V2.other, .xhigh, .company("lab"))
        }
        @MainActor func submit(_ op: AssistantOperation) async -> Reply {
            await endpoint.handle(.choose, Data(op.json.encoded().utf8))
        }
        func expected(_ op: AssistantOperation, _ code: AssistantOperationResult.Code) throws -> Reply {
            let result = try AssistantOperationResult(for: op, code: code)
            return .success(Data(result.json.encoded().utf8))
        }
        // Admission can record a refused caller ID. It must leave no picker
        // receipt, work for idle settlement, settings write or reconciliation.
        @MainActor func unchanged(_ submissions: Int) throws -> Bool {
            let journal = try SettingsPendingStore.read()
            let store = try KeychainHelper.strictSnapshot()
            return validation.calls == submissions && owner.releases == submissions && !writer.gate.isHeld
                && journal.picker == nil && journal.slots.values.allSatisfy(\.isEmpty)
                && journal.attempts.isEmpty && journal.lastResults.isEmpty
                && store == original && KeychainHelper._testWriteCount == writes && !owner.held
                && owner.reconciles.isEmpty && replacement.reconciles.isEmpty && replacement.kicks == 0
        }

        owner.busy = true
        validation.interrupt = {
            writer.host = replacement
            writer.host = owner
        }
        let swapped = await submit(try pick("swap"))
        log.check("PA03 restored host cannot revive a choice suspended in validation",
                  swapped == .failure(.denied) && writer.host === owner && validation.interrupt == nil)
        log.check("PA04 host swap leaves no stage, write, reconciliation or retry", try unchanged(1) && owner.barriers == 0)

        owner.busy = false
        validation.interrupt = {
            writer.pickerService = nil
            writer.pickerService = service
        }
        let restored = await submit(try pick("restore"))
        log.check("PA05 restored service cannot revive a choice suspended in validation",
                  restored == .failure(.denied) && writer.pickerService != nil && validation.interrupt == nil)
        log.check("PA06 service withdrawal leaves no stage, write, reconciliation or retry", try unchanged(2) && owner.barriers == 0)

        owner.busy = true
        owner.atBarrier = { writer.host = owner }
        let busy = await submit(try pick("busy"))
        log.check("PA07 assigning the same host at a refused barrier blocks staging",
                  try unchanged(3) && owner.barriers == 1 && owner.atBarrier == nil && busy == .failure(.denied))
        owner.busy = false
        owner.atBarrier = { writer.pickerService = service }
        let idle = await submit(try pick("idle"))
        log.check("PA08 reinstalling the service at an acquired barrier blocks application",
                  try unchanged(4) && owner.barriers == 2 && owner.atBarrier == nil && idle == .failure(.denied))

        owner.busy = true
        let fresh = try pick("fresh")
        let pending = await submit(fresh)
        let staged = try SettingsPendingStore.read().slots["ai"]?.staged
        log.check("PA09 fresh choice stages once across a busy route barrier",
                  try pending == expected(fresh, .pending) && staged?.change.pickerIntent?.operation == fresh
                  && owner.barriers == 3 && validation.calls == 5 && owner.reconciles.isEmpty && KeychainHelper._testWriteCount == writes)
        owner.busy = false
        let ticket = writer.renameAdmission.ticket()
        let applied = await writer.applyStaged(category: "ai")
        let settled = try service.snapshot(access)
        let router = settled.providers.first { $0.id == "openrouter" }
        let journal = try SettingsPendingStore.read()
        log.check("PA10 idle settlement revalidates and applies once under its own barrier",
                  applied?.state == .applied && !ticket.current && !owner.held && owner.reconciles == [true]
                  && settled.active == "openrouter" && settled.change?.operationID == fresh.operationID
                  && router?.model == V2.other && router?.effort == .xhigh
                  && router?.models.first(where: { $0.id == V2.other })?.host == .company("lab")
                  && settled.change?.status == .applied && validation.calls == 6 && KeychainHelper._testWriteCount == writes + 1
                  && journal.lastResults.count == 1 && journal.lastResults.first?.ticket == staged?.ticket
                  && journal.slots.values.allSatisfy(\.isEmpty) && journal.attempts.isEmpty)

        let direct = try V2.operation("direct", settled, "openrouter", V2.original, .low, .company("lab"))
        let before = writer.renameAdmission.ticket()
        let result = await submit(direct)
        log.check("PA11 immediate choice survives its own rename invalidation",
                  try result == expected(direct, .applied) && !before.current && !owner.held
                  && owner.reconciles == [true, true] && validation.calls == 7 && KeychainHelper._testWriteCount == writes + 2)

        // Arm only after admission. The endpoint checks the owner again
        // after the writer releases its token and the choice encodes success.
        let late = try V2.operation("late", service.snapshot(access), "openrouter", V2.other, .high, .company("lab"))
        validation.interrupt = {
            owner.atDelivery = {
                writer.pickerService = nil
                writer.pickerService = service
            }
        }
        let withheld = await submit(late)
        let committed = try service.snapshot(access)
        log.check("PA12 reattachment at final delivery withholds the committed response",
                  owner.atDelivery == nil && withheld == .failure(.denied) && committed.change?.status == .applied
                  && committed.change?.operationID == late.operationID && owner.releases == 7)
        let replay = await submit(late)
        log.check("PA13 independent replay finds the durable outcome without repeating effects",
                  try replay == expected(late, .applied) && owner.releases == 8 && validation.calls == 8
                  && owner.reconciles == [true, true, true] && KeychainHelper._testWriteCount == writes + 3)

        let missing = try V2.operation("missing", committed, "openrouter", V2.original, .low, .company("lab"))
        validation.interrupt = { writer.pickerService = nil }
        let unavailable = await submit(missing)
        log.check("PA14 service still absent after validation retains unavailable",
                  unavailable == .failure(.unavailable) && writer.pickerService == nil && validation.calls == 9)
        writer.pickerService = service

        let cancel = try V2.operation("cancel", committed, "openrouter", V2.original, .low, .company("lab"))
        let bytes = Data(cancel.json.encoded().utf8)
        let request = Task { @MainActor in await endpoint.handle(.choose, bytes) }
        validation.interrupt = {
            writer.host = owner
            request.cancel()
        }
        let cancelled = await request.value
        let current = try service.snapshot(access)
        log.check("PA15 cancellation during reattachment wins and leaves the previous choice intact",
                  request.isCancelled && cancelled == .failure(.cancelled) && current == committed
                  && validation.calls == 10 && owner.reconciles.count == 3 && KeychainHelper._testWriteCount == writes + 3)
    }

    private static func checkCleanup(_ log: HostCheckLog, _ completed: Bool) {
        log.check("PA16 synthetic fixture completed and removed", completed && lab(log))
    }
}
