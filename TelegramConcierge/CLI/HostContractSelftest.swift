import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Hidden test of the host contract: the app-socket requests `host_status`,
/// `quit` and `quit_cancel`, the intent file and the exit record, the
/// recorded tool folders, `setup-api discover`, the keep-awake setting and
/// its read-back, `setup-api telegram-pair`, the independent start of
/// the supervisor for other assistants, and the landing folder and other
/// folders macOS guards with a privacy prompt.
///
/// Every group runs in a child process of its own with fresh temporary
/// roots (short, under /tmp: the socket path is capped), so no group sees
/// another's state and none can touch a real install. Groups that need a
/// real daemon start one from this same binary, under the same private
/// roots.
///
///   briglia __host-contract-selftest                 every group
///   briglia __host-contract-selftest --only quit     one group
struct HostContractSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__host-contract-selftest",
        abstract: "Internal: verify the host contract (quit, intent, exit record, discover, keep-awake, pairing).",
        shouldDisplay: false
    )

    @Option(name: .customLong("only"), help: .hidden)
    var only: String?

    /// Internal: run one group in this process (the roots are already set).
    @Option(name: .customLong("group"), help: .hidden)
    var group: String?

    /// Internal: a stand-in role for another group's child process.
    @Option(name: .customLong("role"), help: .hidden)
    var role: String?

    @Argument(parsing: .remaining, help: .hidden)
    var extra: [String] = []

    static let groups = ["units", "quit", "socket", "discover", "keepawake", "telegram-pair", "daemon", "daemon-more", "supervisor", "landing",
                         "host-picker-read",
                         "provider-ops", "route-picker", "route-status", "key-rule", "removal-guards", "responder", "developer-tools"]

    func run() async throws {
        AdaCLI.prepareIO()
        if let role {
            #if os(macOS)
            if role == "update-parent", adaCLIVersion.hasSuffix("-dev") {
                guard HostContractSocket.signedParent() else { throw ExitCode(1) }
                try HostContractSocket.signedRunner()
                return
            }
            #endif
            await HostContractRoles.run(role, extra)
            return
        }
        if let group {
            let log = HostCheckLog()
            await Self.runGroup(group, log)
            if log.passed == 0 && log.failures == 0 {
                log.check("\(group) ran no host contract checks", false)
            }
            print(log.failures == 0 ? "All \(log.passed) host contract checks passed (\(group))"
                                    : "\(log.failures) of \(log.passed + log.failures) host contract checks FAILED (\(group))")
            throw ExitCode(log.failures == 0 ? 0 : 1)
        }
        let wanted = only.map { [$0] } ?? Self.groups
        guard wanted.allSatisfy(Self.groups.contains) else {
            print("✖ unknown group; expected one of: \(Self.groups.joined(separator: ", "))")
            throw ExitCode(64)
        }
        var failed: [String] = []
        for name in wanted {
            let root = "/tmp/bhc-\(UUID().uuidString.prefix(8))"
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: root) }
            let environment = HostContractLab.cleanEnvironment(root: root)
            let result = HostContractLab.run([HostContractLab.selfPath, "__host-contract-selftest", "--group", name],
                                             environment: environment, timeout: 660, passThrough: true)
            // A group that ended without its summary did not finish.
            if result.status != 0 || !result.output.contains("host contract checks passed (\(name))") { failed.append(name) }
        }
        print(failed.isEmpty ? "RESULT: host contract selftest passed (\(wanted.count) group\(wanted.count == 1 ? "" : "s"))"
                             : "RESULT: FAIL (\(failed.joined(separator: ", ")))")
        throw ExitCode(failed.isEmpty ? 0 : 1)
    }

    static func runGroup(_ name: String, _ log: HostCheckLog) async {
        let watchdog = Task.detached {
            try? await Task.sleep(nanoseconds: 640_000_000_000)
            if !Task.isCancelled {
                print("✖ WATCHDOG: host contract group \(name) exceeded 640 s; aborting")
                Foundation.exit(3)
            }
        }
        defer { watchdog.cancel() }
        switch name {
        case "units":
            HostContractUnits.run(log)
            HostContractPlacement.run(log)
        case "quit": await HostContractQuit.run(log)
        case "socket": await HostContractSocket.run(log)
        case "discover": await HostContractDiscover.run(log)
        case "legacy-provider": await HostContractLegacyProvider.run(log)
        case "keepawake": await HostContractKeepAwake.run(log)
        case "telegram-pair": await HostContractPairing.run(log)
        case "daemon": await HostContractDaemon.run(log)
        case "daemon-more": await HostContractDaemon.runSecond(log)
        case "supervisor": HostContractSupervisor.run(log)
        case "landing": await HostContractLanding.run(log)
        case "host-picker-read": await HostContractPickerRead.run(log)
        case "picker-request": await HostContractPickerRequest.run(log)
        case "picker-listing": await HostContractPickerListing.run(log)
        case "picker-choice": await HostContractPickerChoice.run(log)
        #if os(macOS) && SWIFT_PACKAGE
        case "local-extra-picker": await HostContractLocalExtraPicker.run(log)
        #endif
        case "picker-owner": await HostContractPickerOwner.run(log)
        case "picker-attachment": await HostContractPickerAttachment.run(log)
        case "display-roster": await HostContractDisplayRoster.run(log)
        case "display-offer": await HostContractDisplayOffer.run(log)
        case "display-activity": await HostContractDisplayActivity.run(log)
        #if os(macOS)
        case "display-activity-socket": HostContractActivitySocket.run(log)
        #endif
        case "picker-restart": await HostContractPickerRestart.run(log)
        case "work-choice": await HostContractWorkChoice.run(log)
        case "provider-ops": await HostContractProviderOps.run(log)
        case "route-picker":
            await HostContractRoutePicker.run(log)
            await HostContractPickerV2.run(log)
        case "route-status": await HostContractRoutePicker.runStatus(log)
        case "key-rule": await HostContractKeyRule.run(log)
        case "removal-guards": await HostContractRemovalGuards.run(log)
        case "responder": await HostContractResponder.run(log)
        case "developer-tools": HostContractDeveloperTools.run(log)
        default: log.check("known group \(name)", false)
        }
    }
}

