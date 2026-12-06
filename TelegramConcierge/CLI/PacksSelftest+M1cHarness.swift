import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c harness: short groups (socket paths), script packs, a fake owner socket

/// A JSON-lines Unix-socket server answering like the assistant's
/// AppChatSocketServer does for pack requests (the real `PackOwnerSocket`
/// handler behind it), counting what it receives.
final class PacksOwnerSocketServer: @unchecked Sendable {
    let path: String
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var received: [[String: Any]] = []
    let handler: ([String: Any]) -> [String: Any]

    init?(path: String, handler: @escaping ([String: Any]) -> [String: Any]) {
        self.path = path
        self.handler = handler
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        unlink(path)
        #if canImport(Glibc)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        let s = socket(AF_UNIX, stream, 0)
        guard s >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in bytes.withUnsafeBytes { dst.copyBytes(from: $0) } }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0, listen(s, 8) == 0 else { close(s); return nil }
        fd = s
        Thread.detachNewThread { [self] in self.acceptLoop(s) }
    }

    var requests: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return received }
    var count: Int { requests.count }
    func types(_ t: String) -> Int { requests.filter { $0["type"] as? String == t }.count }

    func stop() {
        if fd >= 0 { shutdown(fd, Int32(SHUT_RDWR)); close(fd); fd = -1 }
        unlink(path)
    }

    private func acceptLoop(_ s: Int32) {
        while true {
            let c = accept(s, nil, nil)
            if c < 0 { if errno == EINTR { continue }; return }
            Thread.detachNewThread { [self] in self.serve(c) }
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        var buf = [UInt8](), chunk = [UInt8](repeating: 0, count: 4096)
        while !buf.contains(10) {
            let n = read(c, &chunk, chunk.count)
            if n <= 0 { return }
            buf += chunk.prefix(n)
        }
        let line = Data(buf.prefix { $0 != 10 })
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        lock.lock(); received.append(o); lock.unlock()
        var reply = handler(o)
        reply["type"] = "pack_result"
        if let ref = o["ref"] { reply["ref"] = ref }
        if let d = try? JSONSerialization.data(withJSONObject: reply) {
            let out = [UInt8](d) + [10]
            _ = out.withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
        }
    }
}

extension PacksHarness {
    /// A group under a short path in /tmp: Unix socket paths are limited to
    /// 104 bytes, and the assistant's socket lives at
    /// `$XDG_DATA_HOME/briglia/app-chat.sock`.
    func runShort(_ name: String, _ body: () throws -> Void) {
        if let only, !name.lowercased().contains(only.lowercased()) { return }
        print("\n— \(name)")
        let short = URL(fileURLWithPath: "/tmp/bpk-\(RuntimeFS.randomHex(4))", isDirectory: true)
        group = short
        try? FileManager.default.createDirectory(at: short, withIntermediateDirectories: true)
        PackStorePaths.rootOverride = short.appendingPathComponent("briglia-packs")
        RuntimePaths.dataRootOverride = short
        table = PackPinTable(pins: [], platform: PacksFixture.platform)
        unsetenv("BRIGLIA_PACK_TEST_FREE_BYTES")
        defer { PacksFixture.forceRemove(short) }
        do { try body() } catch { setupFailed(name, "\(error)") }
    }

    /// The default profile's socket path for this group (the child's
    /// `XDG_DATA_HOME` is the group folder).
    var ownerSocketPath: String { group.appendingPathComponent("briglia/app-chat.sock").path }

    /// A pin with one script member `bin/<cmd>` and a command for it.
    func scriptPin(_ id: String, cmd: String, script: String, env: [String: String] = [:], deps: [String] = []) -> PackPin {
        let data = Data(script.utf8)
        var pin = PacksFixture.pin(id, "1.0", deps: deps,
                                   members: [PackMember(path: "bin", type: .dir),
                                             PackMember(path: "bin/\(cmd)", type: .file, size: Int64(data.count), sha256: RuntimeFS.sha256(data))])
        for p in PackPlatform.allCases { pin.platforms[p.rawValue]?.commands = [PackCommand(name: cmd, member: "bin/\(cmd)", env: env)] }
        return pin
    }

    /// Publishes a generation whose `bin/<cmd>` is the executable script.
    @discardableResult
    func installScript(_ pin: PackPin, cmd: String, script: String) throws -> PackGenRef {
        let r = PacksFixture.ref(pin)
        guard case .acquired(let lock) = PackInstallLock.acquire(r, timeout: 5) else { throw PackStoreError("install lock busy") }
        defer { lock.release() }
        let (n, dir) = try PackStore.allocateGeneration(lock, attemptId: RuntimeFS.randomHex(8))
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appendingPathComponent(cmd)
        try Data(script.utf8).write(to: file)
        chmod(file.path, 0o755)
        let marker = PackCompleteMarker(pack: pin.id, version: pin.version, pinDigest: r.digest, generation: n, platform: PacksFixture.platform.rawValue,
                                        members: try PackPayload.members(dir), selfTest: .init(result: "passed", seconds: 0), dependsOn: [], publishedAt: Date())
        try PackStore.publish(lock, marker: marker)
        try PackStore.clearAttempt(lock)
        return PackGenRef(pin: r, generation: n)
    }

    /// Writes a launcher for `pin`/`cmd` (this binary, default profile) into
    /// `<group>/bin` and returns its path.
    func launcher(_ pack: String, _ cmd: String, pins: String? = nil, profile: String = "default") throws -> String {
        let dir = group.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = PackLaunchers.packLauncher(binary: selfPath, pack: pack, command: cmd, profile: profile, pins: pins ?? table.digest)
        let w = PackLaunchers.write(text, name: cmd, in: dir)
        guard w == .written || w == .unchanged else { throw PackStoreError("launcher not written: \(w)") }
        return dir.appendingPathComponent(cmd).path
    }

    struct Ran { var status: Int32; var out: String; var err: String; var ms: Double }

    /// Runs a program with the group's environment (`XDG_DATA_HOME`, the
    /// injected pins), capturing stdout and stderr.
    func runTool(_ path: String, _ args: [String] = [], env extra: [String: String] = [:], timeout: TimeInterval = 30) throws -> Ran {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = try childEnv(extra)
        if extra["PATH"] == nil { env["PATH"] = "/usr/bin:/bin" }
        // An activated venv of whoever runs the selftest is not the test's (M2b).
        if extra["VIRTUAL_ENV"] == nil { env.removeValue(forKey: "VIRTUAL_ENV") }
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let t0 = Date()
        try p.run()
        let killer = DispatchWorkItem { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return Ran(status: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self),
                   ms: Date().timeIntervalSince(t0) * 1000)
    }

    /// The failure report a launcher printed, decoded.
    func report(_ s: String) -> PackFailureReport? {
        for line in s.split(separator: "\n") where line.contains("briglia_pack_failure") {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let r = o["briglia_pack_failure"], let d = try? JSONSerialization.data(withJSONObject: r) else { continue }
            return try? JSONDecoder().decode(PackFailureReport.self, from: d)
        }
        return nil
    }

    func statusJSON(_ s: String) -> [String: Any]? {
        for line in s.split(separator: "\n") where line.contains("briglia_pack_status") {
            if let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { return o["briglia_pack_status"] as? [String: Any] }
        }
        return nil
    }

    /// A pack owner for this group's table whose supervisors run this
    /// binary with the group's environment.
    func testOwner() throws -> PackOwner {
        let o = PackOwner(table: table)
        o.binary = selfPath
        o.environment = try installEnv()
        o.networkIsConstrained = { false }
        return o
    }
}
