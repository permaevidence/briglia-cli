import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct DiscoverySelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__discovery-selftest",
        abstract: "Exercise file discovery against independent fixture answers.",
        shouldDisplay: false
    )

    @Option(help: "all, native, ripgrep, automatic or reader")
    var engine = "all"
    @Option(help: "Run just one fixed-cap workload (1, 10 or 100) in a fresh process.")
    var stress: Int?
    @Option(help: "Path to discovery-contract/cases.json.")
    var cases = "scripts/fixtures/discovery-contract/cases.json"

    func run() async throws {
        guard PackSeams.isDev else { throw ValidationError("Development build required") }
        setvbuf(stdout, nil, _IOLBF, 0)
        let engines = ["native", "ripgrep", "reader", "automatic"]
        guard engine == "all" || engines.contains(engine) else { throw ValidationError("Unknown engine") }
        if let stress {
            guard [1, 10, 100].contains(stress), ["native", "ripgrep"].contains(engine) else {
                throw ValidationError("--stress requires 1, 10 or 100 and --engine native or ripgrep")
            }
        }
        let rows = try JSONDecoder().decode([DiscoveryCase].self, from: Data(contentsOf: URL(fileURLWithPath: cases)))
        guard Set(rows.map(\.id)).count == rows.count, rows.allSatisfy({
            ["grep", "glob"].contains($0.tool) && ["common", "automatic", "reader", "stress"].contains($0.suite ?? "common")
                && !$0.args.path.hasPrefix("/") && !$0.args.path.split(separator: "/").contains("..")
        }) else { throw ValidationError("Invalid discovery cases or duplicate identifiers") }
        let fixtures = try DiscoveryFixtures()
        defer { PacksFixture.forceRemove(fixtures.base) }
        setenv("XDG_CONFIG_HOME", fixtures.url("config").path, 1)
        setenv("XDG_DATA_HOME", fixtures.base.path, 1)
        setenv(TruncationService.testSpillRootKey, fixtures.base.path, 1)
        if engine != "native" { try fixtures.prepareRG() }
        if let stress { try fixtures.buildStress(stress) } else { try fixtures.build() }

        let checks = DiscoveryChecks()
        let executor = ToolExecutor(webConfig: WebServiceConfigBox(.unconfigured))
        for mode in engine == "all" ? engines : [engine] {
            let suite = stress != nil ? "stress" : ["native", "ripgrep"].contains(mode) ? "common" : mode
            let selected = rows.filter { row in
                #if !os(macOS)
                if row.spelling != nil { return false }
                #endif
                return (row.suite ?? "common") == suite && row.size == stress
            }
            guard !selected.isEmpty, stress == nil || selected.count == 1 else {
                throw ValidationError("Missing discovery workload for \(mode)")
            }
            let launcher = try mode == "automatic" ? DiscoveryLauncher(fixtures) : nil
            defer { launcher?.close() }
            for row in selected {
                checks.current = "\(mode)/\(row.id)"
                let failures = checks.failed
                do {
                    try await runCase(row, mode: mode, fixtures: fixtures, executor: executor,
                                      launcher: launcher, checks: checks)
                } catch {
                    checks.check(false, "fixture or response failure: \(error)")
                }
                if checks.failed == failures { print("✔ \(checks.current) contract") }
            }
            if stress == nil {
                if let launcher { try await launcher.verifyComplexInclude(executor: executor, checks: checks) }
                try await DiscoveryRegressions(mode: mode, fixtures: fixtures, executor: executor, checks: checks).run()
            }
            print("discovery \(mode) rows=\(selected.count)")
        }
        if let stress { reportMemory(stress) }
        print("discovery checks=\(checks.checked) failures=\(checks.failed)")
        if checks.failed > 0 { throw ExitCode.failure }
    }

    private func runCase(_ row: DiscoveryCase, mode: String, fixtures: DiscoveryFixtures,
                         executor: ToolExecutor, launcher: DiscoveryLauncher?, checks: DiscoveryChecks) async throws {
        let call = try row.call(in: fixtures)
        let path = row.path(in: fixtures)
        let fault = row.fault ?? ""
        let deps = DiscoveryTestDependencies(fixtures: fixtures, fault: fault)
        if let launcher {
            deps.systemDirectories = try launcher.prepare(fault, checks: checks)
        } else if mode != "native" {
            deps.executable = fault.isEmpty || fault == "config" ? fixtures.url("pinned-rg").path
                : try fixtures.child(for: row)
        }
        let start = Date()
        // Cancel only this case, at entry for native or after a real spawn.
        let task = Task {
            await DiscoveryTools.$testing.withValue(deps) {
                if fault == "cancel" && mode == "native" { withUnsafeCurrentTask { $0?.cancel() } }
                if row.tool == "grep" { return await executor.executeGrep(call) }
                return await executor.executeGlob(call)
            }
        }
        if fault == "cancel" && mode != "native" {
            while !deps.started && Date().timeIntervalSince(start) < 2 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            task.cancel()
        }
        let result = ToolResultMessage(toolCallId: call.id, content: await task.value)
        let wire = try ProviderToolResultRenderer.wireText(for: result)
        let peaks = deps.peaks
        checks.check(peaks.chunk <= 65_536 && peaks.stderr <= 65_536, "read or retained stderr exceeds 64 KiB")
        checks.check(peaks.record <= 4_194_304, "serialized record exceeds 4 MiB")
        checks.check(peaks.native <= 4_194_304 + 65_536, "native subject exceeds its buffer")
        checks.check(peaks.payload <= 16_777_216, "aggregate discovery payload exceeds 16 MiB")
        if let size = row.bytes, size <= 4_194_304 {
            checks.check(peaks.record == size, "counter missed an in-budget serialized record")
        }
        if fault == "stderr" { checks.check(peaks.stderr == 65_536, "stderr counter missed saturation") }
        if fault == "queue" || row.size != nil {
            checks.check(peaks.chunk > 0 && max(peaks.record, peaks.native) >= 131_072 &&
                         peaks.payload >= max(peaks.record, peaks.native), "reader counters inactive under load")
        }
        let processes = deps.processes
        if let launcher {
            try launcher.verify(processes, attempts: deps.attempts, checks: checks)
            checks.check(deps.usedNative == (row.expect.backend == "native"), "automatic fallback path")
        } else if mode == "native" {
            checks.check(deps.attempts.isEmpty, "native attempted a child")
            if row.args.path == "repo" {
                checks.check(!deps.readExcluded, "native read an excluded file before filtering")
            }
        } else {
            checks.check(!deps.usedNative, "unexpected second search via native fallback")
            let mayRejectBeforeLaunch = row.expect.error != nil && fault.isEmpty
            checks.check((mayRejectBeforeLaunch || !processes.isEmpty) &&
                         processes.allSatisfy { deps.launched($0, executable: deps.executable) },
                         "expected only the selected executable")
            if row.direct == true && row.expect.error != nil {
                checks.check(processes.isEmpty, "non-regular file reached engine")
            }
            if fault == "config" {
                checks.check(processes.allSatisfy {
                    $0.arguments?.contains("--no-config") == true || $0.environment?["RIPGREP_CONFIG_PATH"] == nil
                }, "conflicting user configuration remained enabled")
            }
            if ["cancel", "timeout", "exit", "walk", "denied", "malformed"].contains(fault) {
                checks.check(processes.count == 1, "failure retried")
            }
        }
        if ["cancel", "timeout"].contains(fault) {
            checks.check(Date().timeIntervalSince(start) < 5, "cleanup exceeded five seconds")
        }
        checks.check(processes.allSatisfy {
            let pid = $0.processIdentifier
            return pid > 0 && !$0.isRunning && kill(pid, 0) == -1 && errno == ESRCH
        }, "child not reaped")
        try checks.verify(wire, row: row, engine: mode, path: path)
    }

    /// One search per process, with no fixture-building subprocesses. No
    /// persistent metrics. On Linux ru_maxrss is KiB, on Darwin it is bytes.
    private func reportMemory(_ n: Int) {
        var parent = rusage(), child = rusage()
        #if canImport(Glibc)
        getrusage(Int32(RUSAGE_SELF.rawValue), &parent)
        getrusage(Int32(RUSAGE_CHILDREN.rawValue), &child)
        let scale = 1024
        #else
        getrusage(RUSAGE_SELF, &parent)
        getrusage(RUSAGE_CHILDREN, &child)
        let scale = 1
        #endif
        print("discovery memory engine=\(engine) lines=\(n) cap=8 parent_peak_bytes=\(Int(parent.ru_maxrss) * scale) rg_peak_bytes=\(Int(child.ru_maxrss) * scale)")
    }
}