final class HostCheckLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var passed = 0
    private(set) var failures = 0

    func check(_ label: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        lock.lock(); defer { lock.unlock() }
        if ok { passed += 1; print("✔ \(label)") } else {
            failures += 1
            let d = detail()
            print("✖ \(label)\(d.isEmpty ? "" : " — \(d)")")
        }
    }
}

/// Child processes, files and waits for the groups.
enum HostContractLab {
    struct Result { var status: Int32; var output: String }

    /// The environment of a lab child: private roots, no variable of the
    /// product or of a host.
    static func cleanEnvironment(root: String) -> [String: String] {
        // (The package-manager guard of a guarded run stays in force.)
        var environment = ProcessInfo.processInfo.environment.filter {
            (!$0.key.hasPrefix("BRIGLIA_") && !$0.key.hasPrefix("ADA_")) || $0.key == "BRIGLIA_PACK_TEST_SHIMS"
        }
        environment["XDG_CONFIG_HOME"] = root + "/c"
        environment["XDG_DATA_HOME"] = root + "/d"
        environment["TMPDIR"] = root + "/t/"
        environment["HOME"] = root
        // What the other lab tests give a real menu or daemon: no browser,
        // no managed-browser install, no step that leaves this machine.
        environment["BRIGLIA_IGNORE_LEGACY_SETUP_FLAG"] = "1"
        environment["BRIGLIA_DEV_QUICKSETUP_STUBS"] = "1"
        environment["BRIGLIA_QUICKSETUP_NO_BROWSER"] = "1"
        environment["BRIGLIA_TEST_NO_BROWSER_BOOTSTRAP"] = "1"
        environment["BRIGLIA_BLOB_GUARD"] = "1"
        environment["BRIGLIA_TEST_LEASE_GRACE"] = "0.5"
        try? FileManager.default.createDirectory(atPath: root + "/t", withIntermediateDirectories: true)
        return environment
    }

    /// This binary, as the lab's children run it (the same private name).
    static var selfPath: String { UpgradeService.executableURL.path }

