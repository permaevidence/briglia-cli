import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Hidden test of the pack store (private toolchain plan v7.1 §4.1, §6.2,
/// §7.2, §7.3, §10; milestone M1a): layout, locks, admission, explicit
/// removal with `.removing`, generation allocation, the `pinned/` status
/// classification, refusal, the disk check, and the rule that nothing is
/// deleted automatically. Re-execs itself in a scratch home under a private
/// process name (files AND preferences isolated; never the live install).
/// Fixtures only: no network, no downloads.
struct PacksSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__packs-selftest",
        abstract: "Internal: verify the private toolchain pack store.",
        shouldDisplay: false
    )

    @Flag(name: .long, help: .hidden) var child = false
    @Option(name: .long, help: .hidden) var op: String?
    @Option(name: .long, help: .hidden) var pack: String?
    @Flag(name: .long, help: .hidden) var old = false
    @Option(name: .long, help: .hidden) var only: String?
    /// §11.2: assert the seams are inert for a release version (CI's
    /// release-config job runs this on a non-`-dev` build).
    @Flag(name: .customLong("release-config"), help: .hidden) var releaseConfig = false

    static let linkName = "briglia-mw-packs-selftest"

    func run() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        if releaseConfig { try Self.releaseConfigCheck(); return }
        guard adaCLIVersion.hasSuffix("-dev") else { print("✖ development build required"); throw ExitCode(1) }
        TestToolShims.ensure()
        if let op { try PacksSelftestOps.run(op, pack: pack, old: old); return }
        guard child else { try Self.reexecIsolated(only: only); return }
        SelftestChild.watchParent()
        let h = PacksHarness(only: only)
        h.runAll()
        if h.failures > 0 {
            print("\n\(h.failures) of \(h.total) pack-store check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(h.total) pack-store checks passed")
    }

    /// Every `BRIGLIA_PACK_TEST_*` seam the pack code reads.
    /// `scripts/pack_seams_scan.py` fails when the source reads one that is
    /// not listed here, so a new seam cannot escape the release check.
    static let seamKeys = ["BRIGLIA_PACK_TEST_OFFICE_PROFILE_FAIL", "BRIGLIA_PACK_TEST_BACKOFF_MS", "BRIGLIA_PACK_TEST_STALL_MS", "BRIGLIA_PACK_TEST_CRASH", "BRIGLIA_PACK_TEST_FREE_BYTES",
                           "BRIGLIA_PACK_TEST_KILL_WINDOWS", "BRIGLIA_PACK_TEST_MISSING_TOOL", "BRIGLIA_PACK_TEST_NO_CANCEL_WATCHER",
                           "BRIGLIA_PACK_TEST_NOKILL", "BRIGLIA_PACK_TEST_PAUSE", "BRIGLIA_PACK_TEST_PINS", "BRIGLIA_PACK_TEST_WORKER_WRAP",
                           "BRIGLIA_PACK_TEST_CONSTRAINED", "BRIGLIA_PACK_TEST_SYSTEM_FALLBACK",
                           "BRIGLIA_PACK_TEST_USER_ENV_FSYNC_FAIL", "BRIGLIA_PACK_TEST_CI_RUNNER",
                           // The macOS official-app track (B1–B3): fixture folders, specs, sources, install
                           // folders and floors; the WebKit helper's test switches.
                           "BRIGLIA_PACK_TEST_MACAPPS", "BRIGLIA_PACK_TEST_MACAPP_COOLDOWN_MS", "BRIGLIA_PACK_TEST_ASSESS", "BRIGLIA_PACK_TEST_NO_GUI", "BRIGLIA_PACK_TEST_WEBKIT_HANG",
                           "BRIGLIA_PACK_TEST_WEBKIT_WATCHDOG",
                           // M3: transcription's AVFoundation helper stalls at a stage.
                           "BRIGLIA_PACK_TEST_AV_STALL",
                           // M5a (§31.7): Linux library check.
                           "BRIGLIA_PACK_TEST_MISSING_SONAMES", "BRIGLIA_PACK_TEST_HTMLPDF_ENGINE",
                           // Test runs: package managers resolve only to the refusing shims.
                           "BRIGLIA_PACK_TEST_SHIMS", "BRIGLIA_PACK_TEST_CLT_BIN"]

    /// Seams that are honoured for `version`, given each one set to "1".
    static func honouredSeams(version: String) -> [String] {
        seamKeys.filter { PackSeams.env($0, environment: [$0: "1"], version: version) != nil }
    }

    /// In a shipped (non-`-dev`) build every `BRIGLIA_PACK_TEST_*` seam must
    /// be ignored (each one is offered set, so an unset variable proves
    /// nothing), the in-process test overrides must be inert, and the
    /// compiled table used.
    static func releaseConfigCheck() throws {
        let env = ProcessInfo.processInfo.environment
        var bad: [String] = []
        if PackSeams.isDev { bad.append("this is a -dev build") }
        for key in honouredSeams(version: adaCLIVersion) { bad.append("\(key) is honoured") }
        if PackPinTable.compiled.digest != PackPinsGenerated.tableDigest || PackPinTable.generated.problem != nil {
            bad.append(env["BRIGLIA_PACK_TEST_PINS"] != nil ? "an injected pin table was used" : "the compiled pin table is not the generated one")
        }
        // The Mac app lab's development sign-in issuer: never honoured by a
        // release version (release_config_test.py sets it for this run).
        if SIWCDevIssuer.state(environment: [SIWCDevIssuer.variable: "http://127.0.0.1:9"], version: "9.9.9") != .unset
            || (!PackSeams.isDev && (SIWCDevIssuer.state() != .unset || SIWCEndpoint.issuer != SIWCEndpoint.productionIssuer
                                     || SIWCDevIssuer.browserRefusal(for: "http://127.0.0.1:9/x") != nil)) {
            bad.append("\(SIWCDevIssuer.variable) is honoured")
        }
        PackProcessTable.overrideTable = { nil }
        if PackProcessTable.all() == nil { bad.append("the process-table override is honoured") }
        PackProcessTable.overrideTable = nil
        PackDiskImage.listingOverride = { [PackMountEntry(imagePath: "/override", devices: [], mountpoints: [])] }
        if PackDiskImage.listing()?.contains(where: { $0.imagePath == "/override" }) == true { bad.append("the disk-image listing override is honoured") }
        PackDiskImage.listingOverride = nil
        OfficeConvert.publishFaultForTesting = { _ in EIO }
        let pubDir = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-relcfg-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: pubDir, withIntermediateDirectories: true)
        if OfficeConvert.publish(Data("x".utf8), to: pubDir.appendingPathComponent("o.txt")) != .published { bad.append("the publication fault hook is honoured") }
        OfficeConvert.publishFaultForTesting = nil
        try? FileManager.default.removeItem(at: pubDir)
        #if os(macOS)
        // M3: the git checkpoints' fake developer-tools probe.
        GitCheckpointTracker.cltProbe = PackCLT.Probe(developerDir: "/nonexistent-briglia-dev", readLink: { _ in nil }, isRegularExecutable: { _ in true })
        if GitCheckpointTracker.gitExecutable() != PackCLT.developerGit(.live) { bad.append("the git checkpoints' developer-tools probe override is honoured") }
        GitCheckpointTracker.cltProbe = nil
        PackProcessTable.forceNonAtomicForTests = true
        if !PackProcessTable.snapshotIsAtomic { bad.append("the non-atomic table switch is honoured") }
        PackProcessTable.forceNonAtomicForTests = false
        #endif
        if bad.isEmpty { print("✔ release configuration: all \(seamKeys.count) pack seams and the in-process overrides inert, compiled pins used") } else {
            for b in bad { print("✖ release configuration: \(b)") }
            throw ExitCode(1)
        }
    }

    static func reexecIsolated(only: String?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("briglia-packs-selftest-" + UUID().uuidString)
        for sub in ["home", "home/.config", "home/.local/share", "tmp"] {
            try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        defer { PacksFixture.forceRemove(root) }
        let home = root.appendingPathComponent("home").path
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home
        env["CFFIXED_USER_HOME"] = home
        env["XDG_CONFIG_HOME"] = home + "/.config"
        env["XDG_DATA_HOME"] = home + "/.local/share"
        env["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        for k in env.keys where k.hasPrefix("BRIGLIA_") || k.hasPrefix("ADA_") || k.hasPrefix("SM_") { env.removeValue(forKey: k) }
        TestToolShims.carry(into: &env)
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        let linked = root.appendingPathComponent(linkName)
        if link(source.path, linked.path) != 0 { try fm.copyItem(at: source, to: linked) }
        // The resource bundle beside the copy (M2b: Briglia's own skill
        // scripts are recognised by their place in BundledSkills).
        #if os(Linux)
        let bundleName = "briglia-cli_briglia.resources"
        #else
        let bundleName = "briglia-cli_briglia.bundle"
        #endif
        // The bundle beside the binary, else the one SwiftPM's accessor
        // resolved (its build folder): the selftest does not depend on the
        // runner placing resources next to the binary.
        var bundle = source.deletingLastPathComponent().appendingPathComponent(bundleName)
        if RuntimeFS.kind(bundle.path) != .directory { bundle = Bundle.module.bundleURL }
        if RuntimeFS.kind(bundle.path) == .directory { try? fm.createSymbolicLink(at: root.appendingPathComponent(bundleName), withDestinationURL: bundle) }
        // The child leads its own process group and never outlives this
        // process (toolchain M3: orphaned children ran for hours).
        let status = SelftestChild.run(linked.path, ["__packs-selftest", "--child"] + (only.map { ["--only", $0] } ?? []), env: env)
        TestPrefsDomains.purge(linkName)
        TestPrefsDomains.finalSweep(settle: 25)
        if status != 0 { throw ExitCode(status) }
    }
}

// MARK: - Harness

final class PacksHarness {
    var failures = 0
    var total = 0
    let only: String?
    let selfPath: String
    let base: URL
    /// The current group's folder; its store is `<group>/briglia-packs`.
    var group: URL
    var table = PackPinTable(pins: [], platform: PacksFixture.platform)

    init(only: String?) {
        self.only = only
        selfPath = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).path
        base = FileManager.default.temporaryDirectory.appendingPathComponent("packs-" + UUID().uuidString)
        group = base
    }

    func check(_ id: String, _ text: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        total += 1
        if ok { print("✔ \(id) \(text)") } else {
            failures += 1
            let d = detail()
            print("✖ \(id) \(text)\(d.isEmpty ? "" : " — \(d)")")
        }
    }

    func setupFailed(_ name: String, _ detail: String) {
        total += 1; failures += 1
        print("✖ SETUP-\(name) \(detail)")
    }

    /// A fresh store per group; children reach it through XDG_DATA_HOME.
    func run(_ name: String, _ body: () throws -> Void) {
        if let only, !name.lowercased().contains(only.lowercased()) { return }
        print("\n— \(name)")
        group = base.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-"))
        try? FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
        RuntimePaths.dataRootOverride = group
        table = PackPinTable(pins: [], platform: PacksFixture.platform)
        unsetenv("BRIGLIA_PACK_TEST_FREE_BYTES")
        do { try body() } catch { setupFailed(name, "\(error)") }
    }

    func runAll() {
        defer { PacksFixture.forceRemove(base) }
        runIdentity()
        runAllocation()
        runSelection()
        runAdmission()
        runRemoval()
        runRemovalCrash()
        runClassification()
        runNoAutomaticDeletion()
        runRecovery()
        runRecords()
        runRoundOne()
        runM1b()
        runM1c()
        runM2()
        runM3()
        runM5b()
    }

    // MARK: Children (cross-process and crash cases)

    func childEnv(_ extra: [String: String] = [:]) throws -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let pinsFile = group.appendingPathComponent("pins.json")
        try JSONEncoder().encode(table.pins).write(to: pinsFile)
        env["BRIGLIA_PACK_TEST_PINS"] = pinsFile.path
        env["XDG_DATA_HOME"] = group.path
        env.removeValue(forKey: "BRIGLIA_PACK_TEST_CRASH")
        for (k, v) in extra { env[k] = v }
        return env
    }

    struct ChildResult { var status: Int32; var killed: Bool; var out: String }

    /// Runs `__packs-selftest --op <op>` to completion.
    func runChild(_ args: [String], env extra: [String: String] = [:], cwd: URL? = nil) throws -> ChildResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: selfPath)
        p.arguments = ["__packs-selftest"] + args
        p.environment = try childEnv(extra)
        if let cwd { p.currentDirectoryURL = cwd }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return ChildResult(status: p.terminationStatus, killed: p.terminationReason == .uncaughtSignal && p.terminationStatus == SIGKILL,
                           out: String(decoding: data, as: UTF8.self))
    }

    /// Starts a child that prints READY once it holds what it was asked to.
    func startHolder(_ args: [String]) throws -> Process? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: selfPath)
        p.arguments = ["__packs-selftest"] + args
        p.environment = try childEnv()
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let deadline = Date().addingTimeInterval(20)
        var seen = ""
        while Date() < deadline {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { break }
            seen += String(decoding: d, as: UTF8.self)
            if seen.contains("READY") { return p }
        }
        p.terminate()
        return nil
    }

    func stop(_ p: Process) {
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
    }
}