/// Task-scoped and installed only by the hidden command. No environment
/// variable changes engine selection for ordinary callers.
final class DiscoveryTestDependencies: @unchecked Sendable {
    let fixtures: DiscoveryFixtures
    let fault: String
    var executable: String?
    var systemDirectories: [String]?
    var walkDirectory: URL?
    var screenedInputs = 0
    private let lock = NSLock()
    struct Peaks {
        var chunk = 0, record = 0, native = 0, stderr = 0, payload = 0
    }
    private var observed = Peaks()
    var peaks: Peaks { lock.lock(); defer { lock.unlock() }; return observed }

    func observe(chunk: Int, record: Int, native: Int, stderr: Int, payload: Int) {
        lock.lock()
        defer { lock.unlock() }
        observed.chunk = max(observed.chunk, chunk)
        observed.record = max(observed.record, record)
        observed.native = max(observed.native, native)
        observed.stderr = max(observed.stderr, stderr)
        observed.payload = max(observed.payload, payload)
    }
    private var paths: [String] = []
    private var originalArguments: [ObjectIdentifier: [String]] = [:]
    private var launches: [Process] = []
    private var native = false
    private var excluded = false
    var readExcluded: Bool { lock.lock(); defer { lock.unlock() }; return excluded }
    var usedNative: Bool { lock.lock(); defer { lock.unlock() }; return native }
    var attempts: [String] { lock.lock(); defer { lock.unlock() }; return paths }
    var processes: [Process] { lock.lock(); defer { lock.unlock() }; return launches }
    var started: Bool { processes.contains { $0.processIdentifier > 0 } }
    enum Matcher: String { case native, glob }
    private(set) var interrupted = false

