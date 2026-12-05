import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c: /status, doctor, setup-api (TU80–TU85)

extension PacksHarness {
    func runM1cStatus() {
        runShort("m1c status lines") {
            let owner = try testOwner()
            let none = PackStatusText.statusLines(table: table, owner: owner)
            check("TU80", "status: with no store and nothing installing /status gains no line (Telegram text unchanged)",
                  none.isEmpty && RuntimeFS.kind(PackStorePaths.root.path) == .absent, "\(none)")
            use([PacksFixture.pin("sa", "1.0"), PacksFixture.pin("sb", "1.0")])
            guard case .acquired(let lock) = PackInstallLock.acquire(ref("sa"), timeout: 2) else { throw PackStoreError("lock") }
            try PackStore.recordRefusal(lock, actualSha256: ["0"], urls: ["x"])
            lock.release()
            let g = try PacksFixture.install(table.pin("sb")!)
            try PackFS.writeJSON(PackRemovingMarker(pid: 1, processStart: nil, startedAt: Date()), PackStorePaths.genSidecar(g.pin, g.generation, "removing"))
            let lines = PackStatusText.statusLines(table: table, owner: try testOwner())
            check("TU81", "status: a refused download and an interrupted removal each get one line with the command that resolves it",
                  lines.contains { $0.contains("refused") && $0.contains("briglia-toolchain retry sa") }
                  && lines.contains { $0.contains("interrupted") && $0.contains("briglia-toolchain remove sb") } && lines.count == 2, "\(lines)")
            PackStatusHooks.register(.init(id: "test-hook", statusLines: { ["Last PDF engine: test"] }, doctorLines: { ["· last PDF engine: test"] }))
            let withHook = PackStatusText.statusLines(table: table, owner: try testOwner())
            let doctor = PackStatusText.doctorLines(table: table)
            PackStatusHooks.unregister("test-hook")
            let without = PackStatusText.statusLines(table: table, owner: try testOwner())
            check("TU82", "status: a registered provider (the macOS apps track's last PDF engine) adds its lines to /status and doctor; unregistered, they go",
                  withHook.last == "Last PDF engine: test" && doctor.last == "· last PDF engine: test" && !without.contains("Last PDF engine: test"),
                  "\(withHook) \(doctor)")
        }
        runShort("m1c setup-api") {
            try withServer { server in
                use([try commandPin("sc", server: server)])
                let st = try runTool(selfPath, ["setup-api", "packs.status"])
                let o = (try? JSONSerialization.jsonObject(with: Data(st.out.utf8))) as? [String: Any]
                let packs = o?["packs"] as? [[String: Any]]
                check("TU83", "setup-api: packs.status answers one JSON object (schema 1) listing each pack with its state",
                      st.status == 0 && o?["schema"] as? Int == 1 && packs?.first?["id"] as? String == "sc"
                      && packs?.first?["state"] as? String == "not_installed", st.out + st.err)
                let ens = try runToolWithInput(selfPath, ["setup-api", "packs.ensure"], input: #"{"pack":"sc"}"#)
                let eo = (try? JSONSerialization.jsonObject(with: Data(ens.out.utf8))) as? [String: Any]
                let progress = ens.err.split(separator: "\n").filter { $0.hasPrefix("{\"progress\"") || $0.contains("\"progress\"") }
                check("TU84", "setup-api: packs.ensure installs (no assistant: in this process), streams JSON progress on stderr, one result on stdout",
                      ens.status == 0 && eo?["ok"] as? Bool == true && eo?["state"] as? String == "ready" && !progress.isEmpty
                      && server.hits("/sc.tar.gz") == 1, ens.out + ens.err)
                let bad = try runToolWithInput(selfPath, ["setup-api", "packs.remove"], input: #"{"pack":"/etc"}"#)
                let bo = (try? JSONSerialization.jsonObject(with: Data(bad.out.utf8))) as? [String: Any]
                let rem = try runToolWithInput(selfPath, ["setup-api", "packs.remove"], input: #"{"pack":"sc"}"#)
                let ro = (try? JSONSerialization.jsonObject(with: Data(rem.out.utf8))) as? [String: Any]
                check("TU85", "setup-api: packs.remove takes pack IDs only and removes through the store's procedure",
                      bo?["ok"] as? Bool == false && ro?["ok"] as? Bool == true && (ro?["freed_bytes"] as? Int ?? 0) > 0
                      && !PackStore.isReady("sc", table: table).isReady, bad.out + rem.out)
            }
        }
    }

    func runToolWithInput(_ path: String, _ args: [String], input: String) throws -> Ran {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = try childEnv(["BRIGLIA_PACK_TEST_BACKOFF_MS": "20"])
        env["PATH"] = "/usr/bin:/bin"
        p.environment = env
        let inp = Pipe(), out = Pipe(), err = Pipe()
        p.standardInput = inp
        p.standardOutput = out
        p.standardError = err
        let t0 = Date()
        try p.run()
        try inp.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try inp.fileHandleForWriting.close()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Ran(status: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self),
                   ms: Date().timeIntervalSince(t0) * 1000)
    }
}
