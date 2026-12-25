import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. Use a fresh main profile and synthetic listings.
@MainActor
enum HostContractPickerListing {
    private typealias Binding = HostPickerRead.Binding
    private typealias Grant = HostPickerRead.Grant
    private typealias Reply = Result<Data, HostPickerListing.Failure>
    private static let main = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    private static let other = "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
    private static let fixture = [
        KeychainHelper.llmProviderKey: "openrouter", KeychainHelper.openRouterApiKeyKey: "fixture-router",
        KeychainHelper.openRouterModelKey: HostContractPickerV2.original, KeychainHelper.openRouterReasoningEffortKey: "xhigh"
    ]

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
        for path in [KeychainHelper.secretStorePath, SettingsPendingStore.url.path, ReplacementEpoch.url.path] {
            guard lstat(path, &info) != 0, errno == ENOENT else { return false }
        }
        return true
    }

    static func run(_ log: HostCheckLog) async {
        let isolated = lab(log)
        log.check("PL01 private dev lab with fresh main settings", isolated)
        guard isolated else { return }
        let completed = (try? await withFixture(log)) != nil
        checkCleanup(log, completed)
    }

    private static func binding(_ id: String = "default", key: String = main) throws -> Binding {
        let target = try AssistantIdentity(id: id, generation: "one", key: LinkPublicKey(hex: key))
        return try Binding(installationID: "fixture-install", callerID: "fixture-caller",
                           scope: .init(computer: LinkPublicKey(hex: main), target: target))
    }

    private static func decoded(_ reply: Reply) -> PickerHosts? {
        guard let data = try? reply.get(),
              let hosts = try? PickerHosts(json: LinkJSON.parse(bytes: Array(data), maximumBytes: 20_000)),
              data == Data(hosts.json.encoded().utf8) else { return nil }
        return hosts
    }

    private static func success(_ log: HostCheckLog, _ grant: Grant, _ query: PickerHostQuery,
                                _ snapshot: PickerSnapshot) async throws {
        let target = #"{"id":"default","generation":"one","key":"\#(main)"}"#
        let text = #"{"v":2,"computer":"\#(main)","target":\#(target),"basis":"\#(query.context.basis)","model":"lab/proposed"}"#
        let input = Data(text.utf8)
        log.check("PL02 compact local proposal matches the inner query", input == Data(query.json.encoded().utf8))
        let calls = LockedCounter()
        let handler = HostPickerListing(currentGrant: { grant }, fetch: { model, key in
            calls.increment()
            guard model == "lab/proposed", key == "fixture-router" else { return nil }
            return HostContractPickerV2.endpoints(["fireworks", "together", "lab", "lab", "auto"])
        })
        let reply = await handler.handle(input, captured: grant.binding)
        let listing = decoded(reply)
        let router = snapshot.providers.first { $0.id == "openrouter" }
        let rows = try ["fireworks", "together", "lab"].map { try PickerHosts.Row(slug: $0, name: $0, degraded: false) }
        log.check("PL03 fetch once for the proposal absent from the saved menu",
                  calls.value == 1 && router?.model == "lab/original" && router?.models.contains(where: { $0.id == query.model }) == false
                  && listing?.model?.id == query.model)
        log.check("PL04 exact compact typed listing preserves query and offerable rows",
                  listing?.query == query && listing?.failure == nil && listing?.model?.host == .automatic
                  && listing?.rows == rows)
        let wire = String(decoding: (try? reply.get()) ?? Data(), as: UTF8.self)
        log.check("PL05 no private settings or local grant fields",
                  !wire.isEmpty && !["fixture-", "api_key", "installationID", "callerID", "features", "lab/original",
                                     StoragePaths.configRoot.path].contains(where: { wire.contains($0) }))

        let saved = try PickerHostQuery(context: query.context, model: HostContractPickerV2.original)
        let savedHandler = HostPickerListing(currentGrant: { grant }, fetch: { model, _ in
            guard model == "lab/original" else { return nil }
            return HostContractPickerV2.endpoints(["lab"])
        })
        let savedReply = await savedHandler.handle(Data(saved.json.encoded().utf8), captured: grant.binding)
        let savedListing = decoded(savedReply)
        log.check("PL06 saved model uses its own metadata and fresh rows",
                  savedListing?.query == saved && savedListing?.model == router?.models.first(where: { $0.id == saved.model })
                  && savedListing?.rows.map(\.slug) == ["lab"])
    }

    private static func beforeLookup(_ input: Data, _ captured: Binding, _ expected: HostPickerListing.Failure) async -> Bool {
        let lookups = LockedCounter()
        let fetches = LockedCounter()
        let handler = HostPickerListing(currentGrant: { lookups.increment(); return nil },
                                        fetch: { _, _ in fetches.increment(); return nil })
        let reply = await handler.handle(input, captured: captured)
        return reply == .failure(expected) && lookups.value == 0 && fetches.value == 0
    }

    private static func boundaries(_ log: HostCheckLog, _ grant: Grant, _ query: PickerHostQuery) async throws {
        func escaped(_ value: String) -> String {
            value.utf8.map { "\\u00" + String($0, radix: 16) }.joined()
        }
        let basis = query.context.basis
        let expanded = query.json.encoded().replacingOccurrences(of: main, with: escaped(main))
            .replacingOccurrences(of: basis, with: escaped(basis))
            .replacingOccurrences(of: query.model, with: "lab/")
        let padding = 2_048 - expanded.utf8.count
        let fill = String(repeating: #"\u0067"#, count: padding / 6) + String(repeating: "g", count: padding % 6)
        func boundary(_ tail: String) -> Data {
            Data(expanded.replacingOccurrences(of: "lab/", with: "lab/" + fill + tail).utf8)
        }
        let limit = boundary("")
        let model = "lab/" + String(repeating: "g", count: padding / 6 + padding % 6)
        let expected = try PickerHostQuery(context: query.context, model: model)
        let handler = HostPickerListing(currentGrant: { grant }, fetch: { _, _ in HostContractPickerV2.endpoints(["lab"]) })
        let result = decoded(await handler.handle(limit, captured: grant.binding))
        log.check("PL07 escaped compact query at 2048 bytes",
                  limit.count == 2_048 && result?.query == expected && result?.model?.id == model)
        let over = boundary("s")
        let refused = await beforeLookup(over, grant.binding, .invalid)
        let parsed = try? PickerHostQuery(json: LinkJSON.parse(bytes: Array(over), maximumBytes: 2_049))
        log.check("PL08 valid shape at 2049 bytes refused before lookup",
                  over.count == 2_049 && parsed?.model == model + "s" && refused)
    }

    private static func malformed(_ log: HostCheckLog, _ captured: Binding, _ query: PickerHostQuery) async {
        let text = query.json.encoded()
        func invalid(_ part: String, _ replacement: String) async -> Bool {
            let changed = text.replacingOccurrences(of: part, with: replacement)
            guard changed != text else { return false }
            return await beforeLookup(Data(changed.utf8), captured, .invalid)
        }
        let version = #""v":2"#
        let key = #","key":"\#(main)""#
        log.check("PL09 duplicate version", await invalid(version, version + "," + version))
        log.check("PL10 escaped duplicate model", await invalid(version, version + #","m\u006fdel":"lab/proposed""#))
        log.check("PL11 duplicate nested key", await invalid(key, key + key))
        log.check("PL12 fractional version", await invalid(version, #""v":2.0"#))
        log.check("PL13 exponential version", await invalid(version, #""v":2e0"#))
        log.check("PL14 boolean version", await invalid(version, #""v":true"#))
        log.check("PL15 string version", await invalid(version, #""v":"2""#))
        log.check("PL16 wrong integer version", await invalid(version, #""v":1"#))
        log.check("PL17 missing model", await invalid(#","model":"lab/proposed""#, ""))
        log.check("PL18 missing basis", await invalid(#","basis":"\#(query.context.basis)""#, ""))
        log.check("PL19 malformed basis", await invalid(query.context.basis, "abc"))
        log.check("PL20 empty model", await invalid(query.model, ""))
        log.check("PL21 extra local trust field", await invalid(version, version + #","callerID":"fixture-private""#))
        log.check("PL22 extra target field", await invalid(key, key + #","name":"fixture-private""#))
        log.check("PL23 missing main key", await invalid(key, ""))
        let unkeyed = text.replacingOccurrences(of: "default", with: "side").replacingOccurrences(of: key, with: "")
        log.check("PL24 unkeyed extra cannot match", await beforeLookup(Data(unkeyed.utf8), captured, .invalid))
        log.check("PL25 internal whitespace", await invalid(version, #""v": 2"#))
        log.check("PL26 trailing newline", await beforeLookup(Data((text + "\n").utf8), captured, .invalid))
        log.check("PL27 trailing document", await beforeLookup(Data((text + text).utf8), captured, .invalid))
        log.check("PL28 invalid UTF-8", await beforeLookup(Data([0xff]) + Data(text.utf8), captured, .invalid))
        log.check("PL29 outer envelope", await beforeLookup(Data(#"{"host_query":\#(text)}"#.utf8), captured, .invalid))
    }

    private static func admission(_ log: HostCheckLog, _ grant: Grant, _ query: PickerHostQuery) async throws {
        let captured = grant.binding
        let text = query.json.encoded()
        let input = Data(text.utf8)
        let side = try binding("side", key: other)
        let sibling = text.replacingOccurrences(of: "default", with: "side")
            .replacingOccurrences(of: #""key":"\#(main)""#, with: #""key":"\#(other)""#)
        let foreign = text.replacingOccurrences(of: main, with: other)
        let changed = text.replacingOccurrences(of: "one", with: "One")
        log.check("PL30 foreign computer before lookup", await beforeLookup(Data(foreign.utf8), captured, .denied))
        log.check("PL31 different generation before lookup", await beforeLookup(Data(changed.utf8), captured, .denied))
        log.check("PL32 sibling before lookup", await beforeLookup(Data(sibling.utf8), captured, .denied))
        let wrongKey = sibling.replacingOccurrences(of: other, with: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        log.check("PL33 different assistant key before lookup", await beforeLookup(Data(wrongKey.utf8), side, .denied))

        func refused(_ reason: HostPickerListing.Failure, bytes: Data, local: Binding,
                     resolve: @escaping @Sendable () throws -> Grant?) async -> Bool {
            let fetches = LockedCounter()
            let handler = HostPickerListing(currentGrant: resolve, fetch: { _, _ in fetches.increment(); return nil })
            let reply = await handler.handle(bytes, captured: local)
            return reply == .failure(reason) && fetches.value == 0
        }
        let otherGrant = Grant(binding: side, features: grant.features)
        log.check("PL34 matching sibling grant cannot select another profile",
                  await refused(.denied, bytes: Data(sibling.utf8), local: side) { otherGrant })
        log.check("PL35 missing grant", await refused(.denied, bytes: input, local: captured) { nil })
        log.check("PL36 missing picker feature", await refused(.unsupported, bytes: input, local: captured) {
            Grant(binding: captured, features: ["computer_v1", "route_picker_v1"])
        })
        log.check("PL37 missing computer feature", await refused(.unsupported, bytes: input, local: captured) {
            Grant(binding: captured, features: ["picker_v2"])
        })
        let caller = Binding(installationID: captured.installationID, callerID: "different", scope: captured.scope)
        let install = Binding(installationID: "different", callerID: captured.callerID, scope: captured.scope)
        log.check("PL38 changed caller", await refused(.denied, bytes: input, local: caller) { grant })
        log.check("PL39 changed installation", await refused(.denied, bytes: input, local: install) { grant })
        log.check("PL40 no resolver diagnostics", await refused(.unavailable, bytes: input, local: captured) {
            throw SettingsPendingStore.Damaged(description: "fixture-private")
        })
        log.check("PL41 resolver cancellation", await refused(.cancelled, bytes: input, local: captured) {
            throw CancellationError()
        })
        let suspect = try PickerHostQuery(context: query.context, model: "sk-accidental")
        log.check("PL42 suspected key gets no echo or fetch",
                  await refused(.unavailable, bytes: Data(suspect.json.encoded().utf8), local: captured) { grant })
        let secret = try PickerHostQuery(context: query.context, model: "fixture-router")
        log.check("PL43 stored synthetic key gets no echo or fetch",
                  await refused(.unavailable, bytes: Data(secret.json.encoded().utf8), local: captured) { grant })
    }

    private static func outcomes(_ log: HostCheckLog, _ grant: Grant, _ query: PickerHostQuery) async throws {
        func failure(_ request: PickerHostQuery, _ expected: PickerHosts.Failure, calls: Int,
                     answer: PhoneStateSnapshot.ListingFetch) async -> Bool {
            let fetches = LockedCounter()
            let handler = HostPickerListing(currentGrant: { grant }, fetch: { _, _ in fetches.increment(); return answer })
            let reply = await handler.handle(Data(request.json.encoded().utf8), captured: grant.binding)
            return decoded(reply) == PickerHosts(query: request, failure: expected) && fetches.value == calls
        }
        let context = query.context
        let stale = try PickerBasis(computer: context.computer, target: context.target, basis: String(repeating: "a", count: 64))
        let old = try PickerHostQuery(context: stale, model: query.model)
        let invalid = try PickerHostQuery(context: context, model: "../path")
        log.check("PL44 stale basis returned without fetch", await failure(old, .stale, calls: 0, answer: .timeout))
        log.check("PL45 invalid path returned without fetch", await failure(invalid, .invalid, calls: 0, answer: .timeout))
        log.check("PL46 typed timeout", await failure(query, .timeout, calls: 1, answer: .timeout))
        log.check("PL47 upstream diagnostics excluded",
                  await failure(query, .unavailable, calls: 1, answer: .failed("upstream-private")))
        log.check("PL48 empty upstream response unavailable", await failure(query, .unavailable, calls: 1, answer: .ok([])))
        log.check("PL49 sensitive host data withheld",
                  await failure(query, .unavailable, calls: 1, answer: HostContractPickerV2.endpoints(["fixture-router"])))
        let filtered = HostPickerListing(currentGrant: { grant }, fetch: { _, _ in HostContractPickerV2.endpoints(["auto"]) })
        let empty = decoded(await filtered.handle(Data(query.json.encoded().utf8), captured: grant.binding))
        log.check("PL50 successful listing without offerable rows keeps model",
                  empty?.query == query && empty?.failure == nil && empty?.model?.id == query.model && empty?.rows == [])
    }

    private static func suspended(_ log: HostCheckLog, _ grant: Grant, _ query: PickerHostQuery) async throws {
        let input = Data(query.json.encoded().utf8)
        let captured = grant.binding
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await beforeLookup(input, captured, .cancelled)
        }.value
        log.check("PL51 cancelled before lookup", cancelled)

        let late = HostPickerListing(currentGrant: { grant }, fetch: { _, _ in
            await Task.yield()
            withUnsafeCurrentTask { $0?.cancel() }
            return HostContractPickerV2.endpoints(["lab"])
        })
        let interrupted = await Task { @MainActor in await late.handle(input, captured: captured) }.value
        log.check("PL52 cancellation during fetch discards rows", interrupted == .failure(.cancelled))

        let valid = PhoneRequestValidity()
        let revoked = HostPickerListing(currentGrant: { valid.isValid ? grant : nil }, fetch: { _, _ in
            await Task.yield()
            valid.revoke()
            return HostContractPickerV2.endpoints(["lab"])
        })
        let lost = await revoked.handle(input, captured: captured)
        log.check("PL53 grant lost during fetch denies delivery", !valid.isValid && lost == .failure(.denied))

        let selected = PhoneRequestValidity()
        let sibling = Grant(binding: try binding("side", key: other), features: grant.features)
        let moved = HostPickerListing(currentGrant: { selected.isValid ? grant : sibling }, fetch: { _, _ in
            await Task.yield()
            selected.revoke()
            return .timeout
        })
        let switched = await moved.handle(input, captured: captured)
        log.check("PL54 changed selected assistant discards even a typed failure",
                  !selected.isValid && switched == .failure(.denied))

        let fetched = LockedCounter()
        let checks = LockedCounter()
        let transient = HostPickerListing(currentGrant: {
            if fetched.value > 0 {
                checks.increment()
                if checks.value == 1 { return nil }
            }
            return grant
        }, fetch: { _, _ in
            await Task.yield()
            fetched.increment()
            return HostContractPickerV2.endpoints(["lab"])
        })
        let dropped = await transient.handle(input, captured: captured)
        log.check("PL55 transient scope loss cannot become public stale", checks.value > 0 && dropped == .failure(.denied))

        // After the fetch the service validates scope and grant twice.
        // Withdraw only at the subsequent check on the encoded result.
        let delivered = LockedCounter()
        let reads = LockedCounter()
        let last = HostPickerListing(currentGrant: {
            if delivered.value > 0 {
                reads.increment()
                if reads.value > 4 { return nil }
            }
            return grant
        }, fetch: { _, _ in
            delivered.increment()
            return HostContractPickerV2.endpoints(["lab"])
        })
        let withheld = await last.handle(input, captured: captured)
        log.check("PL56 revoked at final handoff", reads.value == 5 && withheld == .failure(.denied))
    }

    private static func withFixture(_ log: HostCheckLog) async throws {
        let config = StoragePaths.configRoot
        let base = config.deletingLastPathComponent()
        let createdBase = mkdir(base.path, 0o700) == 0
        defer { if createdBase { _ = rmdir(base.path) } }
        let createdConfig = mkdir(config.path, 0o700) == 0
        defer { if createdConfig { _ = rmdir(config.path) } }
        let file = HostStoredState.settingsFile
        try JSONEncoder().encode(fixture).write(to: file, options: .withoutOverwriting)
        defer { _ = unlink(file.path) }
        let roots = [base.path, StoragePaths.dataRoot.deletingLastPathComponent().path]
        let before = HostContractLab.treeFingerprint(roots)
        let writes = KeychainHelper._testWriteCount
        let captured = try binding()
        let grant = Grant(binding: captured, features: ["computer_v1", "picker_v2"])
        let snapshot = try PickerService.project(fixture, scope: captured.scope, epoch: 0).snapshot
        let query = try PickerHostQuery(context: snapshot.context, model: HostContractPickerV2.other)
        try await success(log, grant, query, snapshot)
        try await boundaries(log, grant, query)
        await malformed(log, captured, query)
        try await admission(log, grant, query)
        try await outcomes(log, grant, query)
        try await suspended(log, grant, query)

        let read = HostPickerRequest(currentGrant: { grant })
        let request = #"{"v":2,"computer":"\#(main)","target":{"id":"default","generation":"one","key":"\#(main)"}}"#
        log.check("PL57 existing read route retains exact saved snapshot",
                  read.handle(Data(request.utf8), captured: captured) == .success(Data(snapshot.json.encoded().utf8)))
        log.check("PL58 existing read route still rejects listing input",
                  read.handle(Data(query.json.encoded().utf8), captured: captured) == .failure(.invalid))
        log.check("PL59 reads and refusals leave settings and pending storage untouched",
                  !before.isEmpty && before == HostContractLab.treeFingerprint(roots)
                  && writes == KeychainHelper._testWriteCount && AssistantProfile.isDefault)

        // Simulate an independent edit of the synthetic selection while
        // the injected fetch is away. Only that edit may survive.
        var changed = fixture
        changed[KeychainHelper.openRouterModelKey] = "lab/replacement"
        let replacement = try JSONEncoder().encode(changed)
        let edited = HostPickerListing(currentGrant: { grant }, fetch: { _, _ in
            await Task.yield()
            do { try replacement.write(to: file, options: .atomic) }
            catch { return nil }
            return HostContractPickerV2.endpoints(["lab"])
        })
        let reply = await edited.handle(Data(query.json.encoded().utf8), captured: captured)
        log.check("PL60 changed saved selection during fetch invalidates listing",
                  decoded(reply) == PickerHosts(query: query, failure: .stale)
                  && (try? Data(contentsOf: file)) == replacement && writes == KeychainHelper._testWriteCount)
    }

    private static func checkCleanup(_ log: HostCheckLog, _ completed: Bool) {
        log.check("PL61 synthetic fixture completed and removed", completed && lab(log))
    }
}