    func matching(_ matcher: Matcher) {
        guard fault == "cancel-" + matcher.rawValue else { return }
        interrupted = true
        withUnsafeCurrentTask { $0?.cancel() }
    }

    init(fixtures: DiscoveryFixtures, fault: String) {
        self.fixtures = fixtures
        self.fault = fault
    }

    var redactor: BashTools.SecretRedactor { .init(environment: ["FIXTURE": fixtures.secret]) }
    var timeout: Double { fault == "timeout" ? (executable == nil ? -1 : 0.5) : 30 }

    func configure(_ process: Process) {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = fixtures.url("empty-path").path
        env["HOME"] = fixtures.base.path
        env["XDG_CONFIG_HOME"] = fixtures.url("config").path
        env["XDG_DATA_HOME"] = fixtures.base.path
        env["RIPGREP_CONFIG_PATH"] = fault == "config" ? fixtures.url("conflict").path : nil
        process.environment = env
        process.currentDirectoryURL = fixtures.base
        lock.lock()
        paths.append(process.executableURL?.path ?? "")
        originalArguments[ObjectIdentifier(process)] = process.arguments
        lock.unlock()
    }

    // configure sees the selected command before the walk guard is applied.
    // Require that exact argv, either directly or behind the fixed cwd check.
    func launched(_ process: Process, executable: String?) -> Bool {
        lock.lock()
        let original = originalArguments[ObjectIdentifier(process)]
        lock.unlock()
        guard let executable, let original else { return false }
        if original.contains("--files") && original.suffix(2) == ["--", "."] {
            var info = stat()
            guard let cwd = process.currentDirectoryURL, lstat(cwd.path, &info) == 0 else { return false }
            let prefix = ["-p", "-c", DiscoverySearch.walkScript, "briglia-walk",
                          DiscoverySearch.walkIdentity(info), executable]
            return process.executableURL?.path == "/bin/sh" && process.arguments == prefix + original
        }
        return process.executableURL?.path == executable && process.arguments == original
    }

    func didStart(_ process: Process) {
        lock.lock()
        launches.append(process)
        let cancel = fault == "cancel-batch" && launches.count == 2 && launches.allSatisfy { $0.isRunning }
        lock.unlock()
        if cancel {
            interrupted = true
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }

    func enteredNative() {
        lock.lock()
        native = true
        lock.unlock()
    }

    func canEnumerate(_ root: URL, errorHandler: ((URL, Error) -> Bool)?) -> Bool {
        guard fault == "walk" else { return true }
        _ = errorHandler?(root.appendingPathComponent("denied"), CocoaError(.fileReadNoPermission))
        return root.lastPathComponent != "none"
    }

    func beforeRead(_ file: URL) throws {
        let excludedNames = [".git", "node_modules", "DerivedData", "build", "target", "venv", "out", "dist",
                             ".hidden", ".Hidden.swift", "escape", "Escape.swift", "link.swift", "loop"]
        if file.pathComponents.contains(where: excludedNames.contains) {
            lock.lock()
            excluded = true
            lock.unlock()
        }
        if fault == "denied" && file.lastPathComponent == "denied" { throw CocoaError(.fileReadNoPermission) }
    }
}