// MARK: - Fixtures

enum PacksFixture {
    static let platform: PackPlatform = PackPlatform.current ?? .linuxX64

    static func sha(_ s: String) -> String { RuntimeFS.sha256(Data(s.utf8)) }

    static func defaultMembers(_ id: String) -> [PackMember] {
        [PackMember(path: "bin", type: .dir), PackMember(path: "bin/\(id)", type: .file, size: 5, sha256: sha("hello"))]
    }

    static func pin(_ id: String, _ version: String, deps: [String] = [], members: [PackMember]? = nil,
                    previous: [PackPreviousPin] = [], salt: String = "", provider: PackProvider = .private,
                    distro: [String] = []) -> PackPin {
        var pp = PackPlatformPin(provider: provider)
        if provider == .private {
            pp.installedBytes = 4096
            pp.peakBytes = 8192
            pp.artifacts = [PackArtifact(name: "\(id).tar.gz", urls: ["https://example.invalid/\(id)"], sha256: sha(id + version + salt),
                                         size: 100, kind: "tar.gz", extract: [PackExtract(from: "\(id)/", to: "")])]
            pp.members = members ?? defaultMembers(id)
        }
        pp.distroBinaries = distro
        pp.acceptsPrevious = previous
        var pin = PackPin(id: id, version: version)
        pin.names = ["en": "Test \(id)", "it": "Prova \(id)"]
        pin.dependsOn = deps
        for p in PackPlatform.allCases { pin.platforms[p.rawValue] = pp }
        return pin
    }

