import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Hidden test of the macOS official-app track (toolchain plan v7.3 §26):
/// detection by bundle id and verified publisher, the Browse spawn
/// environment. Fixture apps only (ad-hoc signed copies of `/usr/bin/true`
/// in a scratch folder); never the real `/Applications`, `~/Applications`
/// or LaunchServices. Re-execs under a private process name in a scratch home.
struct MacAppsSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__macapps-selftest",
        abstract: "Internal: verify the macOS official-app track.",
        shouldDisplay: false
    )

    @Flag(name: .long, help: .hidden) var child = false
    @Option(name: .long, help: .hidden) var only: String?
    @Flag(name: .customLong("release-config"), help: .hidden) var releaseConfig = false

    static let linkName = "briglia-mw-macapps-selftest"

    func run() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        if releaseConfig { try Self.releaseConfigCheck(); return }
        guard adaCLIVersion.hasSuffix("-dev") else { print("✖ development build required"); throw ExitCode(1) }
        TestToolShims.ensure()
        #if os(macOS)
        guard child else { try Self.reexecIsolated(only: only); return }
        SelftestChild.watchParent()
        let h = MacAppsHarness(only: only)
        h.runAll()
        if h.failures > 0 {
            print("\n\(h.failures) of \(h.total) macOS app check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(h.total) macOS app checks passed")
        #else
        print("✔ macOS only: nothing to check on this platform")
        #endif
    }

    /// §11.2: the macOS app seam is ignored by a release version.
    static func releaseConfigCheck() throws {
        let env = [MacAppSeams.key: "/nonexistent/seam.json"]
        if PackSeams.env(MacAppSeams.key, environment: env, version: "9.9.9") != nil {
            print("✖ release configuration: \(MacAppSeams.key) is honoured"); throw ExitCode(1)
        }
        if PackSeams.isDev, ProcessInfo.processInfo.environment[MacAppSeams.key] == nil {
            print("✔ release configuration: macOS app seam inert for release versions (this build is -dev)")
            return
        }
        #if os(macOS)
        if !PackSeams.isDev { try MacAppsFixture.checkHostIdentities(development: false) }
        // MF41's CI relaxation is selftest-only and seam-gated: never on in a release version,
        // whatever the environment says (the product's WebKit admission never reads it).
        if MatrixVerdict.ciMode(environment: [MatrixVerdict.key: "1", "GITHUB_ACTIONS": "true"], version: "9.9.9")
            || (!PackSeams.isDev && MatrixVerdict.ciMode()) {
            print("✖ release configuration: the matrix CI mode applies to a release version"); throw ExitCode(1)
        }
        #endif
        if !PackSeams.isDev, MacAppSeams.overrides != nil {
            print("✖ release configuration: the macOS app seam changed the specs"); throw ExitCode(1)
        }
        // B3: the install folder, staging root and sources are the compiled ones.
        if !PackSeams.isDev {
            guard MacAppSource.compiled(.chrome) == .chrome, MacAppSource.compiled(.libreoffice) == .libreoffice,
                  MacAppInstallPaths.applicationsDir == MacAppDetector.userApplicationsDir(),
                  MacAppInstallPaths.stagingRoot == MacAppInstallPaths.realHome() + "/Library/Caches/briglia-install" else {
                print("✖ release configuration: the app install folders or sources are not the compiled ones"); throw ExitCode(1)
            }
            print("✔ release configuration: app installs use ~/Applications, the compiled staging root and the compiled sources")
        }
        print("✔ release configuration: macOS app seam inert")
    }

    static func reexecIsolated(only: String?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("briglia-macapps-selftest-" + UUID().uuidString)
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
        for k in env.keys where k.hasPrefix("BRIGLIA_") || k.hasPrefix("ADA_") || k.hasPrefix("SM_") || k.hasPrefix("PLAYWRIGHT_") {
            env.removeValue(forKey: k)
        }
        TestToolShims.carry(into: &env)
        #if os(macOS)
        // MF41's CI mode: only the smoke harness on GitHub Actions sets it (GITHUB_ACTIONS is kept).
        if MatrixVerdict.ciMode() { env[MatrixVerdict.key] = "1" }
        #endif
        // Before the child runs anything: a seam file with no folders and no
        // LaunchServices, so not even a stray call can look at real apps.
        let seam = root.appendingPathComponent("tmp/seam-empty.json")
        try JSONEncoder().encode(MacAppSeamFile(roots: [], launchServices: false, specs: nil, floors: nil)).write(to: seam)
        env[MacAppSeams.key] = seam.path
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        let linked = root.appendingPathComponent(linkName)
        if link(source.path, linked.path) != 0 { try fm.copyItem(at: source, to: linked) }
        SelftestBundle.linkBeside(linked, source: source)
        // The child leads its own process group and never outlives this
        // process (toolchain M3: orphaned children ran for hours).
        let status = SelftestChild.run(linked.path, ["__macapps-selftest", "--child"] + (only.map { ["--only", $0] } ?? []), env: env)
        TestPrefsDomains.purge(linkName)
        TestPrefsDomains.finalSweep(settle: 25)
        if status != 0 { throw ExitCode(status) }
    }
}

#if os(macOS)
// MARK: - Harness

final class MacAppsHarness {
    var failures = 0
    var total = 0
    let only: String?
    let base: URL
    var group: URL

