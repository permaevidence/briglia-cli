import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. Keep the same fresh default-profile guards as picker-choice.
@MainActor
final class HostContractPickerOwner {
    private typealias Binding = HostPickerRead.Binding
    private typealias Grant = HostPickerRead.Grant
    private typealias Reply = Result<Data, HostPickerOwner.Failure>
    private typealias V2 = HostContractPickerV2
    private static let main = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"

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
        log.check("PO01 private dev lab with fresh main settings", isolated)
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
        let fixture = try HostContractPickerOwner()
        let initial = try await fixture.snapshot()
        let query = try PickerHostQuery(context: initial.context, model: V2.other)
        let pick = try V2.operation("wait", initial, "openrouter", query.model, .xhigh, .company("lab"))
        log.check("PO02 read the selected active route", initial.active == "openai" && initial.change == nil
                  && initial.context.target == fixture.grant.binding.scope.target)
        try await fixture.refusals(log, query, pick)
        try await fixture.settle(log, initial, query, pick)
        try await fixture.interruptions(log)
    }

    @MainActor
    private final class Fetch {
        var calls = 0
        var paused = false
        var expired = false

        func answer(_ model: String, _ key: String) async -> PhoneStateSnapshot.ListingFetch? {
            calls += 1
            if paused {
                guard await HostContractLab.waitUntilAsync(5, { !self.paused }) else {
                    expired = true
                    return nil
                }
            }
            guard key == "fixture-router", model == V2.original || model == V2.other else { return nil }
            return V2.endpoints(["lab"])
        }

        // Wait for entry before changing ownership. Bound both sides of the
        // barrier and join the request before the fixture can be removed.
        func interrupt(_ endpoint: HostPickerOwner, _ op: HostPickerOwner.Operation, _ bytes: Data,
                       change: (Task<Reply, Never>) -> Void) async throws -> Reply {
            let before = calls
            paused = true
            let request = Task { @MainActor in await endpoint.handle(op, bytes) }
            let entered = await HostContractLab.waitUntilAsync(5) { self.calls > before }
            if entered { change(request) } else { request.cancel() }
            paused = false
            let reply = await request.value
            guard entered, !expired, calls == before + 1 else { throw HostPickerOwner.Failure.unavailable }
            return reply
        }
    }

    private let owner = FakeSettingsOwner()
    private let writer: SettingsWriter
    private let grant: Grant
    private let endpoint: HostPickerOwner
    private let valid = PhoneRequestValidity()
    private let checks = LockedCounter()
    private let listing = Fetch()
    private let validation = Fetch()

    private init() throws {
        let computer = try LinkPublicKey(hex: Self.main)
        let target = try AssistantIdentity(id: "default", generation: "one", key: computer)
        let scope = PickerService.Scope(computer: computer, target: target)
        let binding = Binding(installationID: "fixture-install", callerID: "fixture-caller", scope: scope)
        grant = Grant(binding: binding, features: ["computer_v1", "picker_v2"])
        writer = SettingsWriter(host: owner)
        writer.pickerService = PickerService(current: { [checks] in checks.increment(); return scope },
            authorized: { $0 == scope && $1 == .app },
            fetch: { [validation] in await validation.answer($0, $1) }, pairingValid: { _ in false })
        endpoint = HostPickerOwner(writer: writer, captured: binding, currentGrant: { [grant, valid, checks] in
            checks.increment()
            return valid.isValid ? grant : nil
        }, fetch: { [listing] in await listing.answer($0, $1) })
    }

    private var read: Data {
        Data(#"{"v":2,"computer":"\#(Self.main)","target":\#(grant.binding.scope.target.json.encoded())}"#.utf8)
    }

    private func json(_ reply: Reply, limit: Int = 20_000) throws -> LinkJSON {
        let bytes = try reply.get()
        let value = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: limit)
        guard bytes == Data(value.encoded().utf8) else { throw HostPickerOwner.Failure.invalid }
        return value
    }

    private func snapshot() async throws -> PickerSnapshot {
        try PickerSnapshot(json: json(await endpoint.handle(.read, read)))
    }

    private func refusals(_ log: HostCheckLog, _ query: PickerHostQuery, _ pick: AssistantOperation) async throws {
        let roots = HostContractLab.roots
        let before = HostContractLab.treeFingerprint(roots)
        let writes = KeychainHelper._testWriteCount
        let list = Data(query.json.encoded().utf8)
        let choose = Data(pick.json.encoded().utf8)
        let count = checks.value
        let limits: [(HostPickerOwner.Operation, Int)] = [(.read, 1_025), (.list, 2_049), (.choose, 4_097)]
        for (op, size) in limits {
            let reply = await endpoint.handle(op, Data(repeating: 0x61, count: size))
            guard reply == .failure(.invalid) else { throw HostPickerOwner.Failure.invalid }
        }
        log.check("PO03 per-operation caps precede service and grant lookups", checks.value == count)
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await self.endpoint.handle(.choose, choose)
        }.value
        log.check("PO04 cancelled before admission", cancelled == .failure(.cancelled) && checks.value == count)
        let inputs: [(HostPickerOwner.Operation, Data)] = [(.read, read), (.list, list), (.choose, choose)]
        var invalid = 0
        for (kind, bytes) in inputs {
            for (other, _) in inputs where kind != other {
                if await endpoint.handle(other, bytes) == .failure(.invalid) { invalid += 1 }
            }
        }
        log.check("PO05 all six operation mixups refused without fallback", invalid == 6)
        let stale = Data(pick.json.encoded().replacingOccurrences(of: "one", with: "two").utf8)
        log.check("PO06 request cannot change generation", await endpoint.handle(.choose, stale) == .failure(.denied))
        let local = grant.binding
        let old = HostPickerOwner(writer: writer, captured: local, currentGrant: {
            Grant(binding: local, features: ["computer_v1"])
        }, fetch: { [listing] in await listing.answer($0, $1) })
        log.check("PO07 old caller lacks picker support", await old.handle(.choose, choose) == .failure(.unsupported))
        let changed = Binding(installationID: local.installationID, callerID: "other", scope: local.scope)
        let moved = HostPickerOwner(writer: writer, captured: local, currentGrant: { [grant] in
            Grant(binding: changed, features: grant.features)
        }, fetch: { [listing] in await listing.answer($0, $1) })
        log.check("PO08 fresh caller must match original binding", await moved.handle(.list, list) == .failure(.denied))

        guard let service = writer.pickerService else { throw HostPickerOwner.Failure.unavailable }
        writer.pickerService = nil
        log.check("PO09 missing service blocks even reads", await endpoint.handle(.read, read) == .failure(.unavailable))
        let computer = local.scope.computer
        let other = try AssistantIdentity(id: "default", generation: "two", key: computer)
        writer.pickerService = PickerService(current: { .init(computer: computer, target: other) }, authorized: { _, _ in true },
            fetch: service.fetch, pairingValid: { _ in false })
        log.check("PO10 installed generation must match", await endpoint.handle(.list, list) == .failure(.denied))
        writer.pickerService = PickerService(current: service.current, authorized: { _, _ in false },
            fetch: service.fetch, pairingValid: { _ in false })
        log.check("PO11 installed app authority required", await endpoint.handle(.choose, choose) == .failure(.denied))
        writer.pickerService = service
        let offline = OfflineSettingsHost()
        let offlineWriter = SettingsWriter(host: offline)
        offlineWriter.pickerService = service
        let unsupported = HostPickerOwner(writer: offlineWriter, captured: local, currentGrant: { [grant] in grant },
                                          fetch: service.fetch)
        let refused = await unsupported.handle(.read, read)
        log.check("PO12 offline writer is not a running daemon", offlineWriter.host === offline && refused == .failure(.unavailable))
        owner.admission = "paused"
        log.check("PO13 paused owner refuses before writer admission", await endpoint.handle(.choose, choose) == .failure(.unavailable))
        owner.admission = nil
        log.check("PO14 refusals leave both trees, writer and fetches untouched",
                  !before.isEmpty && HostContractLab.treeFingerprint(roots) == before && KeychainHelper._testWriteCount == writes
                  && owner.kicks == 0 && owner.reconciles.isEmpty && listing.calls == 0 && validation.calls == 0)
    }

    private func settle(_ log: HostCheckLog, _ initial: PickerSnapshot, _ query: PickerHostQuery,
                        _ pick: AssistantOperation) async throws {
        let writes = KeychainHelper._testWriteCount
        let hosts = try PickerHosts(json: json(await endpoint.handle(.list, Data(query.json.encoded().utf8))))
        log.check("PO15 proposed model has the requested effort and host",
                  listing.calls == 1 && validation.calls == 0 && hosts.query == query && hosts.rows.map(\.slug) == ["lab"]
                  && pick.matches(initial, listing: hosts))
        owner.busy = true
        let bytes = Data(pick.json.encoded().utf8)
        let reply = await endpoint.handle(.choose, bytes)
        let pending = try AssistantOperationResult(json: json(reply, limit: 4_096))
        guard case .pick(let choice) = pick.action, let staged = try SettingsPendingStore.read().slots["ai"]?.staged
        else { throw HostPickerOwner.Failure.unavailable }
        log.check("PO16 busy submission stages the complete app choice",
                  pending.matches(pick) && pending.code == .pending && staged.change.pickerIntent?.operation == pick
                  && staged.change.pickerIntent?.authority == .app && validation.calls == 1)
        let waiting = try await snapshot()
        log.check("PO17 read pending alongside unchanged active route",
                  waiting.context == initial.context && waiting.providers == initial.providers && waiting.active == initial.active
                  && waiting.change?.status == .pending && waiting.change?.selection == choice.selection
                  && waiting.change?.operationID == pick.operationID)
        let blocked = await writer.applyStaged(category: "ai")
        log.check("PO18 busy owner cannot settle early",
                  blocked == nil && owner.reconciles.isEmpty && KeychainHelper._testWriteCount == writes)
        owner.busy = false
        let applied = await writer.applyStaged(category: "ai")
        let current = try await snapshot()
        let router = current.providers.first { $0.id == "openrouter" }
        log.check("PO19 idle settlement exposes the applied route on a fresh basis",
                  applied?.state == .applied && current.context.basis != initial.context.basis && current.active == "openrouter"
                  && current.change?.status == .applied && current.change?.selection == choice.selection
                  && current.change?.operationID == pick.operationID && router?.model == query.model && router?.effort == .xhigh
                  && router?.models.first(where: { $0.id == query.model })?.host == .company("lab"))
        let stale = try PickerHosts(json: json(await endpoint.handle(.list, Data(query.json.encoded().utf8))))
        log.check("PO20 old basis retains typed stale listing", stale.query == query && stale.failure == .stale && listing.calls == 1)
        let replay = try AssistantOperationResult(json: json(await endpoint.handle(.choose, bytes), limit: 4_096))
        let journal = try SettingsPendingStore.read()
        log.check("PO21 independently submitted replay finds the single applied receipt",
                  replay.matches(pick) && replay.code == .applied && journal.lastResults.count == 1
                  && journal.lastResults.first?.ticket == staged.ticket && journal.slots.values.allSatisfy(\.isEmpty)
                  && journal.attempts.isEmpty && validation.calls == 2 && owner.reconciles.count == 1
                  && owner.reconciles.first?.routeChanged == true && KeychainHelper._testWriteCount == writes + 1)
    }

    private func interruptions(_ log: HostCheckLog) async throws {
        let current = try await snapshot()
        let query = try PickerHostQuery(context: current.context, model: V2.original)
        let list = Data(query.json.encoded().utf8)
        let pick = try V2.operation("lost", current, "openrouter", V2.original, .low, .company("lab"))
        let bytes = Data(pick.json.encoded().utf8)
        let writes = KeychainHelper._testWriteCount
        let before = HostContractLab.treeFingerprint(HostContractLab.roots)
        let replacement = FakeSettingsOwner()
        let gone = try await listing.interrupt(endpoint, .list, list) { _ in writer.host = nil }
        log.check("PO22 detached during listing withholds rows", gone == .failure(.unavailable))
        writer.host = owner
        let swapped = try await listing.interrupt(endpoint, .list, list) { _ in writer.host = replacement }
        log.check("PO23 replacement during listing withholds rows", swapped == .failure(.unavailable))
        log.check("PO24 attached replacement cannot accept a choice",
                  await endpoint.handle(.choose, bytes) == .failure(.unavailable))
        writer.host = owner
        let cancelled = try await listing.interrupt(endpoint, .list, list) { $0.cancel() }
        log.check("PO25 cancellation discards listing", cancelled == .failure(.cancelled))
        let installed = writer.pickerService
        let removed = try await listing.interrupt(endpoint, .list, list) { _ in writer.pickerService = nil }
        log.check("PO26 service removal prevents disclosure", removed == .failure(.unavailable))
        writer.pickerService = installed
        log.check("PO27 interrupted reads and refused choice are write free",
                  HostContractLab.treeFingerprint(HostContractLab.roots) == before && replacement.kicks == 0)
        let lost = try await validation.interrupt(endpoint, .choose, bytes) { _ in writer.host = replacement }
        log.check("PO28 replacement during choice validation cannot receive a successful result", lost == .failure(.denied))
        writer.host = owner
        let withdrawn = try await listing.interrupt(endpoint, .list, list) { _ in valid.revoke() }
        log.check("PO29 withdrawn grant suppresses listing", withdrawn == .failure(.denied))
        log.check("PO30 withdrawn grant also blocks a new submission", await endpoint.handle(.choose, bytes) == .failure(.denied))
        let journal = try SettingsPendingStore.read()
        log.check("PO31 no second settlement, stage or retry after loss",
                  owner.reconciles.count == 1 && replacement.reconciles.isEmpty && KeychainHelper._testWriteCount == writes
                  && journal.slots.values.allSatisfy(\.isEmpty) && journal.attempts.isEmpty && validation.calls == 3)
        var temporary: FakeSettingsOwner? = FakeSettingsOwner()
        weak var observed: FakeSettingsOwner? = temporary
        let other = SettingsWriter(host: temporary)
        other.pickerService = installed
        let bound = HostPickerOwner(writer: other, captured: grant.binding, currentGrant: { [grant] in grant },
                                    fetch: { [listing] in await listing.answer($0, $1) })
        let restored = try await listing.interrupt(bound, .list, list) { _ in
            other.host = replacement
            other.host = temporary
        }
        log.check("PO32 reattachment cannot restore a suspended listing", restored == .failure(.unavailable))
        var released = false
        let refused = try await listing.interrupt(bound, .list, list) { _ in
            other.host = replacement
            temporary = nil
            released = observed == nil
        }
        log.check("PO33 suspended endpoint releases detached host and withholds reply", released && refused == .failure(.unavailable))

        // Withdraw only as the installed service confirms delivery. The
        // listing handler has already checked and encoded its own reply.
        let delivery = PhoneRequestValidity()
        let local = grant
        let last = HostPickerOwner(writer: writer, captured: local.binding,
            currentGrant: { delivery.isValid ? local : nil }, fetch: { [listing] in await listing.answer($0, $1) })
        let withheld = try await listing.interrupt(last, .list, list) { _ in
            writer.pickerService = PickerService(current: { local.binding.scope }, authorized: { scope, authority in
                delivery.revoke()
                return scope == local.binding.scope && authority == .app
            }, fetch: { _, _ in nil }, pairingValid: { _ in false })
        }
        writer.pickerService = installed
        log.check("PO34 final handoff needs a fresh grant", !delivery.isValid && withheld == .failure(.denied))
    }

    private static func checkCleanup(_ log: HostCheckLog, _ completed: Bool) {
        log.check("PO35 synthetic fixture completed and removed", completed && lab(log))
    }
}
