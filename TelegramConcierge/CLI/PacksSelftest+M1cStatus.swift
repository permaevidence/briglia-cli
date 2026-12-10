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
        runShort("setup-api packs.setup") {
            func reply(_ r: Ran) -> [String: Any] { ((try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any]) ?? [:] }
            func entries(_ r: Ran) -> [[String: Any]] { (reply(r)["packs"] as? [[String: Any]]) ?? [] }
            let marker = group.appendingPathComponent("briglia/pack-setup-layer.json")
            try withServer { server in
                let ua = try commandPin("ua", server: server)                  // the `setup` layer (the default)
                var ub = try commandPin("ub", server: server); ub.layer = "infra"
                var uc = try commandPin("uc", server: server); uc.layer = "onDemand"
                use([ua, ub, uc])
                try? FileManager.default.removeItem(at: marker)
                let run = try runToolWithInput(selfPath, ["setup-api", "packs.setup"], input: "")
                let progress = run.err.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                    .filter { $0["schema"] as? Int == 1 }.compactMap { $0["progress"] as? [String: Any] }
                check("TU86", "setup-api: packs.setup records the setup layer wanted, then installs every setup and infra pack (not an on-demand one), progress as JSON lines on stderr, one reply",
                      run.status == 0 && reply(run)["ok"] as? Bool == true && reply(run)["marked"] as? Bool == true
                      && entries(run).map { $0["id"] as? String ?? "" } == ["ua", "ub"]
                      && entries(run).allSatisfy { $0["outcome"] as? String == "ready" && $0["state"] as? String == "ready" }
                      && FileManager.default.fileExists(atPath: marker.path)
                      && server.hits("/ua.tar.gz") == 1 && server.hits("/ub.tar.gz") == 1 && server.hits("/uc.tar.gz") == 0
                      && Set(progress.compactMap { $0["pack"] as? String }) == ["ua", "ub"], run.out + run.err)
                let again = try runToolWithInput(selfPath, ["setup-api", "packs.setup"], input: "{}")
                check("TU87", "setup-api: packs.setup again with everything ready: ok at once, nothing downloaded again",
                      again.status == 0 && reply(again)["ok"] as? Bool == true
                      && server.hits("/ua.tar.gz") == 1 && server.hits("/ub.tar.gz") == 1, again.out + again.err)
                let bad = try runToolWithInput(selfPath, ["setup-api", "packs.setup"], input: #"{"pack":"ua"}"#)
                check("TU88", "setup-api: packs.setup takes no fields", bad.status == 64, bad.out)
            }
            // In this process (its own data root): the marker is on disk before
            // the first pack is asked for, and a marker that cannot be written
            // means nothing is asked for at all.
            try withServer { server in
                let ug = try commandPin("ug", server: server)
                var uh = try commandPin("uh", server: server); uh.layer = "infra"
                let t = PackPinTable(pins: [ug, uh], platform: PacksFixture.platform)
                let own = PythonPack.setupLayerMarker
                let kept = FileManager.default.contents(atPath: own.path)   // put back afterwards
                defer {
                    try? FileManager.default.removeItem(at: own)
                    if let kept { try? PrivateStorage.writeAtomically(kept, to: own, mode: 0o600) }
                }
                try? FileManager.default.removeItem(at: own)
                final class Seen: @unchecked Sendable { var asked: [String] = []; var markerAtFirst: Bool? }
                let seen = Seen()
                let reply = PackSetupAPI.setupLayer(table: t) { pack, _, _ in
                    if seen.markerAtFirst == nil { seen.markerAtFirst = RuntimeFS.kind(own.path) == .regular }
                    seen.asked.append(pack)
                    return PackRun.exitFailure
                }
                check("TU86b", "setup-api: packs.setup writes the marker before it asks for the first pack, then asks for each in turn",
                      seen.markerAtFirst == true && seen.asked == ["ug", "uh"] && reply["marked"] as? Bool == true,
                      "\(String(describing: seen.markerAtFirst)) \(seen.asked) \(reply)")
                try? FileManager.default.removeItem(at: own)
                try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
                let refused = Seen()
                let failed = PackSetupAPI.setupLayer(table: t) { pack, _, _ in refused.asked.append(pack); return 0 }
                try? FileManager.default.removeItem(at: own)
                check("TU86c", "setup-api: packs.setup with a marker it cannot write: `setup_marker_failed`, and no pack asked for",
                      refused.asked.isEmpty && ((failed["error"] as? [String: Any])?["code"] as? String) == "setup_marker_failed",
                      "\(refused.asked) \(failed)")
            }
            try withServer { server in
                var ud = try commandPin("ud", server: server)
                for k in ud.platforms.keys { ud.platforms[k]?.artifacts[0].sha256 = String(repeating: "0", count: 64) }
                var ue = try commandPin("ue", server: server); ue.layer = "infra"
                use([ud, ue])
                let run = try runToolWithInput(selfPath, ["setup-api", "packs.setup"], input: "")
                let d = entries(run).first { $0["id"] as? String == "ud" }, e = entries(run).first { $0["id"] as? String == "ue" }
                check("TU89", "setup-api: packs.setup reports a download refused after two fingerprint mismatches (`user_must_act`, the engine's text, its cause as `code`) and still asks for the next one",
                      run.status == 0 && reply(run)["ok"] as? Bool == false && d?["outcome"] as? String == "user_must_act"
                      && d?["state"] as? String == "refused" && (d?["code"] as? String ?? "").hasPrefix("hash_mismatch")
                      && (d?["text"] as? String ?? "").contains("fingerprint") && e?["outcome"] as? String == "ready", run.out + run.err)
            }
            try withServer { server in
                var uf = try commandPin("uf", server: server); uf.layer = "infra"
                use([uf])
                let run = try runToolWithInput(selfPath, ["setup-api", "packs.setup"], input: "", extraEnv: ["BRIGLIA_PACK_TEST_FREE_BYTES": "1"])
                let f = entries(run).first
                check("TU90", "setup-api: packs.setup reports a pack the user must act on (`user_must_act` with its text): a full disk",
                      run.status == 0 && reply(run)["ok"] as? Bool == false && f?["outcome"] as? String == "user_must_act"
                      && (f?["text"] as? String ?? "").contains("Free at least"), run.out + run.err)
            }
            // The Mac app lab's pack source: `__pack-lab` writes two minimal
            // packs (setup and infra) and their pin table; served on loopback,
            // packs.setup installs them with nothing but that table.
            try withServer { server in
                let fm = FileManager.default
                let lab = group.appendingPathComponent("lab-source")
                try? fm.removeItem(at: lab)
                let base = server.url("")
                let gen = try runToolWithInput(selfPath, ["__pack-lab", "--dir", lab.path, "--base", base], input: "")
                let pinsFile = lab.appendingPathComponent("pins.json")
                let labPins = (try? JSONDecoder().decode([PackPin].self, from: Data(contentsOf: pinsFile))) ?? []
                for name in ["lab-setup.tar.gz", "lab-infra.tar.gz"] {
                    if let data = fm.contents(atPath: lab.appendingPathComponent("artifacts/" + name).path) {
                        server.set("/" + name, .init(body: data))
                    }
                }
                let run = try runToolWithInput(selfPath, ["setup-api", "packs.setup"], input: "",
                                               extraEnv: ["BRIGLIA_PACK_TEST_PINS": pinsFile.path])
                let ids = Set(entries(run).compactMap { $0["id"] as? String })
                check("TU91", "__pack-lab: its setup and infra packs, served on loopback, install through packs.setup with only its pin table (self-tests pass)",
                      gen.status == 0 && Set(labPins.map(\.layer)) == ["setup", "infra"] && run.status == 0
                      && reply(run)["ok"] as? Bool == true && ids == ["lab-setup", "lab-infra"]
                      && entries(run).allSatisfy { $0["outcome"] as? String == "ready" }
                      && server.hits("/lab-setup.tar.gz") == 1 && server.hits("/lab-infra.tar.gz") == 1,
                      gen.out + gen.err + run.out + run.err)
                let elsewhere = group.appendingPathComponent("lab-elsewhere")
                try? fm.removeItem(at: elsewhere)
                var refusedBases: [String] = []
                for bad in ["http://example.com:8123", "http://user:secret@127.0.0.1:8123", "http://127.0.0.1:0", "http://127.0.0.1"] {
                    let r = try runToolWithInput(selfPath, ["__pack-lab", "--dir", elsewhere.path, "--base", bad], input: "")
                    if r.status != 64 || fm.fileExists(atPath: elsewhere.path) || r.out.contains("secret") { refusedBases.append("\(bad) → \(r.status)") }
                }
                let again = try runToolWithInput(selfPath, ["__pack-lab", "--dir", lab.path, "--base", base], input: "")
                check("TU92", "__pack-lab: a base that is not loopback http with a port (another host, user information, port 0, none) is refused (64), a folder that is not empty is refused (1); neither writes anything",
                      refusedBases.isEmpty && again.status == 1
                      && (try? fm.contentsOfDirectory(atPath: lab.path).sorted()) == ["artifacts", "pins.json"],
                      "\(refusedBases) \(again.out)")
            }
        }
    }

    func runToolWithInput(_ path: String, _ args: [String], input: String, extraEnv: [String: String] = [:]) throws -> Ran {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = try childEnv(["BRIGLIA_PACK_TEST_BACKOFF_MS": "20"].merging(extraEnv) { _, new in new })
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
