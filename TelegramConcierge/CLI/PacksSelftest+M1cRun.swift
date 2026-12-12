import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c: `__pack-run` through real launchers (TU30–TU45)

extension PacksHarness {
    func runM1cRun() {
        runShort("m1c pack-run ready") { try runReadyCases() }
        runShort("m1c pack-run not ready") { try runNotReadyCases() }
        runShort("m1c pack-run owner") { try runOwnerSocketCases() }
    }

    private func runReadyCases() throws {
        let script = "#!/bin/sh\nprintf 'args:'; for a in \"$@\"; do printf '[%s]' \"$a\"; done; echo; echo \"FOO=$FOO\"; [ \"$1\" = sleep ] && sleep 4; exit 3\n"
        var pin = scriptPin("tr", cmd: "trun", script: script, env: ["FOO": "{gen:tr}/bin"])
        pin.version = "1.0"
        use([pin])
        let g = try installScript(pin, cmd: "trun", script: script)
        let l = try launcher("tr", "trun")
        let r = try runTool(l, ["one", "t w o"])
        let genBin = PackStorePaths.genDir(g.pin, g.generation).appendingPathComponent("bin").path
        check("TU30", "pack-run: a ready pack execs its member with the arguments unchanged and returns its exit status",
              r.status == 3 && r.out.contains("args:[one][t w o]"), "\(r)")
        check("TU31", "pack-run: the recipe's environment names the admitted generation ({gen:<pack>})",
              r.out.contains("FOO=\(genBin)") || r.out.contains("FOO=\(PackStore.realPath(genBin) ?? "?")"), r.out)

        // The running tool holds the admission lock: removal is refused.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: l)
        p.arguments = ["sleep"]
        var env = try childEnv()
        env["PATH"] = "/usr/bin:/bin"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        usleep(1_000_000)
        let busy = PackStore.remove("tr", oldOnly: false, table: table)
        p.waitUntilExit()
        let after = PackStore.remove("tr", oldOnly: false, table: table)
        check("TU32", "pack-run: the exec'd tool inherits the .use lock, so `remove` is refused while it runs and succeeds after",
              busy.refusedCount == 1 && after.refusedCount == 0 && after.freedBytes > 0, "\(busy) \(after)")

        // A command whose member is not a file of the selected version.
        var bad = scriptPin("tb", cmd: "tb", script: "#!/bin/sh\n")
        for k in bad.platforms.keys { bad.platforms[k]?.commands = [PackCommand(name: "tb", member: "bin/other")] }
        use([bad])
        try installScript(bad, cmd: "tb", script: "#!/bin/sh\n")
        let lb = try launcher("tb", "tb")
        let rb = try runTool(lb)
        check("TU33", "pack-run: a command naming no file member of the selected version is refused (69), never run",
              rb.status == 69 && report(rb.err)?.details["reason"]?.contains("not a file") == true, "\(rb)")

        // Start-up cost (§6.5 target < 30 ms; measured, recorded in evidence).
        let quick = scriptPin("tq", cmd: "tq", script: "#!/bin/sh\nexit 0\n")
        use([quick])
        try installScript(quick, cmd: "tq", script: "#!/bin/sh\nexit 0\n")
        let lq = try launcher("tq", "tq")
        var times: [Double] = []
        for _ in 0..<15 { times.append(try runTool(lq).ms) }
        let median = times.sorted()[times.count / 2]
        // The same binary refusing an empty command line at once: its own
        // start-up, measured alongside (a slow shared runner slows both).
        // The bare run takes the same path as a launcher up to pack-run's
        // argument check (the dispatch comes before any assistant start-up)
        // and stops there, so the difference is the launcher's own cost:
        // its shell script, pack-run's store, pin and lock work, and the
        // tool's exec. That cost stays limited: under 100 ms, or under three
        // bare start-ups on a machine slow enough that one bare start-up
        // takes over 33 ms. When nothing is wrong the launcher's own cost
        // is about one bare start-up, so a machine that is slow at every
        // step alike stays inside the limit. A launcher that waited on a
        // lock, retried, tried the network or started assistant services
        // would go past it on a fast machine or a slow one.
        var bare: [Double] = []
        for _ in 0..<15 { bare.append(try runTool(selfPath, ["__pack-run"]).ms) }
        let alone = bare.sorted()[bare.count / 2]
        print("  · launcher start-up: median \(String(format: "%.1f", median)) ms over 15 runs (debug build, Process overhead included); the binary alone \(String(format: "%.1f", alone)) ms")
        check("TU34", "pack-run: a launcher run completes quickly (median under 150 ms in this debug selftest; on a slower machine, under 1 s, with the launcher's own cost (the median less the binary's bare start-up measured alongside) under 100 ms or three bare start-ups, whichever is larger; the release figure is measured separately)",
              median < 150 || (median < 1000 && median - alone < max(100, 3 * alone)), "\(median) ms, the binary alone \(alone) ms")
    }

