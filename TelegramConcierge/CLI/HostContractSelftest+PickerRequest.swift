import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. Use a fresh main profile under the host lab sentinel.
@MainActor
enum HostContractPickerRequest {
    private typealias Binding = HostPickerRead.Binding
    private typealias Grant = HostPickerRead.Grant
    private static let main = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    private static let other = "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
    private static let third = "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9"
    private static let features: Set<String> = ["computer_v1", "picker_v2"]
    private static let fixture = [
        KeychainHelper.llmProviderKey: "openrouter", KeychainHelper.openRouterApiKeyKey: "fixture-router",
        KeychainHelper.openRouterModelKey: "lab/current", KeychainHelper.openRouterReasoningEffortKey: "xhigh"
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

    static func run(_ log: HostCheckLog) {
        let isolated = lab(log)
        log.check("PR01 private dev lab with fresh main settings", isolated)
        guard isolated else { return }
        let completed = (try? withFixture(log)) != nil
        checkCleanup(log, completed)
    }

    private static func binding(_ id: String = "default", generation: String = "one", key: String = main) throws -> Binding {
        let target = try AssistantIdentity(id: id, generation: generation, key: LinkPublicKey(hex: key))
        return try Binding(installationID: "fixture-install", callerID: "fixture-caller",
                           scope: .init(computer: LinkPublicKey(hex: main), target: target))
    }

    private static var request: String {
        #"{"v":2,"computer":"\#(main)","target":{"id":"default","generation":"one","key":"\#(main)"}}"#
    }

    private static func success(_ log: HostCheckLog, _ captured: Binding, _ input: Data) throws {
        let grant = Grant(binding: captured, features: features)
        let handler = HostPickerRequest(currentGrant: { grant })
        let expected = try PickerService.project(fixture, scope: captured.scope, epoch: 0).snapshot
        let result = handler.handle(input, captured: captured)
        let bytes = (try? result.get()) ?? Data()
        let direct = try? HostPickerRead(currentGrant: { grant }).read(captured).get()
        let decoded = try? PickerSnapshot(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 20_000))
        log.check("PR02 exact compact inner bytes and typed round trip",
                  bytes == direct && bytes == Data(expected.json.encoded().utf8) && decoded == expected)
        let text = String(decoding: bytes, as: UTF8.self)
        log.check("PR03 legacy route projected without private settings or caller data",
                  decoded?.context.target == captured.scope.target && decoded?.active == "openrouter"
                  && decoded?.providers.first?.model == "lab/current" && decoded?.providers.first?.effort == .xhigh
                  && decoded?.change == nil && !text.contains("fixture-") && !text.contains("api_key"))
        let caps = SetupAPICore.capabilities
        log.check("PR04 legacy picker remains the only advertised picker",
                  caps.contains("route_picker_v1") && !caps.contains("picker_v2") && !caps.contains("computer_v1"))

        // 72 bytes of framing, two escaped 64-byte keys, 30 escaped
        // generation characters and four literal characters total 1024.
        let escaped = main.utf8.map { "\\u00" + String($0, radix: 16) }.joined()
        let expanded = request.replacingOccurrences(of: main, with: escaped)
        func boundary(_ suffix: String) -> Data {
            let token = String(repeating: #"\u0067"#, count: 30) + suffix
            return Data(expanded.replacingOccurrences(of: "one", with: token).utf8)
        }
        let prefix = String(repeating: "g", count: 30)
        let row = try binding(generation: prefix + "tail")
        let local = Grant(binding: row, features: features)
        let snapshot = try PickerService.project(fixture, scope: row.scope, epoch: 0).snapshot
        let limit = boundary("tail")
        let response = HostPickerRequest(currentGrant: { local }).handle(limit, captured: row)
        log.check("PR05 valid compact request at 1024 bytes",
                  limit.count == 1024 && response == .success(Data(snapshot.json.encoded().utf8)))
        let over = boundary("tails")
        let longer = try binding(generation: prefix + "tails")
        let calls = LockedCounter()
        let oversized = HostPickerRequest(currentGrant: { calls.increment(); return nil }).handle(over, captured: longer)
        log.check("PR06 valid shape at 1025 bytes refused before lookup",
                  over.count == 1025 && oversized == .failure(.invalid) && calls.value == 0)
    }

    private static func mismatches(_ log: HostCheckLog, _ captured: Binding) throws {
        func denied(_ text: String, _ local: Binding) -> Bool {
            let calls = LockedCounter()
            let handler = HostPickerRequest(currentGrant: { calls.increment(); return nil })
            return handler.handle(Data(text.utf8), captured: local) == .failure(.denied) && calls.value == 0
        }
        let side = request.replacingOccurrences(of: "default", with: "side")
        let sibling = side.replacingOccurrences(of: #""key":"\#(main)""#, with: #""key":"\#(other)""#)
        let local = try binding("side", key: other)
        log.check("PR07 unknown sibling refused before lookup", denied(sibling, captured))
        log.check("PR08 different row ID with the same keys", denied(sibling.replacingOccurrences(of: "side", with: "lost"), local))
        log.check("PR09 generation is case sensitive", denied(request.replacingOccurrences(of: "one", with: "One"), captured))
        log.check("PR10 wrong computer key", denied(sibling.replacingOccurrences(of: main, with: third), local))
        log.check("PR11 wrong assistant key", denied(sibling.replacingOccurrences(of: other, with: third), local))
        log.check("PR12 matching extra cannot use the main key", denied(side, try binding("side")))
        let wrong = request.replacingOccurrences(of: #""key":"\#(main)""#, with: #""key":"\#(other)""#)
        log.check("PR13 matching main cannot use a different key", denied(wrong, try binding(key: other)))
        let grant = Grant(binding: local, features: features)
        let calls = LockedCounter()
        let reader = HostPickerRequest(currentGrant: { calls.increment(); return grant })
        log.check("PR14 matching sibling grant cannot select another profile",
                  reader.handle(Data(sibling.utf8), captured: local) == .failure(.denied) && calls.value > 0)
    }

    private static func malformed(_ log: HostCheckLog, _ captured: Binding) {
        func invalid(_ bytes: Data) -> Bool {
            let calls = LockedCounter()
            let handler = HostPickerRequest(currentGrant: { calls.increment(); return nil })
            return handler.handle(bytes, captured: captured) == .failure(.invalid) && calls.value == 0
        }
        func replacing(_ part: String, _ replacement: String) -> Bool {
            let changed = request.replacingOccurrences(of: part, with: replacement)
            return changed != request && invalid(Data(changed.utf8))
        }
        let version = #""v":2"#
        let key = #","key":"\#(main)""#
        log.check("PR15 duplicate version", replacing(version, version + "," + version))
        log.check("PR16 escaped duplicate version", replacing(version, #""v":2,"\u0076":2"#))
        log.check("PR17 escaped duplicate target field", replacing(key, key + #","k\u0065y":"\#(main)""#))
        log.check("PR18 integer version two only", ["2.0", "2e0", "2.5", "true", #""2""#, "1"].allSatisfy {
            replacing(":2,", ":" + $0 + ",")
        })
        log.check("PR19 missing version or computer", replacing(version + ",", "") && replacing(#""computer":"\#(main)","#, ""))
        log.check("PR20 missing target", invalid(Data(#"{"v":2,"computer":"\#(main)"}"#.utf8)))
        log.check("PR21 missing target fields", replacing(#""id":"default","#, "") && replacing(#""generation":"one","#, ""))
        log.check("PR22 unkeyed extra is never a wildcard",
                  invalid(Data(request.replacingOccurrences(of: "default", with: "side").replacingOccurrences(of: key, with: "").utf8)))
        log.check("PR23 invalid identity or public key",
                  replacing("default", "all") && replacing("one", "!") && replacing(key, #","key":"bad""#)
                  && replacing(#""computer":"\#(main)""#, #""computer":"\#(main.uppercased())""#))
        log.check("PR24 caller and trust fields rejected", ["installationID", "callerID", "authority", "trust"].allSatisfy {
            replacing(version, version + #","\#($0)":"fixture-private""#)
        })
        log.check("PR25 extra target data rejected", replacing(key, key + #","name":"fixture-private""#))
        log.check("PR26 malformed or non-object input",
                  invalid(Data()) && invalid(Data(request.dropLast().utf8)) && invalid(Data("[]".utf8)))
        log.check("PR27 invalid UTF-8", invalid(Data([0xff]) + Data(request.utf8)))
        log.check("PR28 multiple documents or trailing bytes",
                  invalid(Data((request + request).utf8)) && invalid(Data((request + "!").utf8)))
        log.check("PR29 compact object only", replacing(":2,", ": 2,") && invalid(Data((request + "\n").utf8)))
        log.check("PR30 main key cannot be missing or null", replacing(key, "") && replacing(key, #","key":null"#))
        log.check("PR31 target must be an object", invalid(Data(#"{"v":2,"computer":"\#(main)","target":null}"#.utf8)))
    }

    private static func admission(_ log: HostCheckLog, _ captured: Binding, _ input: Data) throws {
        let grant = Grant(binding: captured, features: features)
        func refused(_ failure: HostPickerRequest.Failure, _ resolve: @escaping @Sendable () throws -> Grant?) -> Bool {
            HostPickerRequest(currentGrant: resolve).handle(input, captured: captured) == .failure(failure)
        }
        log.check("PR32 no current grant", refused(.denied) { nil })
        log.check("PR33 legacy capability cannot opt in", refused(.unsupported) {
            Grant(binding: captured, features: ["computer_v1", "route_picker_v1"])
        })
        log.check("PR34 computer capability is required", refused(.unsupported) {
            Grant(binding: captured, features: ["picker_v2"])
        })
        let next = try binding(generation: "replacement")
        log.check("PR35 captured generation lost", refused(.denied) { Grant(binding: next, features: grant.features) })
        let caller = Binding(installationID: captured.installationID, callerID: "different", scope: captured.scope)
        let install = Binding(installationID: "different", callerID: captured.callerID, scope: captured.scope)
        log.check("PR36 replaced caller", refused(.denied) { Grant(binding: caller, features: grant.features) })
        log.check("PR37 replaced installation", refused(.denied) { Grant(binding: install, features: grant.features) })
        // Admission and both service checks succeed. Revoke at delivery.
        let reads = LockedCounter()
        log.check("PR38 grant revoked after projection discards the response", refused(.denied) {
            reads.increment()
            return reads.value <= 5 ? grant : nil
        } && reads.value > 5)
        log.check("PR39 resolver diagnostics never escape", refused(.unavailable) {
            throw SettingsPendingStore.Damaged(description: "fixture-private-" + captured.callerID)
        })
        log.check("PR40 cancellation returns only its category", refused(.cancelled) { throw CancellationError() })
    }

    private static func withFixture(_ log: HostCheckLog) throws {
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
        let input = Data(request.utf8)
        try success(log, captured, input)
        try mismatches(log, captured)
        malformed(log, captured)
        try admission(log, captured, input)
        log.check("PR41 reads and refusals leave legacy settings and pending storage untouched",
                  !before.isEmpty && before == HostContractLab.treeFingerprint(roots)
                  && writes == KeychainHelper._testWriteCount && AssistantProfile.isDefault)
    }

    private static func checkCleanup(_ log: HostCheckLog, _ completed: Bool) {
        log.check("PR42 synthetic fixture completed and removed", completed && lab(log))
    }
}
