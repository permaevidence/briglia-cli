import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c: `briglia-toolchain` verbs (TU60–TU69) and retained installs through
// `remove` (TU70–TU72, M1b Codex notes 2 and 3)

extension PacksHarness {
    /// The verbs in a child, as the `briglia-toolchain` launcher runs them:
    /// its socket path and store follow the group's XDG_DATA_HOME.
    func toolchain(_ args: [String]) -> (code: Int32, lines: [String]) {
        guard let r = try? runTool(selfPath, ["__pack-toolchain", "--profile", "default", "--pins", table.digest, "--"] + args,
                                   env: ["BRIGLIA_PACK_TEST_BACKOFF_MS": "20"], timeout: 90) else { return (-1, []) }
        return (r.status, r.out.split(separator: "\n").map(String.init) + r.err.split(separator: "\n").map(String.init))
    }

    func runM1cToolchain() {
        runShort("m1c toolchain verbs") {
            try withServer { server in
                use([try commandPin("ta", server: server)])
                let bad1 = toolchain(["install", "https://example.com/x.tar.gz"])
                let bad2 = toolchain(["remove", "../ta"])
                let bad3 = toolchain(["fix"])
                check("TU60", "toolchain: pack IDs only (a URL, a path or nothing is a usage error that touches nothing)",
                      bad1.code == 64 && bad2.code == 64 && bad3.code == 64 && server.hits("/ta.tar.gz") == 0, "\(bad1) \(bad2)")
                let w0 = toolchain(["wait", "ta", "--timeout", "30"])
                check("TU62", "toolchain: `wait` with nothing installing ends at once (75), never downloads",
                      w0.code == 75 && w0.lines.last?.contains("nothing is installing") == true && server.hits("/ta.tar.gz") == 0, "\(w0)")
                let inst = toolchain(["install", "ta"])
                check("TU61", "toolchain: `install` with no running assistant installs in this process with its own pins",
                      inst.code == 0 && inst.lines.contains { $0.contains("no running Briglia") } && inst.lines.last?.contains("is ready") == true
                      && server.hits("/ta.tar.gz") == 1, "\(inst)")
                let w1 = toolchain(["wait", "ta"])
                check("TU63", "toolchain: `wait` on a ready pack answers at once (0)", w1.code == 0, "\(w1)")
                let clean = toolchain(["fix", "ta"])
                check("TU64", "toolchain: `fix` of an intact version checks every hash and changes nothing",
                      clean.code == 0 && clean.lines.last?.contains("nothing to repair") == true && PackStore.generations(of: ref("ta")).count == 1
                      && server.hits("/ta.tar.gz") == 1, "\(clean)")
                // Damage g1: fix publishes g2 and retires g1 (never moved).
                let g1 = PackStorePaths.genDir(ref("ta"), 1)
                let m = g1.appendingPathComponent("bin/ta")
                chmod(g1.appendingPathComponent("bin").path, 0o755); chmod(m.path, 0o755)
                try Data("#!/bin/sh\necho ok \"$@\"\n#x\n".utf8).write(to: m)
                let fixed = toolchain(["fix", "ta"])
                let sel = PackStore.select(table.pin("ta")!, platform: PacksFixture.platform)
                let g1info = PackStore.generations(of: ref("ta")).first { $0.generation == 1 }
                check("TU65", "toolchain: `fix` of a damaged version installs g2 and marks g1 retired (kept on disk)",
                      fixed.code == 0 && sel?.gen.generation == 2 && g1info?.retired == true && g1info?.dir == .directory, "\(fixed)")
                let old = toolchain(["remove", "ta", "--old"])
                check("TU66", "toolchain: `remove --old` deletes the retired g1 only; g2 stays selected",
                      old.code == 0 && RuntimeFS.kind(g1.path) == .absent && PackStore.isReady("ta", table: table).isReady, "\(old)")
                let js = toolchain(["status", "--json"])
                let parsed = js.lines.first.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                let entry = (parsed?["packs"] as? [[String: Any]])?.first { $0["id"] as? String == "ta" }
                let plain = toolchain(["status", "ta"])
                check("TU67", "toolchain: `status` in words and as JSON (state, generation, table)",
                      entry?["state"] as? String == "ready" && entry?["generation"] as? Int == 2 && parsed?["table"] as? String == table.digest
                      && plain.lines.first?.contains("ready (g2") == true, "\(js) \(plain)")
            }
        }
        runShort("m1c toolchain refusal") {
            try withServer { server in
                use([try commandPin("tf", server: server)])
                guard case .acquired(let lock) = PackInstallLock.acquire(ref("tf"), timeout: 2) else { throw PackStoreError("lock") }
                try PackStore.recordRefusal(lock, actualSha256: ["0"], urls: ["x"])
                lock.release()
                let fix = toolchain(["fix", "tf"])
                check("TU68", "toolchain: `fix` never clears a refusal (it fails with step refused; the refusal stays)",
                      fix.code == 69 && PackStore.isRefused(ref("tf")) && server.hits("/tf.tar.gz") == 0, "\(fix)")
                let retry = toolchain(["retry", "tf"])
                check("TU69", "toolchain: `retry` clears the refusal and makes exactly one verified attempt",
                      retry.code == 0 && !PackStore.isRefused(ref("tf")) && server.hits("/tf.tar.gz") == 1, "\(retry)")
                // The launcher written by sync runs the verbs in a child.
                let c = PackLaunchers.Context(table: table, binary: selfPath, profile: "default", binDir: group.appendingPathComponent("bin"),
                                              fallbackDir: group.appendingPathComponent("fb"), developerToolsMissing: false)
                _ = PackLaunchers.sync(c)
                let r = try runTool(c.binDir.appendingPathComponent("briglia-toolchain").path, ["status", "tf"])
                check("TU69b", "toolchain: the briglia-toolchain launcher runs the verbs (child process, its own pins)",
                      r.status == 0 && r.out.contains("tf 1.0") && r.out.contains("ready"), "\(r)")
            }
        }
        runShort("m1c toolchain via assistant") {
            try withServer { server in
                use([try commandPin("tg", server: server)])
                let owner = try testOwner()
                let sock = PacksOwnerSocketServer(path: ownerSocketPath) { PackOwnerSocket.handle($0["type"] as? String ?? "", $0, owner: owner) }
                defer { sock?.stop() }
                let r = toolchain(["install", "tg"])
                check("TU69c", "toolchain: `install` asks the running assistant (explicit origin) and follows it to the end",
                      r.code == 0 && sock?.requests.first?["origin"] as? String == "explicit" && server.hits("/tg.tar.gz") == 1
                      && !r.lines.contains { $0.contains("installing here") }, "\(r)")
            }
        }
        // 0.2.76 (follow-up 18, Codex round 1): where no tool packs exist, the
        // bare command and --packs say so in one sentence; nothing else does.
        runShort("toolchain status on a platform without packs") {
            let status = ToolchainCommand.Status.self
            check("TS2", "toolchain: one sentence for the bare command and --packs where no tool packs exist; a pack, JSON or a platform with packs keep their answers",
                  status.noPacksSentence(pack: nil, json: false, platform: nil)
                    && !status.noPacksSentence(pack: "ripgrep", json: false, platform: nil)
                    && !status.noPacksSentence(pack: nil, json: true, platform: nil)
                    && !status.noPacksSentence(pack: nil, json: false, platform: .linuxX64)
                    && !status.noPacksSentence(pack: nil, json: false, platform: .macosArm64))
        }
        #if os(Linux)
        // 0.2.76 (follow-up 18): the user's `briglia toolchain status` without
        // arguments is the pack view on Linux too (macOS: MO28 in the macapps
        // selftest, which stages its apps); `--packs` stays an alias.
        runShort("toolchain status without arguments") {
            let bare = try runTool(selfPath, ["toolchain", "status"], timeout: 90)
            let alias = try runTool(selfPath, ["toolchain", "status", "--packs"], timeout: 90)
            check("TS1", "toolchain: `briglia toolchain status` without arguments prints the pack view, the same as `--packs`; the Ubuntu Touch listing is gone",
                  bare.status == 0 && alias.status == 0 && bare.out == alias.out && !bare.out.isEmpty
                    && !bare.out.contains("Media toolchain:") && !bare.out.contains("briglia-toolchain "), "\(bare.out) | \(alias.out) | \(bare.err)")
        }
        #endif
    }

