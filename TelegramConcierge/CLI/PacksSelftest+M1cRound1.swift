import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c round-1 corrections: TU73–TU79c

extension PacksHarness {
    /// A served tool pack whose archive bytes the test keeps (to serve a
    /// same-size tampered copy later).
    func keptPin(_ id: String, server: PacksHTTPServer) throws -> (PackPin, Data) {
        let tgz = try PacksTar.tgz([.dir("\(id)-1.0"), .dir("\(id)-1.0/bin"), .file("\(id)-1.0/bin/\(id)", "#!/bin/sh\necho ok \"$@\"\n", mode: 0o755)])
        var pin = servedPin(id, [PacksServed(path: "/\(id).tar.gz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "\(id)-1.0/", to: "")])],
                            server: server)
        for k in pin.platforms.keys { pin.platforms[k]?.commands = [PackCommand(name: id, member: "bin/\(id)")] }
        return (pin, tgz)
    }

    func damage(_ id: String, generation: Int) throws {
        let g = PackStorePaths.genDir(ref(id), generation)
        let m = g.appendingPathComponent("bin/\(id)")
        chmod(g.appendingPathComponent("bin").path, 0o755); chmod(m.path, 0o755)
        try Data("#!/bin/sh\necho damaged\n#pad\n".utf8).write(to: m)
    }

    func runM1cRoundOne() {
        runShort("m1c r1 repair refusal retry") {
            try withServer { server in
                let (pin, tgz) = try keptPin("ra", server: server)
                use([pin])
                _ = try install("ra")
                try damage("ra", generation: 1)
                var bad = tgz
                bad[bad.count - 1] ^= 0xff
                server.set("/ra.tar.gz", .init(body: bad))
                let fix = toolchain(["fix", "ra"])
                server.set("/ra.tar.gz", .init(body: tgz))
                let retry = toolchain(["retry", "ra"])
                let sel = PackStore.select(table.pin("ra")!, platform: PacksFixture.platform)
                check("TU73", "retry: a refusal left by a failed repair beside g1 is cleared and the repair made (a new generation published, g1 retired; the refused attempt's g2 is never reused)",
                      fix.code == 69 && retry.code == 0 && !PackStore.isRefused(ref("ra")) && sel?.gen.generation == 3
                      && PackStore.generations(of: ref("ra")).first { $0.generation == 1 }?.retired == true,
                      "refused=\(PackStore.isRefused(ref("ra"))) sel=\(String(describing: sel)) gens=\(PackStore.generations(of: ref("ra")).map { "g\($0.generation) retired=\($0.retired) complete=\($0.hasComplete)" }) \(retry)")
            }
        }
        run("m1c r1 cancel") {
            try withServer { server in
                use([try commandPin("rc", server: server)])
                let owner = try testOwner()
                owner.networkIsConstrained = { true }
                _ = owner.request("rc", pins: table.digest, origin: .background)
                usleep(300_000)
                let c = PackOwnerSocket.handle("pack_cancel", ["pack": "rc"], owner: owner)
                let r = owner.waitForJob("rc", timeout: 10)
                owner.networkIsConstrained = { false }
                usleep(500_000)
                check("TU74", "cancel: `remove` cancels an owner job that is still waiting for a network; it never downloads afterwards",
                      (c["cancelled"] as? [String]) == ["rc"] && r?.outcome == .cancelled && server.hits("/rc.tar.gz") == 0, "\(c) \(String(describing: r))")

                // A slow dependency download (16-byte chunks, 150 ms apart).
                var dep = try commandPin("rdep", server: server)
                let depData = try PacksTar.tgz([.dir("rdep-1.0"), .dir("rdep-1.0/bin"), .file("rdep-1.0/bin/rdep", "#!/bin/sh\n", mode: 0o755)])
                server.set("/rdep.tar.gz", .init(body: depData, chunk: 16, pauseMicros: 150_000))
                for k in dep.platforms.keys {
                    dep.platforms[k]?.artifacts[0].sha256 = RuntimeFS.sha256(depData)
                    dep.platforms[k]?.artifacts[0].size = Int64(depData.count)
                }
                var top = try commandPin("rtop", server: server)
                top.dependsOn = ["rdep"]
                use([dep, top])
                let owner2 = try testOwner()
                let launches = PacksSendLog()          // records every pack a supervisor is about to start for
                owner2.willLaunchHookForTesting = { p in _ = launches.attempt(p) }
                _ = owner2.request("rtop", pins: table.digest, origin: .launcher)
                _ = waitFor(10) { server.hits("/rdep.tar.gz") > 0 }
                let cancelled = owner2.cancel("rtop")
                let r2 = owner2.waitForJob("rtop", timeout: 60)
                check("TU75", "cancel: removing a pack while its dependency installs stops the pack's job before its own supervisor starts",
                      cancelled == ["rtop"] && r2?.outcome == .cancelled && server.hits("/rtop.tar.gz") == 0
                      && launches.delivered == ["rdep"], "\(String(describing: r2)) launches \(launches.delivered)")
            }
        }
        runShort("m1c r1 remove cancels") {
            try withServer { server in
                use([try commandPin("rx", server: server)])
                let owner = try testOwner()
                owner.networkIsConstrained = { true }
                let sock = PacksOwnerSocketServer(path: ownerSocketPath) { PackOwnerSocket.handle($0["type"] as? String ?? "", $0, owner: owner) }
                defer { sock?.stop() }
                _ = owner.request("rx", pins: table.digest, origin: .background)
                let rem = toolchain(["remove", "rx"])
                let r = owner.waitForJob("rx", timeout: 10)
                check("TU74b", "cancel: `briglia-toolchain remove` asks the running assistant to cancel its job first (nothing on disk yet)",
                      rem.code == 0 && sock?.types("pack_cancel") == 1 && r?.outcome == .cancelled && server.hits("/rx.tar.gz") == 0, "\(rem) \(String(describing: r))")
            }
        }
        run("m1c r1 closure") {
            try withServer { server in
                let leaf = try commandPin("rleaf", server: server)
                let mid = PacksFixture.pin("rmid", "1.0", deps: ["rleaf"])
                var top = PacksFixture.pin("rtp", "1.0", deps: ["rmid"])
                for k in top.platforms.keys { top.platforms[k]?.commands = [PackCommand(name: "rtp", member: "bin/rtp")] }
                use([leaf, mid, top])
                try PacksFixture.install(mid)
                try PacksFixture.install(top)
                let owner = try testOwner()
                let a = owner.request("rtp", pins: table.digest, origin: .explicit)
                let r = owner.waitForJob("rtp", timeout: 30)
                check("TU76", "closure: with top and middle installed and the leaf missing, the job ensures the leaf (transitively)",
                      a.state == .installing && r?.outcome == .alreadyComplete && PackStore.isReady("rleaf", table: table).isReady
                      && server.hits("/rleaf.tar.gz") == 1 && owner.status("rtp").state == .ready, "\(a) \(String(describing: r))")

                var gone = try commandPin("rgone", server: server)
                for k in gone.platforms.keys { gone.platforms[k]?.artifacts[0].urls = [server.url("/nothing.tar.gz")] }
                var up = PacksFixture.pin("rup", "1.0", deps: ["rgone"])
                for k in up.platforms.keys { up.platforms[k]?.commands = [PackCommand(name: "rup", member: "bin/rup")] }
                use([gone, up])
                try PacksFixture.install(up)
                let owner2 = try testOwner()
                _ = owner2.request("rup", pins: table.digest, origin: .explicit)
                _ = owner2.waitForJob("rup", timeout: 30)
                let st = owner2.status("rup")
                check("TU77", "closure: a failed dependency is not masked by the pack's own generation (status `failed`, the dependency named)",
                      st.state == .failed && st.report?.details["dependency"] == "rgone", "\(st)")
            }
        }
        runShort("m1c r1 closure wait") {
            let dep = PacksFixture.pin("wdep", "1.0")
            var top = PacksFixture.pin("wtop", "1.0", deps: ["wdep"])
            for k in top.platforms.keys { top.platforms[k]?.commands = [PackCommand(name: "wtop", member: "bin/wtop")] }
            use([dep, top])
            try PacksFixture.install(top)
            let w = toolchain(["wait", "wtop", "--timeout", "20"])
            check("TU77b", "closure: `wait` does not report a pack ready while its dependency is missing",
                  w.code != 0 && !w.lines.contains { $0.contains("is ready") }, "\(w)")
        }
        runShort("m1c r1 records") {
            try withServer { server in
                use([try commandPin("rr", server: server)])
                let owner = try testOwner()
                _ = owner.request("rr", pins: table.digest, origin: .explicit)
                _ = owner.waitForJob("rr", timeout: 30)
                let me = PackProcessRef.current
                let url = PackStorePaths.pinnedDir.appendingPathComponent("\(me.pid)-\(me.start ?? 0).json")
                let before = (try? PackFS.readJSON(PackPinnedRecord.self, url))??.selections["rr"]?.generation
                try damage("rr", generation: 1)
                let fix = toolchain(["fix", "rr"])
                _ = PackOwnerSocket.handle("pack_invalidate", ["pack": "rr"], owner: owner)
                let after = (try? PackFS.readJSON(PackPinnedRecord.self, url))??.selections["rr"]?.generation
                _ = toolchain(["remove", "rr"])
                _ = PackOwnerSocket.handle("pack_invalidate", ["pack": "rr"], owner: owner)
                check("TU78", "records: after a repair elsewhere the live record follows the new selection; with nothing selected it goes",
                      before == 1 && fix.code == 0 && after == 2 && RuntimeFS.kind(url.path) == .absent, "\(String(describing: before)) \(String(describing: after)) \(fix)")
                let mismatch = PackOwnerSocket.handle("pack_status", ["pack": "rr", "pins": String(repeating: "d", count: 64)], owner: owner)
                check("TU79c", "release binding: a status request from another release answers release_mismatch, never `ready`",
                      mismatch["state"] as? String == "release_mismatch" && owner.activePacks.isEmpty, "\(mismatch)")
            }
        }
        run("m1c r1 network") {
            final class Box: @unchecked Sendable { var report: ((Bool) -> Void)? }
            let silent = PackNetwork(source: { _ in NSObject() })
            silent.firstObservationWait = 0.2
            let box = Box()
            let later = PackNetwork(source: { r in box.report = r; return NSObject() })
            later.firstObservationWait = 0.2
            let first = later.isConstrained
            box.report?(false)
            let second = later.isConstrained
            let metered = PackNetwork(source: { r in r(true); return NSObject() })
            let free = PackNetwork(source: { r in r(false); return NSObject() })
            check("TU79", "network: before the monitor's first report the path counts as constrained (background waits); then its reports decide",
                  silent.isConstrained && first && !second && metered.isConstrained && !free.isConstrained && !PackNetwork(source: nil).isConstrained)
        }
    }
}
