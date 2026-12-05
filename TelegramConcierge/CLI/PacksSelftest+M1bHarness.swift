import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b harness helpers: served pins, installs in-process and in children

struct PacksServed {
    var path: String
    var data: Data
    var kind: String
    var extract: [PackExtract]
    var extraURLs: [String] = []
}

extension PacksHarness {
    /// A pin whose artifacts are served by `server` at their paths.
    func servedPin(_ id: String, _ arts: [PacksServed], server: PacksHTTPServer, members: [PackMember] = [],
                   selfTest: PackSelfTestSpec? = nil, installed: Int64 = 1 << 20, peak: Int64 = 8 << 20,
                   deps: [String] = []) -> PackPin {
        var pp = PackPlatformPin(provider: .private)
        pp.installedBytes = installed
        pp.peakBytes = peak
        pp.members = members
        pp.artifacts = arts.map { a in
            server.set(a.path, .init(body: a.data))
            return PackArtifact(name: (a.path as NSString).lastPathComponent, urls: [server.url(a.path)] + a.extraURLs,
                                sha256: RuntimeFS.sha256(a.data), size: Int64(a.data.count), kind: a.kind, extract: a.extract)
        }
        var pin = PackPin(id: id, version: "1.0")
        pin.names = ["en": "Test \(id)", "it": "Prova \(id)"]
        pin.dependsOn = deps
        pin.selfTest = selfTest
        pin.platforms[PacksFixture.platform.rawValue] = pp
        return pin
    }

    func use(_ pins: [PackPin]) { table = PackPinTable(pins: pins, platform: PacksFixture.platform) }

    func installEnv(_ extra: [String: String] = [:]) throws -> [String: String] {
        var env = try childEnv(extra)
        env["BRIGLIA_PACK_TEST_BACKOFF_MS"] = env["BRIGLIA_PACK_TEST_BACKOFF_MS"] ?? "20"
        return env
    }

    /// The coordinator in THIS process (the supervisor is a child).
    func install(_ id: String, env extra: [String: String] = [:], hints: [PackAddressHint] = [], retry: Bool = false) throws -> PackInstallResult {
        PackInstaller.install(id, table: table, hints: hints, retryRefusal: retry, binary: selfPath, environment: try installEnv(extra))
    }

    /// The coordinator in a CHILD (`--op install`), so a test can kill it.
    func startInstallChild(_ id: String, env extra: [String: String] = [:]) throws -> (Process, Pipe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: selfPath)
        p.arguments = ["__packs-selftest", "--op", "install", "--pack", id]
        p.environment = try installEnv(extra)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        return (p, out)
    }

    func childResult(_ p: Process, _ out: Pipe) -> String {
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self).split(separator: "\n").last { $0.hasPrefix("RESULT") }.map(String.init) ?? ""
    }

    func ref(_ id: String) -> PackPinRef {
        let pin = table.pin(id)!
        return PackPinRef(pack: id, version: pin.version, digest: pin.digest(for: PacksFixture.platform)!)
    }

    /// Nothing of an attempt left: no record, no reservation, no scratch,
    /// no markerless generation, the install lock free.
    func attemptLeftovers(_ id: String) -> [String] {
        let r = ref(id)
        var out: [String] = []
        if RuntimeFS.kind(PackStorePaths.pinFile(r, "attempt.json").path) != .absent { out.append("attempt record") }
        if PackStore.reservations().contains(where: { $0.name.hasPrefix(r.pin32) }) { out.append("reservation") }
        if PackFS.names(in: PackStorePaths.tmpDir).contains(where: { $0.hasPrefix(r.pin32) }) { out.append("scratch") }
        if PackStore.generations(of: r).contains(where: { !$0.hasComplete && $0.dir != .absent }) { out.append("unfinished generation") }
        if case .busy = PackFlock.take(PackStorePaths.pinFile(r, "lock"), mode: .exclusive, create: false) { out.append("lock held") }
        return out
    }

    func waitFor(_ seconds: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; usleep(50_000) }
        return cond()
    }

    func attempt(_ id: String) -> PackAttemptRecord? { (try? PackStore.attempt(ref(id))) ?? nil }

    func withServer(_ body: (PacksHTTPServer) throws -> Void) throws {
        guard let s = PacksHTTPServer() else { throw PackStoreError("loopback server failed") }
        defer { s.stop() }
        try body(s)
    }

    /// A tar.gz pack: `<id>-1.0/bin/<id>` (a script printing "ok <args>").
    func toolPin(_ id: String, server: PacksHTTPServer, script: String? = nil, selfTest: PackSelfTestSpec? = nil,
                 extra: [PacksTar.Member] = []) throws -> PackPin {
        let body = script ?? "#!/bin/sh\necho ok \"$@\"\n"
        let tgz = try PacksTar.tgz([.dir("\(id)-1.0"), .dir("\(id)-1.0/bin"), .file("\(id)-1.0/bin/\(id)", body, mode: 0o755)] + extra)
        return servedPin(id, [PacksServed(path: "/\(id).tar.gz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "\(id)-1.0/", to: "")])],
                         server: server, selfTest: selfTest)
    }

    func outcome(_ r: PackInstallResult) -> String {
        "\(r.outcome.rawValue)\(r.report.map { " \($0.step.rawValue)/\($0.cause.rawValue) \($0.details)" } ?? "")"
    }
}

extension PacksSelftestOps {
    /// `--op zip-list --pack <file>`: the zip reader in a child process.
    static func zipList(_ path: String) {
        do { let e = try PackZipReader.list(URL(fileURLWithPath: path)); print("RESULT \(e.count) entries") }
        catch { print("VIOLATION \(error)") }
        fflush(stdout)
    }

    /// `--op install --pack X`: a coordinator in a child process.
    static func install(_ pack: String) {
        let r = PackInstaller.install(pack, table: PackPinTable.compiled)
        print("RESULT \(r.outcome.rawValue) \(r.report?.cause.rawValue ?? "-")")
        fflush(stdout)
    }
}