    private func runNotReadyCases() throws {
        try withServer { server in
            var pin = try toolPin("tn", server: server)
            for k in pin.platforms.keys { pin.platforms[k]?.commands = [PackCommand(name: "tn", member: "bin/tn")] }
            use([pin])
            let l = try launcher("tn", "tn")
            let r = try runTool(l)
            check("TU35", "pack-run: not installed and no running assistant: exit 69 assistant_not_running, nothing downloaded",
                  r.status == 69 && report(r.err)?.cause == .assistant_not_running && server.hits("/tn.tar.gz") == 0
                  && attempt("tn") == nil, "\(r)")
            let sock = PacksOwnerSocketServer(path: ownerSocketPath) { _ in ["state": "installing", "pack": "tn"] }
            defer { sock?.stop() }
            let stale = try launcher("tn", "tn", pins: String(repeating: "e", count: 64))
            let rs = try runTool(stale)
            check("TU36", "pack-run: a launcher of another release never asks for an install (69 release_mismatch, no request sent)",
                  rs.status == 69 && report(rs.err)?.cause == .release_mismatch && sock?.count == 0, "\(rs) \(sock?.count ?? -1)")
            _ = try launcher("tn", "tn")        // this release's launcher again
            let ri = try runTool(l)
            let st = statusJSON(ri.err)
            check("TU37", "pack-run: not installed with an assistant: one request carrying this binary's pin table, exit 75 with the status JSON",
                  ri.status == 75 && st?["state"] as? String == "installing" && st?["wait"] as? String == "briglia-toolchain wait tn"
                  && sock?.types("pack_request") == 1 && sock?.requests.first?["pins"] as? String == table.digest
                  && sock?.requests.first?["origin"] as? String == "launcher", "\(ri)")
            sock?.stop()
            // Refused and damaged answer without an assistant.
            guard case .acquired(let lock) = PackInstallLock.acquire(ref("tn"), timeout: 2) else { throw PackStoreError("lock") }
            try PackStore.recordRefusal(lock, actualSha256: ["0"], urls: ["x"])
            lock.release()
            let rr = try runTool(l)
            check("TU38", "pack-run: a refused pin reports step refused with the retry command (69), without the assistant",
                  rr.status == 69 && report(rr.err)?.step == .refused && report(rr.err)?.nextActions.contains("briglia-toolchain retry tn") == true, "\(rr)")
        }
        let script = "#!/bin/sh\necho ok\n"
        let dmg = scriptPin("td", cmd: "td", script: script)
        use([dmg])
        let g = try installScript(dmg, cmd: "td", script: script)
        let member = PackStorePaths.genDir(g.pin, g.generation).appendingPathComponent("bin/td")
        let bin = member.deletingLastPathComponent()
        chmod(bin.path, 0o755); chmod(member.path, 0o755)
        try Data("#!/bin/sh\necho tampered\n".utf8).write(to: member)
        let rd = try runTool(try launcher("td", "td"))
        check("TU39", "pack-run: a damaged version (a member of the wrong size) is never run: 69 with `fix`",
              rd.status == 69 && !rd.out.contains("tampered") && report(rd.err)?.nextActions.contains("briglia-toolchain fix td") == true, "\(rd)")
        let invalid = try runTool(try launcher("td", "td", profile: "../x"))
        check("TU40", "pack-run: a launcher naming an invalid profile is refused before any path is read (69)", invalid.status == 69, "\(invalid)")
    }

    private func runOwnerSocketCases() throws {
        try withServer { server in
            var pin = try toolPin("to", server: server)
            for k in pin.platforms.keys { pin.platforms[k]?.commands = [PackCommand(name: "to", member: "bin/to")] }
            use([pin])
            let owner = try testOwner()
            let sock = PacksOwnerSocketServer(path: ownerSocketPath) { PackOwnerSocket.handle($0["type"] as? String ?? "", $0, owner: owner) }
            defer { sock?.stop() }
            let l = try launcher("to", "to")
            let first = try runTool(l, ["x"])
            _ = owner.waitForJob("to", timeout: 30)
            let second = try runTool(l, ["x"])
            check("TU41", "pack-run: the owner (real socket handler) starts the install the launcher asked for; the next run executes it",
                  first.status == 75 && second.status == 0 && second.out.contains("ok x") && server.hits("/to.tar.gz") == 1, "\(first) \(second)")
            let mismatch = PackOwnerSocket.handle("pack_request", ["pack": "to", "pins": String(repeating: "f", count: 64), "origin": "launcher"], owner: owner)
            check("TU42", "owner: a request from another release answers release_mismatch and starts nothing",
                  mismatch["state"] as? String == "release_mismatch" && owner.activePacks.isEmpty
                  && (mismatch["report"] as? [String: Any])?["cause"] as? String == "release_mismatch", "\(mismatch)")
            let hostile = PackOwnerSocket.handle("pack_request", ["pack": "../etc", "pins": table.digest], owner: owner)
            check("TU43", "owner: pack IDs only over the socket", hostile["state"] as? String == "failed" && owner.activePacks.isEmpty, "\(hostile)")
        }
    }
}