    func runM1cRetained() {
        run("m1c retained mapping") {
            for (id, reason) in [("rma", PackCancelAck.RetainedReason.attachUnresolved), ("rmb", .cleanupFailed)] {
                use([PacksFixture.pin(id, "1.0")])
                let r = PacksFixture.ref(table.pin(id)!)
                guard case .acquired(let lock) = PackInstallLock.acquire(r, timeout: 2) else { throw PackStoreError("lock") }
                _ = try PackStore.allocateGeneration(lock, attemptId: "live", supervisor: .current)
                // Act as the live supervisor: answer every cancel request.
                let stop = PacksFlag()
                Thread.detachNewThread {
                    while !stop.value {
                        for q in PackCancel.requests(r, attemptId: "live") {
                            PackCancel.ack(r, requestId: q.requestId, .stoppedRetained, reason: reason, detail: "detail-\(reason.rawValue)")
                        }
                        usleep(100_000)
                    }
                }
                let res = PackStore.remove(id, oldOnly: false, table: table)
                stop.value = true
                lock.release()
                let rep: PackFailureReport? = res.items.compactMap { if case .refused(let x) = $0.outcome { return x }; return nil }.first
                if reason == .attachUnresolved {
                    check("TU70", "retained: a kept attempt with an unresolved attach is refused attach_unresolved, with the restart advice",
                          rep?.cause == .attach_unresolved && rep?.userAction?.contains("Restarting the Mac") == true, "\(String(describing: rep))")
                } else {
                    check("TU71", "retained: a kept attempt whose cleanup failed gets no restart advice (store_error, the cause named)",
                          rep?.cause == .store_error && rep?.userAction == nil && rep?.details["reason"]?.contains("detail-cleanup_failed") == true,
                          "\(String(describing: rep))")
                }
            }
        }
        run("m1c retained end to end") {
            try withServer { server in
                use([try commandPin("rme", server: server)])
                let pause = group.appendingPathComponent("pause")
                let (p, out) = try startInstallChild("rme", env: ["BRIGLIA_PACK_TEST_PAUSE": "before-publish:\(pause.path)"])
                guard waitFor(30, { RuntimeFS.kind(pause.path + ".reached") != .absent }), let a = attempt("rme") else {
                    stop(p); throw PackStoreError("the install did not reach before-publish")
                }
                // Make the supervisor's cleanup fail: its reservation becomes a
                // non-empty folder that unlink cannot remove.
                let resv = PackStore.reservationURL(ref("rme"), attemptId: a.attemptId)
                try FileManager.default.removeItem(at: resv)
                try FileManager.default.createDirectory(at: resv, withIntermediateDirectories: true)
                try Data("x".utf8).write(to: resv.appendingPathComponent("blocker"))
                var result: PackRemovalResult?
                let done = DispatchSemaphore(value: 0)
                let t = table
                Thread.detachNewThread { result = PackStore.remove("rme", oldOnly: false, table: t); done.signal() }
                usleep(1_500_000)
                FileManager.default.createFile(atPath: pause.path, contents: Data())
                _ = done.wait(timeout: .now() + 40)
                _ = childResult(p, out)
                let rep: PackFailureReport? = result?.items.compactMap { if case .refused(let x) = $0.outcome { return x }; return nil }.first
                check("TU72", "retained end to end: `remove` cancels a real install whose cleanup then fails; it is refused with the cause, no restart advice, never `removed`",
                      rep?.cause == .store_error && rep?.userAction == nil && rep?.details["reason"]?.contains("could not remove") == true
                      && result?.items.contains { if case .removed = $0.outcome { return $0.generation.contains("(install)") }; return false } == false,
                      "\(String(describing: result))")
                try? FileManager.default.removeItem(at: resv)
            }
        }
    }
}

final class PacksFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
}
