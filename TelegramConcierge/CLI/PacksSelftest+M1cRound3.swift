import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c round-3 corrections: TU86b, TU86c, TU91, TU92

extension PacksHarness {
    func runM1cRoundThree() {
        run("m1c r3 cancel at supervisor start") {
            try withServer { server in
                use([try commandPin("ss", server: server)])
                let owner = try testOwner()
                owner.cancelWaitSeconds = 2
                let pause = group.appendingPathComponent("pause-ss")
                owner.environment?["BRIGLIA_PACK_TEST_PAUSE"] = "supervisor-before-signals:\(pause.path)"
                _ = owner.request("ss", pins: table.digest, origin: .explicit)
                guard waitFor(20, { RuntimeFS.kind(pause.path + ".reached") != .absent }) else { throw PackStoreError("the supervisor never started") }
                let answer = PackOwnerSocket.handle("pack_cancel", ["pack": "ss"], owner: owner)
                FileManager.default.createFile(atPath: pause.path, contents: Data())
                let r = owner.waitForJob("ss", timeout: 40)
                check("TU86b", "cancel: a supervisor still starting up (SIGTERM ignored, its signal source not yet made) when the cancel lands reads it later (stdin EOF) and installs nothing; the answer says it had not ended",
                      answer["ended"] as? Bool == false && r != nil && r?.outcome != .installed && !PackStore.isReady("ss", table: table).isReady
                      && !PackStore.generations(of: ref("ss")).contains { $0.hasComplete } && server.hits("/ss.tar.gz") == 0,
                      "\(answer) \(String(describing: r))")
            }
        }
        runShort("m1c r3 remove pending") {
            try withServer { server in
                use([try commandPin("sp", server: server)])
                let owner = try testOwner()
                owner.cancelWaitSeconds = 2
                let pause = group.appendingPathComponent("pause-sp")
                owner.environment?["BRIGLIA_PACK_TEST_PAUSE"] = "supervisor-before-signals:\(pause.path)"
                let sock = PacksOwnerSocketServer(path: ownerSocketPath) { PackOwnerSocket.handle($0["type"] as? String ?? "", $0, owner: owner) }
                defer { sock?.stop() }
                _ = owner.request("sp", pins: table.digest, origin: .explicit)
                guard waitFor(20, { RuntimeFS.kind(pause.path + ".reached") != .absent }) else { throw PackStoreError("the supervisor never started") }
                let rem = toolchain(["remove", "sp"])
                FileManager.default.createFile(atPath: pause.path, contents: Data())
                _ = owner.waitForJob("sp", timeout: 40)
                check("TU86c", "cancel: `remove` whose cancellation has not finished is not a success (75, cancel_pending)",
                      rem.code == 75 && rem.lines.contains { $0.contains("cancel_pending") } && !PackStore.isReady("sp", table: table).isReady, "\(rem)")
            }
        }
        runShort("m1c r3 renderers") {
            let dep = PacksFixture.pin("vdep", "1.0")
            var top = PacksFixture.pin("vtop", "1.0", deps: ["vdep"])
            for k in top.platforms.keys { top.platforms[k]?.commands = [PackCommand(name: "vtop", member: "bin/vtop")] }
            use([dep, top])
            try PacksFixture.install(top)
            let line = PackStatusText.stateLine(table.pin("vtop")!, table: table)
            let js = PackStatusText.json(table: table, owner: nil)
            let entry = (js["packs"] as? [[String: Any]])?.first { $0["id"] as? String == "vtop" }
            let api = try runTool(selfPath, ["setup-api", "packs.status"])
            let ao = (try? JSONSerialization.jsonObject(with: Data(api.out.utf8))) as? [String: Any]
            let aentry = (ao?["packs"] as? [[String: Any]])?.first { $0["id"] as? String == "vtop" }
            let failed = PackOwner.Answer(state: .failed, pack: "vtop",
                                          report: .make("vtop", step: .dependency, cause: .dependency_failed, details: ["dependency": "vdep"]))
            let fline = PackStatusText.stateLine(table.pin("vtop")!, table: table, owner: failed)
            check("TU91", "status: text, JSON and setup-api never call a pack ready while its dependency is missing; the assistant's dependency failure is shown",
                  !line.contains(": ready") && line.contains("vdep") && entry?["state"] as? String == "dependency_missing"
                  && aentry?["state"] as? String == "dependency_missing" && fline.contains("FAILED") && fline.contains("vdep"),
                  "\(line) | \(String(describing: entry)) | \(api.out) | \(fline)")
        }
        runShort("m1c r3 status record") {
            try withServer { server in
                use([try commandPin("sr", server: server)])
                let owner = try testOwner()
                _ = owner.request("sr", pins: table.digest, origin: .explicit)
                _ = owner.waitForJob("sr", timeout: 30)
                try damage("sr", generation: 1)
                let fix = toolchain(["fix", "sr"])          // another process; no invalidation here
                _ = PackStatusText.statusLines(table: table, owner: owner)
                let cls = PackStore.classify(table: PackPinTable(pins: [], platform: PacksFixture.platform)).first { $0.pack == "sr" && $0.info.generation == 1 }?.cls
                check("TU92", "status: /status refreshes this process's record first, so the repaired g1 classifies old",
                      fix.code == 0 && pinnedGeneration("sr") == 2 && cls == .old, "\(String(describing: pinnedGeneration("sr"))) \(String(describing: cls)) \(fix)")
            }
        }
    }
}
