import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b round-1 corrections: TB118–TB128

extension PacksHarness {
    func runM1bRoundOne() {
        runRoundOneLinks()
        runRoundOneRecovery()
        runRoundOneWorkers()
        runRoundOneAcks()
        runRoundOneParked()
    }

    func runRoundOneLinks() {
        run("m1b r1 links and zip") {
            let entries = [PackArchiveEntry(path: "p", kind: .dir, size: 0, mode: 0o755, linkTarget: nil), Self.l("p/a", "."), Self.l("p/b", "a/../outside")]
            let v = ruleViolation(entries, rules([PackExtract(from: "p/", to: "")]))
            let tree = group.appendingPathComponent("graph")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
            symlink(".", tree.appendingPathComponent("a").path)
            symlink("a/../outside", tree.appendingPathComponent("b").path)
            var why = ""
            do { try PackPayload.validate(tree, bound: 0) } catch { why = "\(error)" }
            check("TB118", "links: a link escaping through another link (a -> ., b -> a/../outside) is refused by the listing and by the walk",
                  v?.contains("leaves the payload") == true && why.contains("leaves the payload"), "\(v ?? "accepted") / \(why)")
            let loop = group.appendingPathComponent("loop")
            try FileManager.default.createDirectory(at: loop, withIntermediateDirectories: true)
            symlink("y", loop.appendingPathComponent("x").path)
            symlink("x", loop.appendingPathComponent("y").path)
            check("TB118b", "links: a link loop is refused", (try? PackPayload.validate(loop, bound: 0)) == nil)
            // One central-directory entry whose zip64 extra field claims 8 bytes but has none.
            func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8 & 0xff)] }
            func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 24)] }
            let name = Array("x".utf8)
            var cd = ([le32(0x0201_4b50), le16(3 << 8 | 20), le16(10), le16(0x800), le16(0), le16(0), le16(0x21)] as [[UInt8]]).flatMap { $0 }
            cd += ([le32(0), le32(0), le32(0xffff_ffff), le16(name.count), le16(4), le16(0), le16(0), le16(0), le32(0o100644 << 16), le32(0)] as [[UInt8]]).flatMap { $0 }
            cd += name + [0x01, 0x00, 0x08, 0x00]
            let zip = ([cd, le32(0x0605_4b50), le16(0), le16(0), le16(1), le16(1), le32(UInt32(cd.count)), le32(0), le16(0)] as [[UInt8]]).flatMap { $0 }
            let url = group.appendingPathComponent("z64.zip")
            try Data(zip).write(to: url)
            // In a child, so a crash is seen as a crash.
            let child = try runChild(["--op", "zip-list", "--pack", url.path])
            check("TB119z", "zip: a zip64 extra field longer than its record is refused, not a crash",
                  child.status == 0 && !child.killed && child.out.contains("VIOLATION") && child.out.contains("extra field"), child.out)
        }
    }

    func runRoundOneRecovery() {
        run("m1b r1 recovery") {
            let fake = PackPinRef(pack: "r1rec", version: "1.0", digest: String(repeating: "d", count: 64))
            guard case .acquired(let lock) = PackInstallLock.acquire(fake, timeout: 2) else { throw PackStoreError("lock") }
            defer { lock.release(); PackProcessTable.overrideTable = nil }
            _ = try PackStore.allocateGeneration(lock, attemptId: "r1")
            guard let leader = PacksRun.spawnGroup(["/bin/sleep", "300"]) else { throw PackStoreError("spawn") }
            defer { kill(leader, SIGKILL); var st: Int32 = 0; waitpid(leader, &st, 0) }
            try PackSupervisorRecords.appendWorker(lock, .init(pgid: leader, leaderPid: leader, leaderStart: nil, step: "extract"))
            PackProcessTable.overrideTable = { nil }
            let rec = PackRecovery.recover(lock)
            var unresolved = false
            if case .survivors = rec.kind { unresolved = true }
            check("TB119", "recovery: an unreadable process table with an unverifiable leader never counts as gone; nothing is deleted",
                  unresolved && (try? PackStore.attempt(fake)) != nil && !PackStore.generations(of: fake).isEmpty && kill(leader, 0) == 0, "\(rec)")
            // A member older than the recorded (alive, verified) leader.
            guard let start = RuntimeProcessIdentity.startTime(pid: leader) else { throw PackStoreError("start") }
            var a = try PackStore.attempt(fake)!
            a.workerGroups = [.init(pgid: leader, leaderPid: leader, leaderStart: start, step: "extract")]
            try PackFS.writeJSON(a, PackStorePaths.pinFile(fake, "attempt.json"))
            PackProcessTable.overrideTable = {
                var t = PackProcessTable.systemTable() ?? []
                t.append(PackProcessInfo(pid: 999_999, ppid: 1, pgid: leader, start: start > 10 ? start - 10 : 0, zombie: false, command: "older"))
                return t
            }
            let rec2 = PackRecovery.recover(lock)
            var older = false
            if case .survivors(let l) = rec2.kind { older = l.contains { $0.pid == 999_999 } }
            check("TB128", "recovery: a group holding a member older than its recorded leader is never signalled",
                  older && kill(leader, 0) == 0 && !PackProcessTable.isZombie(leader), "\(rec2)")
            PackProcessTable.overrideTable = nil
            a.bootId = "another-boot"
            try PackFS.writeJSON(a, PackStorePaths.pinFile(fake, "attempt.json"))
            _ = PackRecovery.recover(lock)
        }
    }

    func runRoundOneWorkers() {
        run("m1b r1 workers") {
            try withServer { s in
                // An unkillable worker: the runner returns at its hard deadline.
                use([try toolPin("uk", server: s, script: "#!/bin/sh\nexec sleep 300\n",
                                 selfTest: PackSelfTestSpec(timeoutSeconds: 1, steps: [.init(argv: ["bin/uk"])]))])
                let t0 = Date()
                let r = try install("uk", env: ["BRIGLIA_PACK_TEST_NOKILL": "1", "BRIGLIA_PACK_TEST_KILL_WINDOWS": "0.5,1"])
                let elapsed = Date().timeIntervalSince(t0)
                let g = attempt("uk")?.workerGroups.last
                check("TB120", "workers: a worker that cannot be ended returns survivors_unconfirmed at the hard deadline; everything is kept",
                      r.report?.cause == .survivors_unconfirmed && elapsed < 15 && attempt("uk") != nil && !PackStore.generations(of: ref("uk")).isEmpty,
                      "\(outcome(r)) \(elapsed)s")
                if let g { killpg(g.pgid, SIGKILL) }
                _ = waitFor(10) { recoverNow("uk")?.kind == .clean }
                // A listing violation with a survivor: survivors win, nothing is cleaned.
                let hostile = try PacksTar.tgz([.file("/etc/evil", "x"), .file("p/keep", "k")])
                use([servedPin("lv", [PacksServed(path: "/lv.tgz", data: hostile, kind: "tar.gz", extract: [PackExtract(from: "p/", to: "")])], server: s)])
                let r2 = try install("lv", env: ["BRIGLIA_PACK_TEST_NOKILL": "1", "BRIGLIA_PACK_TEST_KILL_WINDOWS": "0.5,1", "BRIGLIA_PACK_TEST_WORKER_WRAP": "list"])
                let lg = attempt("lv")?.workerGroups.first
                check("TB121", "workers: a hostile listing whose worker left a survivor keeps the whole attempt (survivors_unconfirmed, nothing cleaned)",
                      r2.report?.cause == .survivors_unconfirmed && attempt("lv") != nil && !PackStore.generations(of: ref("lv")).isEmpty
                      && PackFS.names(in: PackStorePaths.tmpDir).contains { $0.hasPrefix(ref("lv").pin32) }, outcome(r2))
                if let lg { killpg(lg.pgid, SIGKILL) }
                _ = waitFor(10) { recoverNow("lv")?.kind == .clean }
                // A worker's leftover child that ignores SIGTERM: ended after the full grace.
                let childFile = group.appendingPathComponent("child").path
                var tp = try toolPin("gc", server: s, script: "#!/bin/sh\nexec >/dev/null 2>&1\n(trap '' TERM; exec sleep 300) &\necho $! > \"$1\"\nexit 0\n")
                tp.selfTest = PackSelfTestSpec(timeoutSeconds: 60, steps: [.init(argv: ["bin/gc", childFile])])
                use([tp])
                let t1 = Date()
                let r3 = try install("gc")
                let e3 = Date().timeIntervalSince(t1)
                let child = (try? String(contentsOfFile: childFile, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? -1
                check("TB123", "workers: a leftover child is ended while its leader is still unreaped: SIGTERM, the 5 s grace, then SIGKILL",
                      r3.outcome == .installed && child > 0 && kill(child, 0) != 0 && e3 >= 5, "\(outcome(r3)) \(e3)s child \(child)")
            }
        }
    }

    func runRoundOneAcks() {
        run("m1b r1 acks and dmg rules") {
            let fake = PackPinRef(pack: "acks", version: "1.0", digest: String(repeating: "e", count: 64))
            try PackFS.ensureDir(PackCancel.dir(fake))
            PackCancel.ack(fake, requestId: "q1", .stopped)
            PackCancel.ack(fake, requestId: "q1", .accepted)
            let ack = try? PackFS.readJSON(PackCancelAck.self, PackCancel.dir(fake).appendingPathComponent("q1.ack"))
            check("TB125", "cancel: a final acknowledgement is never replaced by `accepted`", ack?.state == .stopped)
            let st = PackAttachState(state: .attaching, image: "/x/a0", mountpoint: "/x/mount", device: nil, bootId: "b", at: Date())
            check("TB124", "dmg: after a failed attach, an unreadable listing stays `attaching`; attach_failed needs hdiutil's own exit and a read listing",
                  PackDiskImage.afterFailedAttach(end: .exited(1), listing: nil, state: st) == .attaching
                  && PackDiskImage.afterFailedAttach(end: .exited(1), listing: [], state: st) == .attachFailed
                  && PackDiskImage.afterFailedAttach(end: .timedOut, listing: [], state: st) == .attaching)
            #if os(macOS)
            PackDiskImage.listingOverride = { nil }
            let detached = PackDiskImage.detachAndConfirm(state: st, runner: nil, cwd: group.path)
            PackDiskImage.listingOverride = nil
            check("TB124b", "dmg: no detach is confirmed (or attempted) without a readable listing", !detached)
            #endif
        }
    }

    func runRoundOneParked() {
        run("m1b r1 parked attach") {
            #if os(macOS)
            defer { detachAll(under: base.path) }
            try withServer { s in
                use([try dmgPin("pk", server: s)])
                _ = try install("pk", env: ["BRIGLIA_PACK_TEST_CRASH": "dmg-attaching"])
                guard let stuck = attempt("pk") else { throw PackStoreError("no attempt") }
                let r = try install("pk")
                let parked = PackRecovery.parked(ref("pk"))
                let scratch = PackRecovery.scratchDir(ref("pk"), attemptId: stuck.attemptId)
                check("TB127", "dmg: an unresolved attach is parked whole (record, scratch, reservation) and a new attempt installs",
                      r.outcome == .installed && parked.map(\.attemptId) == [stuck.attemptId] && RuntimeFS.kind(scratch.path) == .directory
                      && PackStore.reservations().contains { $0.name.contains(stuck.attemptId) }, outcome(r))
                let state = try PackDiskImage.readState(scratch)
                let late = state.map { attach($0.image, at: $0.mountpoint) } ?? false
                let rec = recoverNow("pk")
                check("TB127b", "dmg: once the parked attach completes, recovery detaches it and cleans the parked attempt",
                      late && rec?.kind == .clean && PackRecovery.parked(ref("pk")).isEmpty && RuntimeFS.kind(scratch.path) == .absent
                      && !PackStore.reservations().contains { $0.name.contains(stuck.attemptId) } && attachedUnder(PackStorePaths.root.path).isEmpty,
                      "\(String(describing: rec))")
            }
            #else
            check("TB127", "dmg parking: macOS only (skipped)", true)
            #endif
        }
    }
}