    init(only: String?) {
        self.only = only
        base = FileManager.default.temporaryDirectory.appendingPathComponent("macapps-" + UUID().uuidString)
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

    /// A fresh pair of fake Applications folders per group, a seam file that
    /// names only them, LaunchServices off, fixture specs.
    func run(_ name: String, _ body: () throws -> Void) {
        if let only, !name.lowercased().contains(only.lowercased()) { return }
        print("\n— \(name)")
        group = base.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-"))
        do {
            try FileManager.default.createDirectory(at: sysApps, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: userApps, withIntermediateDirectories: true)
            try writeSeam()
            MacAppDetector.invalidate()
            try body()
        } catch { setupFailed(name, "\(error)") }
    }

    var sysApps: URL { group.appendingPathComponent("Applications") }
    var userApps: URL { group.appendingPathComponent("home-Applications") }

    func writeSeam(floors: [String: String]? = nil) throws {
        let specs: [String: MacAppSpec] = [
            "chrome": MacAppsFixture.spec(.chrome),
            "libreoffice": MacAppsFixture.spec(.libreoffice),
        ]
        let file = MacAppSeamFile(roots: [sysApps.path, userApps.path], launchServices: false, specs: specs, floors: floors)
        let url = group.appendingPathComponent("seam.json")
        try JSONEncoder().encode(file).write(to: url)
        setenv(MacAppSeams.key, url.path, 1)
    }

    func runAll() {
        defer { PacksFixture.forceRemove(base) }
        runSpecs()
        runDetection()
        runRejections()
        runCacheAndSeams()
        runBrowse()
        runHTMLPDF()
        runInstall()
        runMatrix()
    }
}

// MARK: - Fixtures

enum MacAppsFixture {
    /// Exercise the exact Security requirement used by the socket, including
    /// in the version-stripped build made by release_config_test.py.
    static func checkHostIdentities(development: Bool) throws {
        let accepted = ["lab", "test", "vm"]
        for variant in accepted + ["tester", ""] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let identifier = "com.permaevidence.briglia.mac." + (variant.isEmpty ? "" : variant + ".") + "host"
            let app = try makeApp(in: dir, .chrome, version: "1.0", signing: .unsigned, bundleId: identifier)
            try sign(app, identifier: identifier)
            let control = MacCodeCheck.validate(app.path, requirement: "identifier \"\(identifier)\"", depth: .deep)
            let check = MacCodeCheck.validate(app.path, requirement: HostPeer.signingRequirement, depth: .deep)
            guard control.ok, check.ok == (development && accepted.contains(variant)) else {
                throw PackStoreError("Unexpected host identity result for \(identifier) (\(control.status), \(check.status))")
            }
        }
    }

    static func fixtureId(_ id: MacAppID) -> String { "org.briglia.fixture.\(id.rawValue)" }

    /// The fixture spec: same folder name and bundle id as production, but a
    /// requirement an ad-hoc signature can satisfy (identifier only).
    static func spec(_ id: MacAppID) -> MacAppSpec {
        var s = MacAppSpec.production(id)
        s.requirement = "identifier \"\(fixtureId(id))\""
        return s
    }

    enum Signing { case valid, otherIdentity, unsigned }

    /// `<dir>/<bundleName>` with Info.plist and a Mach-O executable (a copy
    /// of /usr/bin/true), signed ad hoc (no keychain, no dialog).
    @discardableResult
    static func makeApp(in dir: URL, _ id: MacAppID, version: String, signing: Signing = .valid,
                        bundleId: String? = nil, executable: String? = nil) throws -> URL {
        let spec = MacAppSpec.production(id)
        let app = dir.appendingPathComponent(spec.bundleName)
        let macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let exeName = executable ?? (id == .chrome ? "Google Chrome" : "soffice")
        let info: [String: Any] = [
            "CFBundleIdentifier": bundleId ?? spec.bundleId, "CFBundleShortVersionString": version,
            "CFBundleVersion": version, "CFBundleExecutable": exeName, "CFBundlePackageType": "APPL",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        if !exeName.contains("/") {
            let exe = macos.appendingPathComponent(exeName)
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: exe.path)
            chmod(exe.path, 0o755)
        }
        switch signing {
        case .valid: try sign(app, identifier: fixtureId(id))
        case .otherIdentity: try sign(app, identifier: "org.briglia.fixture.impostor")
        case .unsigned: break
        }
        return app
    }

    static func sign(_ app: URL, identifier: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["--force", "--sign", "-", "--identifier", identifier, app.path]
        p.standardOutput = FileHandle.nullDevice
        let err = Pipe()
        p.standardError = err
        try p.run()
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw PackStoreError("codesign failed: \(text)") }
    }

    /// Start of the first architecture of a universal Mach-O (0 for a thin
    /// one): a byte flipped just after it lies in the signed first page.
    static func firstSliceOffset(_ d: Data) -> Int {
        func be32(_ at: Int) -> Int { d[at..<at + 4].reduce(0) { ($0 << 8) | Int($1) } }
        guard d.count > 28, be32(0) == 0xCAFEBABE, be32(4) > 0 else { return 0 }
        return be32(8 + 8)
    }

    /// Every path below `root` with its type, size and content hash: proof
    /// that detection writes nothing and touches no candidate.
    static func treeDigest(_ root: URL) -> String {
        var lines: [String] = []
        try? PackFS.walk(root.path) { p, st in
            var line = "\(p.dropFirst(root.path.count)) \(st.st_mode) \(st.st_size) \(st.st_mtimespec.tv_sec)"
            if (st.st_mode & S_IFMT) == S_IFREG, let d = FileManager.default.contents(atPath: p) { line += " " + RuntimeFS.sha256(d) }
            lines.append(line)
        }
        return RuntimeFS.sha256(Data(lines.joined(separator: "\n").utf8))
    }
}
#endif