    static func ref(_ pin: PackPin) -> PackPinRef {
        PackPinRef(pack: pin.id, version: pin.version, digest: pin.digest(for: platform)!)
    }

    /// Allocates, fills and publishes one generation the way the installer
    /// will (M1b), with fixture bytes.
    @discardableResult
    static func install(_ pin: PackPin, dependsOn: [PackGenRef] = [], markerMembers: [PackMember]? = nil,
                        content: String = "hello") throws -> PackGenRef {
        let r = ref(pin)
        guard case .acquired(let lock) = PackInstallLock.acquire(r, timeout: 5) else { throw PackStoreError("install lock busy") }
        defer { lock.release() }
        let (n, dir) = try PackStore.allocateGeneration(lock, attemptId: RuntimeFS.randomHex(8))
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: bin.appendingPathComponent(pin.id))
        let marker = PackCompleteMarker(pack: pin.id, version: pin.version, pinDigest: r.digest, generation: n,
                                        platform: platform.rawValue,
                                        members: markerMembers ?? defaultMembers(pin.id),
                                        selfTest: .init(result: "passed", seconds: 0.1), dependsOn: dependsOn, publishedAt: Date())
        try PackStore.publish(lock, marker: marker)
        try PackStore.clearAttempt(lock)
        return PackGenRef(pin: r, generation: n)
    }

    /// Store snapshot for the no-deletion checks: every entry name under
    /// each pack folder.
    static func snapshot() -> [String] {
        var out: [String] = []
        for pack in PackStore.packIDs() {
            for n in PackFS.names(in: PackStorePaths.packDir(pack)) { out.append("\(pack)/\(n)") }
            for g in PackStore.generations(pack) where g.dir == .directory {
                let dir = PackStorePaths.packDir(pack).appendingPathComponent(g.name).path
                try? PackFS.walk(dir) { p, _ in out.append(String(p.dropFirst(PackStorePaths.root.path.count))) }
            }
        }
        return out.sorted()
    }

    /// Read-only payloads need write access restored before deletion.
    static func forceRemove(_ url: URL) {
        _ = try? PackFS.walk(url.path) { p, st in
            if (st.st_mode & S_IFMT) == S_IFDIR { _ = chmod(p, (st.st_mode | 0o700) & 0o7777) }
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func hasWriteBit(_ dir: URL) -> Bool {
        var any = false
        try? PackFS.walk(dir.path) { _, st in
            if (st.st_mode & S_IFMT) != S_IFLNK, st.st_mode & 0o222 != 0 { any = true }
        }
        return any
    }
}

// MARK: - Child operations (`--op`)

enum PacksSelftestOps {
    static func run(_ op: String, pack: String?, old: Bool) throws {
        let table = PackPinTable.compiled
        switch op {
        case "remove":
            let r = PackStore.remove(pack ?? "", oldOnly: old, table: table)
            print("RESULT removed=\(r.items.filter { if case .removed = $0.outcome { return true }; return false }.count) refused=\(r.refusedCount)")
        case "allocate":
            guard let pin = table.pin(pack ?? ""), let d = pin.digest(for: PacksFixture.platform) else { throw ExitCode(3) }
            guard case .acquired(let lock) = PackInstallLock.acquire(PackPinRef(pack: pin.id, version: pin.version, digest: d), timeout: 5) else { throw ExitCode(4) }
            let (n, _) = try PackStore.allocateGeneration(lock, attemptId: "child")
            print("RESULT g\(n)")
        case "hold-install":
            guard let pin = table.pin(pack ?? ""), let d = pin.digest(for: PacksFixture.platform),
                  case .acquired(let lock) = PackInstallLock.acquire(PackPinRef(pack: pin.id, version: pin.version, digest: d), timeout: 5)
            else { throw ExitCode(4) }
            print("READY"); fflush(stdout)
            sleep(120)
            lock.release()
        case "install":
            install(pack ?? "")
        case "tb88-leader":
            guard let pack else { throw ExitCode(3) }
            tb88Leader(fifo: pack)
        case "zip-list":
            zipList(pack ?? "")
        case "legacy-remove":
            // M2: the retired venv's removal in a child (crash seam tests).
            print("RESULT \(PythonPack.removeRetiredLegacy())")
        case "m3-parent":
            m3Parent(pack ?? "")
        case "m3-child":
            m3Child(pack ?? "")
        case let o where o.hasPrefix("m5b-"):
            m5bOp(o, pack ?? "")
        case "user-env-rebuild":
            userEnvRebuild(table)
        case "user-env-auto-rebuild":
            print("RESULT \(PythonUserEnv.rebuild(table: table))")
        case "user-env-create":
            // M2b: the user's Python environment made in a child (crash seams).
            userEnvCreate(table)
        case "hold-use":
            guard case .admitted(let lease) = PackStore.admit(pack ?? "", table: table) else { print("NOT-ADMITTED"); throw ExitCode(5) }
            print("READY"); fflush(stdout)
            sleep(120)
            lease.release()
        default:
            print("unknown op \(op)")
            throw ExitCode(64)
        }
    }
}
