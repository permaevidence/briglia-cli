import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. A single scratch owner drives both submission and idle settlement.
@MainActor
final class HostContractPickerChoice {
    private typealias Binding = HostPickerRead.Binding
    private typealias Grant = HostPickerRead.Grant
    private typealias Reply = Result<Data, HostPickerChoice.Failure>
    private typealias V2 = HostContractPickerV2
    private static let main = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    private static let other = "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"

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
        log.check("PC01 private dev lab with fresh main settings", isolated)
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
        let fixture = try HostContractPickerChoice()
        let initial = try fixture.snapshot()
        let op = try V2.operation("wait", initial, "openrouter", V2.other, .xhigh, .company("lab"))
        let input = try await fixture.admission(log, initial, op)
        try await fixture.suspended(log, initial)
        try await fixture.pending(log, initial, op, input)
        try await fixture.immediate(log)
    }

    @MainActor
    private final class Listing {
        var calls = 0
        var duringLookup: (() -> Void)?

        func fetch(_ model: String, _ key: String) async -> PhoneStateSnapshot.ListingFetch? {
            calls += 1
            await Task.yield()
            duringLookup?()
            guard key == "fixture-router" else { return nil }
            if model == "lab/error" { return .failed("fixture-private") }
            guard model == V2.original || model == V2.other else { return nil }
            return V2.endpoints(["lab", "together"])
        }
    }

    private let owner = FakeSettingsOwner()
    private let listing = Listing()
    private let writer: SettingsWriter
    private let grant: Grant
    private let allowed = PhoneRequestValidity()

    private init() throws {
        let computer = try LinkPublicKey(hex: Self.main)
        let target = try AssistantIdentity(id: "default", generation: "one", key: computer)
        let scope = PickerService.Scope(computer: computer, target: target)
        let binding = Binding(installationID: "fixture-install", callerID: "fixture-caller", scope: scope)
        grant = Grant(binding: binding, features: ["computer_v1", "picker_v2"])
        writer = SettingsWriter(host: owner)
        writer.pickerService = PickerService(current: { scope }, authorized: { [allowed] candidate, authority in
            allowed.isValid && candidate == scope && authority == .app
        }, fetch: { [listing] model, key in
            await listing.fetch(model, key)
        }, pairingValid: { _ in false })
    }

    private var handler: HostPickerChoice { HostPickerChoice(currentGrant: { [grant] in grant }, writer: writer) }

    private var readRequest: Data {
        Data(#"{"v":2,"computer":"\#(Self.main)","target":\#(grant.binding.scope.target.json.encoded())}"#.utf8)
    }

    private func snapshot() throws -> PickerSnapshot {
        let read = HostPickerRequest(currentGrant: { [grant] in grant })
        let bytes = try read.handle(readRequest, captured: grant.binding).get()
        return try PickerSnapshot(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 20_000))
    }

    private func submit(_ op: AssistantOperation) async -> Reply {
        await handler.handle(Data(op.json.encoded().utf8), captured: grant.binding)
    }

    private func decoded(_ reply: Reply, for op: AssistantOperation) -> AssistantOperationResult? {
        guard let bytes = try? reply.get(),
              let result = try? AssistantOperationResult(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 4_096)),
              result.matches(op), bytes == Data(result.json.encoded().utf8) else { return nil }
        return result
    }

    private func admission(_ log: HostCheckLog, _ initial: PickerSnapshot, _ op: AssistantOperation) async throws -> Data {
        let target = #"{"id":"default","generation":"one","key":"\#(Self.main)"}"#
        let selection = #"{"provider":"openrouter","model":"lab/proposed","effort":"xhigh","host":"lab"}"#
        let text = #"{"v":2,"action":"pick","op_id":"wait","computer":"\#(Self.main)","target":\#(target),"choice":{"basis":"\#(initial.context.basis)","selection":\#(selection)}}"#
        let input = Data(text.utf8)
        log.check("PC02 compact inner operation for a proposed model", initial.active == "openai" && input == Data(op.json.encoded().utf8))
        let roots = [StoragePaths.configRoot.deletingLastPathComponent().path, StoragePaths.dataRoot.deletingLastPathComponent().path]
        let before = HostContractLab.treeFingerprint(roots)
        let writes = KeychainHelper._testWriteCount
        try await malformed(log, op, text)
        try await boundaries(log, initial)
        await refused(log, text)
        checkUntouched(log, input, initial, roots, before, writes)
        return input
    }

    private func malformed(_ log: HostCheckLog, _ op: AssistantOperation, _ text: String) async throws {
        let calls = LockedCounter()
        let test = HostPickerChoice(currentGrant: { calls.increment(); return nil }, writer: writer)
        func rejected(_ changed: String, _ failure: HostPickerChoice.Failure = .invalid) async -> Bool {
            let reply = await test.handle(Data(changed.utf8), captured: grant.binding)
            return changed != text && reply == .failure(failure) && calls.value == 0
        }
        let v = #""v":2"#
        let key = #","key":"\#(Self.main)""#
        let host = #","host":"lab""#
        func replace(_ part: String, _ value: String) -> String { text.replacingOccurrences(of: part, with: value) }
        log.check("PC03 duplicate version", await rejected(replace(v, v + "," + v)))
        log.check("PC04 escaped duplicate nested host", await rejected(replace(host, host + #","h\u006fst":"lab""#)))
        log.check("PC05 extra caller authority", await rejected(replace(v, v + #","authority":"app""#)))
        log.check("PC06 extra nested member", await rejected(replace(host, host + #","private":true"#)))
        log.check("PC07 fractional version", await rejected(replace(v, #""v":2.0"#)))
        log.check("PC08 wrong version", await rejected(replace(v, #""v":1"#)))
        let edit = try AssistantOperation(operationID: "edit", computer: op.computer, target: op.target,
                                          revision: 1, action: .edit(name: "Other", character: nil))
        log.check("PC09 valid edit is outside this handler", await rejected(edit.json.encoded()))
        log.check("PC10 empty operation ID", await rejected(replace("wait", "")))
        log.check("PC11 missing basis", await rejected(replace(#""basis""#, #""other""#)))
        log.check("PC12 incomplete selection", await rejected(replace(host, "")))
        let sibling = replace("default", "side")
        log.check("PC13 unkeyed extra", await rejected(sibling.replacingOccurrences(of: key, with: "")))
        log.check("PC14 main key mismatch", await rejected(replace(key, #","key":"\#(Self.other)""#)))
        log.check("PC15 internal whitespace", await rejected(replace(v, #""v": 2"#)))
        log.check("PC16 trailing newline", await rejected(text + "\n"))
        log.check("PC17 trailing document", await rejected(text + "{}"))
        log.check("PC18 different generation", await rejected(replace("one", "One"), .denied))
        log.check("PC19 other computer", await rejected(replace(Self.main, Self.other), .denied))
        let extra = sibling.replacingOccurrences(of: key, with: #","key":"\#(Self.other)""#)
        log.check("PC20 other keyed assistant", await rejected(extra, .denied))
        let phone = try op.request(id: "phone-item", pairing: 1)
        log.check("PC21 phone request keeps its authenticated target",
                  (try? AssistantOperation(request: phone, assistant: op.computer, pairing: 1)) == op)
        log.check("PC22 phone request still checks pairing",
                  (try? AssistantOperation(request: phone, assistant: op.computer, pairing: 2)) == nil)
        log.check("PC23 phone envelope cannot select app authority", await rejected(phone.encoded()))
        log.check("PC24 read bytes cannot select a route", await rejected(String(decoding: readRequest, as: UTF8.self)))
    }

    private func boundaries(_ log: HostCheckLog, _ initial: PickerSnapshot) async throws {
        // Expand legal JSON escapes in the same typed operation. Leave
        // enough room in the model for one additional printable byte.
        let token = String(repeating: "g", count: 64)
        let op = try V2.operation(token, initial, "openrouter", "MODEL", .high, .company(token))
        var quoted = false
        var expanded = ""
        for byte in op.json.encoded().utf8 {
            if byte == 0x22 { quoted.toggle() }
            if quoted && byte != 0x22 && !(65...90).contains(byte) {
                expanded += "\\u00" + String(byte, radix: 16)
            } else {
                expanded.append(Character(UnicodeScalar(byte)))
            }
        }
        let padding = 4_096 - expanded.utf8.count + 5
        guard padding > 0 else { throw HostPickerChoice.Failure.invalid }
        let fill = String(repeating: #"\u0061"#, count: padding / 6) + String(repeating: "a", count: padding % 6)
        func boundary(_ tail: String, expected: HostPickerChoice.Failure, calls: Int) async -> Bool {
            let data = Data(expanded.replacingOccurrences(of: "MODEL", with: fill + tail).utf8)
            let lookups = LockedCounter()
            let test = HostPickerChoice(currentGrant: { lookups.increment(); return nil }, writer: writer)
            let reply = await test.handle(data, captured: grant.binding)
            let decoded = try? AssistantOperation(json: LinkJSON.parse(bytes: Array(data), maximumBytes: 4_097))
            return data.count == 4_096 + tail.utf8.count && decoded?.operationID == token
                && lookups.value == calls && reply == .failure(expected)
        }
        log.check("PC25 valid 4096 byte input reaches authorization", await boundary("", expected: .denied, calls: 1))
        log.check("PC26 valid 4097 byte shape refused before lookup", await boundary("a", expected: .invalid, calls: 0))
    }

    private func refused(_ log: HostCheckLog, _ text: String) async {
        let captured = grant.binding
        let input = Data(text.utf8)
        func check(_ resolve: @escaping @Sendable () throws -> Grant?) async -> Reply {
            await HostPickerChoice(currentGrant: resolve, writer: writer).handle(input, captured: captured)
        }
        log.check("PC27 missing local grant", await check { nil } == .failure(.denied))
        log.check("PC28 old caller without picker", await check {
            Grant(binding: captured, features: ["computer_v1"])
        } == .failure(.unsupported))
        log.check("PC29 missing computer feature", await check {
            Grant(binding: captured, features: ["picker_v2"])
        } == .failure(.unsupported))
        let other = Binding(installationID: captured.installationID, callerID: "other", scope: captured.scope)
        let changed = Grant(binding: other, features: grant.features)
        log.check("PC30 other authenticated caller", await check { changed } == .failure(.denied))
        log.check("PC31 no resolver diagnostics", await check {
            throw SettingsPendingStore.Damaged(description: "fixture-private")
        } == .failure(.unavailable))
        let test = handler
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await test.handle(input, captured: captured)
        }.value
        log.check("PC32 cancelled submission", cancelled == .failure(.cancelled))
        func withheld(_ part: String, _ replacement: String) async -> Bool {
            let changed = text.replacingOccurrences(of: part, with: replacement)
            let reply = await handler.handle(Data(changed.utf8), captured: captured)
            return changed != text && reply == .failure(.unavailable)
        }
        log.check("PC33 credential-shaped ID withheld", await withheld("wait", #"s\u006b-accidental"#))
        log.check("PC34 stored key as ID withheld", await withheld("wait", "fixture-router"))
        log.check("PC35 embedded stored key withheld", await withheld("wait", "prefix-fixture-api"))
        log.check("PC36 credential-shaped model withheld", await withheld("lab/proposed", "sk-accidental"))
        log.check("PC37 stored key as model withheld", await withheld("lab/proposed", "fixture-api"))
        log.check("PC38 credential-shaped host withheld", await withheld(#""lab""#, #""sk-accidental""#))
    }

    private func checkUntouched(_ log: HostCheckLog, _ input: Data, _ initial: PickerSnapshot,
                                _ roots: [String], _ before: [String], _ writes: Int) {
        let read = HostPickerRequest(currentGrant: { [grant] in grant })
        log.check("PC39 existing read rejects choice bytes", read.handle(input, captured: grant.binding) == .failure(.invalid))
        log.check("PC40 existing read retains exact snapshot",
                  read.handle(readRequest, captured: grant.binding) == .success(Data(initial.json.encoded().utf8)))
        log.check("PC41 local refusals never enter the writer or listing",
                  owner.kicks == 0 && owner.reconciles.isEmpty && listing.calls == 0)
        log.check("PC42 local refusals leave both trees unchanged",
                  !before.isEmpty && before == HostContractLab.treeFingerprint(roots) && KeychainHelper._testWriteCount == writes)
    }

    private func suspended(_ log: HostCheckLog, _ initial: PickerSnapshot) async throws {
        let local = grant
        let captured = local.binding
        let store = try KeychainHelper.strictSnapshot()
        let writes = KeychainHelper._testWriteCount
        @MainActor func request(_ id: String) throws -> Data {
            let op = try V2.operation(id, initial, "openrouter", V2.other, .xhigh, .company("lab"))
            return Data(op.json.encoded().utf8)
        }
        let fetched = LockedCounter()
        let checks = LockedCounter()
        listing.duringLookup = { fetched.increment() }
        let transient = HostPickerChoice(currentGrant: {
            if fetched.value > 0 {
                checks.increment()
                if checks.value == 1 { return nil }
            }
            return local
        }, writer: writer)
        let lost = await transient.handle(try request("lost"), captured: captured)
        log.check("PC43 transient loss during lookup stays denied",
                  fetched.value == 1 && checks.value > 0 && lost == .failure(.denied))

        let target = try AssistantIdentity(id: "side", generation: "two", key: LinkPublicKey(hex: Self.other))
        let moved = Binding(installationID: captured.installationID, callerID: captured.callerID,
                            scope: .init(computer: captured.scope.computer, target: target))
        let selected = PhoneRequestValidity()
        let sibling = Grant(binding: moved, features: local.features)
        listing.duringLookup = { selected.revoke() }
        let switcher = HostPickerChoice(currentGrant: { selected.isValid ? local : sibling }, writer: writer)
        let switched = await switcher.handle(try request("switched"), captured: captured)
        log.check("PC44 changed selection during lookup denies delivery", !selected.isValid && switched == .failure(.denied))

        // Cancel the submitting task from the writer's separate lookup task.
        let input = try request("cancelled")
        let test = handler
        let submission = Task { @MainActor in await test.handle(input, captured: captured) }
        listing.duringLookup = { submission.cancel() }
        let cancelled = await submission.value
        listing.duringLookup = nil
        log.check("PC45 cancellation during lookup", submission.isCancelled && cancelled == .failure(.cancelled))

        let admitted = PhoneRequestValidity()
        writer.beforeDecisionPointForTesting = { admitted.revoke() }
        let late = HostPickerChoice(currentGrant: { admitted.isValid ? local : nil }, writer: writer)
        let refused = await late.handle(try request("decision"), captured: captured)
        writer.beforeDecisionPointForTesting = nil
        log.check("PC46 grant required at writer decision", !admitted.isValid && refused == .failure(.denied))

        let error = try V2.operation("error", initial, "openrouter", "lab/error", .high, .automatic)
        let unavailable = decoded(await submit(error), for: error)
        log.check("PC47 lookup diagnostics reduced to correlated unavailable", unavailable?.code == .unavailable)
        // The existing writer records admitted IDs even on failure. No
        // route, waiting intent or applied receipt may result from these.
        let journal = try SettingsPendingStore.read()
        log.check("PC48 admitted failures leave no selection or pending work",
                  journal.picker == nil && journal.slots.isEmpty && journal.attempts.isEmpty && owner.reconciles.isEmpty)
        log.check("PC49 admitted failures never write settings",
                  KeychainHelper._testWriteCount == writes && (try? KeychainHelper.strictSnapshot()) == store)
        log.check("PC50 no repeated lookup on interruption", listing.calls == 5)
    }

    private func pending(_ log: HostCheckLog, _ initial: PickerSnapshot, _ op: AssistantOperation, _ input: Data) async throws {
        let store = try KeychainHelper.strictSnapshot()
        let writes = KeychainHelper._testWriteCount
        let calls = listing.calls
        owner.busy = true
        let reply = await handler.handle(input, captured: grant.binding)
        let result = decoded(reply, for: op)
        let expected = #"{"v":2,"action":"pick","op_id":"wait","computer":"\#(Self.main)","target":\#(op.target.json.encoded()),"code":"pending"}"#
        log.check("PC51 exact compact correlated pending response",
                  result?.code == .pending && reply == .success(Data(expected.utf8)))
        guard let staged = try SettingsPendingStore.read().slots["ai"]?.staged, case .pick(let choice) = op.action
        else { throw HostPickerChoice.Failure.unavailable }
        log.check("PC52 only the complete app intent is staged",
                  staged.change.pickerIntent?.operation == op && staged.change.pickerIntent?.authority == .app
                  && staged.change.pickerIntent?.phone == nil && staged.change.writes.isEmpty && staged.change.deletes.isEmpty)
        let waiting = try snapshot()
        log.check("PC53 read reports pending choice alongside unchanged provider",
                  waiting.context == initial.context && waiting.active == "openai" && waiting.providers == initial.providers
                  && waiting.change?.status == .pending && waiting.change?.operationID == op.operationID
                  && waiting.change?.selection == choice.selection)
        let duplicate = await submit(op)
        let stillWaiting = try SettingsPendingStore.read()
        log.check("PC54 pending replay keeps one ticket without another lookup",
                  duplicate == reply && stillWaiting.slots["ai"]?.staged?.ticket == staged.ticket
                  && stillWaiting.stagedCategories == ["ai"] && listing.calls == calls + 1)
        let competing = try V2.operation("competing", initial, "openrouter", V2.other, .low, .automatic)
        let busy = decoded(await submit(competing), for: competing)
        log.check("PC55 competing operation receives busy", busy?.code == .busy && listing.calls == calls + 1)
        let blocked = await writer.applyStaged(category: "ai")
        log.check("PC56 busy owner cannot settle early",
                  blocked == nil && owner.reconciles.isEmpty && KeychainHelper._testWriteCount == writes
                  && (try? KeychainHelper.strictSnapshot()) == store)

        owner.busy = false
        let settled = await writer.applyStaged(category: "ai")
        let saved = try KeychainHelper.strictSnapshot()
        log.check("PC57 idle settlement revalidates the listing and applies one complete choice",
                  settled?.state == .applied && listing.calls == calls + 2
                  && saved[ProviderProfiles.activeProfileKey] == "openrouter" && saved[KeychainHelper.openRouterModelKey] == V2.other
                  && saved[KeychainHelper.openRouterReasoningEffortKey] == "xhigh"
                  && OpenRouterPinMap.effectivePin(saved, model: V2.other) == ["lab"])
        let current = try snapshot()
        let router = current.providers.first { $0.id == "openrouter" }
        log.check("PC58 read reports applied selection on a fresh basis",
                  current.context.basis != initial.context.basis && current.active == "openrouter"
                  && current.change?.status == .applied && current.change?.operationID == op.operationID
                  && current.change?.selection == choice.selection && router?.model == V2.other && router?.effort == .xhigh
                  && router?.models.first(where: { $0.id == V2.other })?.host == .company("lab"))
        let replay = decoded(await submit(op), for: op)
        log.check("PC59 settled replay wins over stale basis", replay?.code == .applied)
        let changed = try V2.operation(op.operationID, initial, "openrouter", V2.other, .low, .company("lab"))
        let conflict = decoded(await submit(changed), for: changed)
        log.check("PC60 same ID with changed payload conflicts", conflict?.code == .conflict)
        let old = try V2.operation("old", initial, "openrouter", V2.other, .xhigh, .company("lab"))
        let stale = decoded(await submit(old), for: old)
        log.check("PC61 new ID with old basis is stale", stale?.code == .stale)
        log.check("PC62 response cannot correlate to a different operation ID", replay?.matches(old) == false)
        let journal = try SettingsPendingStore.read()
        log.check("PC63 exactly one settlement and reconciliation",
                  journal.slots.values.allSatisfy(\.isEmpty) && journal.attempts.isEmpty && journal.lastResults.count == 1
                  && journal.lastResults.first?.ticket == staged.ticket && journal.lastResults.first?.state == "applied"
                  && owner.reconciles.count == 1 && owner.reconciles.first?.routeChanged == true)
        log.check("PC64 replay and refusals do not repeat settings effects",
                  listing.calls == calls + 2 && KeychainHelper._testWriteCount == writes + 1
                  && (try? KeychainHelper.strictSnapshot()) == saved)
    }

    private func immediate(_ log: HostCheckLog) async throws {
        let initial = try snapshot()
        let op = try V2.operation("now", initial, "openrouter", V2.original, .low, .company("together"))
        let writes = KeychainHelper._testWriteCount
        let calls = listing.calls
        let result = await submit(op)
        let applied = decoded(result, for: op)
        let saved = try KeychainHelper.strictSnapshot()
        log.check("PC65 immediate choice returns correlated applied",
                  applied?.code == .applied && owner.reconciles.count == 2 && listing.calls == calls + 1)
        log.check("PC66 immediate choice changes only the destination pin",
                  saved[KeychainHelper.openRouterModelKey] == V2.original && saved[KeychainHelper.openRouterReasoningEffortKey] == "low"
                  && OpenRouterPinMap.effectivePin(saved, model: V2.original) == ["together"]
                  && OpenRouterPinMap.effectivePin(saved, model: V2.other) == ["lab"])
        let retry = await submit(op)
        log.check("PC67 immediate replay never reapplies",
                  retry == result && listing.calls == calls + 1 && owner.reconciles.count == 2 && KeychainHelper._testWriteCount == writes + 1)
        let wire = String(decoding: (try? result.get()) ?? Data(), as: UTF8.self)
        log.check("PC68 no selection, settings, grant or private receipt fields on the wire",
                  !wire.isEmpty && !["fixture-", "api_key", "lab/", "basis", "ticket", "picker:", "callerID",
                                     "installationID", StoragePaths.configRoot.path].contains(where: { wire.contains($0) }))

        let lost = try V2.operation("handoff", snapshot(), "openrouter", V2.other, .high, .company("lab"))
        let kicks = owner.kicks
        let finished = LockedCounter()
        let checks = LockedCounter()
        let local = grant
        writer.duringReconciliationForTesting = { finished.increment() }
        let last = HostPickerChoice(currentGrant: {
            if finished.value > 0 {
                checks.increment()
                if checks.value == 2 { return nil }
            }
            return local
        }, writer: writer)
        let withheld = await last.handle(Data(lost.json.encoded().utf8), captured: local.binding)
        writer.duringReconciliationForTesting = nil
        log.check("PC69 withdrawal at final handoff suppresses the committed result",
                  finished.value == 1 && checks.value == 2 && withheld == .failure(.denied))
        log.check("PC70 lost response never redispatches",
                  owner.kicks == kicks + 1 && listing.calls == calls + 2
                  && owner.reconciles.count == 3 && KeychainHelper._testWriteCount == writes + 2)
        let recovered = decoded(await submit(lost), for: lost)
        log.check("PC71 independently authorized replay finds the original receipt",
                  recovered?.code == .applied && listing.calls == calls + 2 && owner.reconciles.count == 3)
        let current = try snapshot()
        let query = try PickerHostQuery(context: current.context, model: V2.original)
        let hosts = HostPickerListing(currentGrant: { local }, fetch: { [listing] model, key in
            await listing.fetch(model, key)
        })
        let bytes = try await hosts.handle(Data(query.json.encoded().utf8), captured: local.binding).get()
        let response = try PickerHosts(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 20_000))
        log.check("PC72 existing listing still reports the inactive model's pin",
                  response.query == query && response.model?.host == .company("together"))
        let afterListing = listing.calls

        // An independent synthetic key rotation makes the previously
        // innocuous ID private while the writer is awaiting the listing.
        let rotating = try V2.operation("fixture-rotated", current, "openrouter", V2.original, .low, .company("together"))
        var rotated = try KeychainHelper.strictSnapshot()
        rotated[KeychainHelper.openRouterApiKeyKey] = rotating.operationID
        listing.duringLookup = {
            try? KeychainHelper.save(key: KeychainHelper.openRouterApiKeyKey, value: rotating.operationID)
        }
        let withheldID = await submit(rotating)
        listing.duringLookup = nil
        log.check("PC73 a newly sensitive ID cannot appear even in a stale reply",
                  withheldID == .failure(.unavailable) && listing.calls == afterListing + 1
                  && (try? KeychainHelper.strictSnapshot()) == rotated && owner.reconciles.count == 3)
        allowed.revoke()
        let denied = decoded(await submit(lost), for: lost)
        log.check("PC74 installed service can deny even an existing receipt",
                  denied?.code == .revoked && listing.calls == afterListing + 1 && KeychainHelper._testWriteCount == writes + 3)
    }

    private static func checkCleanup(_ log: HostCheckLog, _ completed: Bool) {
        log.check("PC75 synthetic fixture completed and removed", completed && lab(log))
    }
}