    /// This process's environment (a group's own roots) plus `extra`.
    static func childEnvironment(_ extra: [String: String] = [:]) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in HostContext.allKeys { environment.removeValue(forKey: key) }
        for (k, v) in extra { environment[k] = v }
        return environment
    }

    final class Child {
        let process = Process()
        let input = Pipe()
        private let output = Pipe()
        private var collected = Data()
        private let lock = NSLock()

        init(_ arguments: [String], environment: [String: String], passThrough: Bool = false) {
            process.executableURL = URL(fileURLWithPath: arguments[0])
            process.arguments = Array(arguments.dropFirst())
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            let handle = output.fileHandleForReading
            Thread.detachNewThread { [weak self] in
                while true {
                    let data = handle.availableData
                    if data.isEmpty { break }
                    if passThrough { FileHandle.standardOutput.write(data) }
                    self?.lock.lock(); self?.collected.append(data); self?.lock.unlock()
                }
            }
        }

        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: collected, as: UTF8.self) }
        var pid: Int32 { process.processIdentifier }

        func start() -> Bool { (try? process.run()) != nil }

        func send(_ line: String) {
            try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
        }

        func closeInput() { try? input.fileHandleForWriting.close() }

        /// Waits for the end; nil on timeout (the child is then killed).
        func wait(_ seconds: Double) -> Int32? {
            let deadline = Date().addingTimeInterval(seconds)
            while process.isRunning, Date() < deadline { usleep(50_000) }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                return nil
            }
            usleep(100_000)   // the reader thread drains what is left
            return process.terminationStatus
        }

        func kill9() {
            if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
        }
    }

    static func run(_ arguments: [String], environment: [String: String], input: String? = nil, timeout: Double = 60,
                    passThrough: Bool = false) -> Result {
        let child = Child(arguments, environment: environment, passThrough: passThrough)
        guard child.start() else { return Result(status: -1, output: "could not start") }
        if let input { child.send(input) }
        child.closeInput()
        let status = child.wait(timeout)
        return Result(status: status ?? -2, output: child.text)
    }

    static func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }

    static func waitUntilAsync(_ seconds: Double, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return await condition()
    }

    static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func lastJSONLine(_ text: String) -> [String: Any]? {
        for line in text.split(separator: "\n").reversed() {
            if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { return object }
        }
        return nil
    }

    static func alive(_ pid: Int32) -> Bool {
        guard let table = LeftoverChildSweep.snapshot() else { return kill(pid, 0) == 0 }
        return !LeftoverChildSweep.isGone(pid, table: table)
    }

    /// One request on a NEW connection to the owner's socket: the reply
    /// whose type and ref match, whatever else arrives first.
    static func request(_ object: [String: Any], reply type: String, timeout: Double = 10) -> [String: Any]? {
        guard var client = TestChatClient.connect(path: AppChatSocketServer.socketURL.path) else { return nil }
        defer { client.closeConnection() }
        let ref = UUID().uuidString
        var body = object
        body["ref"] = ref
        client.sendLine(body)
        return client.readEvent(ofType: type, timeoutSeconds: timeout) { $0["ref"] as? String == ref }
    }

    static func quit(attempt: String, seq: Int, instance: String, intent: String = "stop", condition: String = "idle") -> [String: Any]? {
        request(["type": "quit", "attempt": attempt, "seq": seq, "instance_id": instance, "intent": intent, "condition": condition],
                reply: "quit_result")
    }

    /// Every file under the group's roots with its size, mode,
    /// modification time and a digest of its bytes (sockets and locks
    /// included, without a digest).
    static func treeFingerprint(_ roots: [String]) -> [String] {
        var out: [String] = []
        for root in roots {
            guard let walker = FileManager.default.enumerator(atPath: root) else { continue }
            for case let name as String in walker {
                var info = stat()
                let path = root + "/" + name
                guard lstat(path, &info) == 0 else { continue }
                #if os(Linux)
                let stamp = "\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec)"
                #else
                let stamp = "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
                #endif
                // The bytes too (FNV-1a over a regular file's contents).
                var digest: UInt64 = 0xcbf2_9ce4_8422_2325
                if info.st_mode & S_IFMT == S_IFREG, let data = FileManager.default.contents(atPath: path) {
                    for byte in data { digest = (digest ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
                }
                out.append("\(path) \(info.st_size) \(String(info.st_mode, radix: 8)) \(stamp) \(String(digest, radix: 16))")
            }
        }
        return out.sorted()
    }

    static var roots: [String] { [StoragePaths.configRoot.path, StoragePaths.dataRoot.path] }

    static func hostedState(nonce: String = "nonce-1", instance: String = HostContext.newInstanceID()) -> HostContext.State {
        var state = HostContext.State()
        state.hostValue = "mac-app/1"
        state.nonce = nonce
        state.headless = true
        state.instanceID = instance
        state.adopted = true
        return state
    }

    static func terminalState(headless: Bool = false) -> HostContext.State {
        var state = HostContext.State()
        state.headless = headless
        state.instanceID = HostContext.newInstanceID()
        state.adopted = true
        return state
    }
}
