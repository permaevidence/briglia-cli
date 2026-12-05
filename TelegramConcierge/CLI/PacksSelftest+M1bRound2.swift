import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b round-2 corrections: TB129–TB134

extension PacksHarness {
    func runM1bRoundTwo() {
        runRoundTwoProof()
        runRoundTwoFinal()
        runRoundTwoParkedRecords()
        runRoundTwoDetachSurvivor()
        runRoundThree()
    }

    func runRoundTwoProof() {
        run("m1b r2 proof") {
            guard let leader = PacksRun.spawnGroup(["/bin/sleep", "300"]) else { throw PackStoreError("spawn") }
            defer {
                PackProcessTable.overrideTable = nil; PackProcessTable.forceNonAtomicForTests = false
                kill(leader, SIGKILL); var st: Int32 = 0; waitpid(leader, &st, 0)
            }
            let g = leader
            func z(_ pid: Int32) -> PackProcessInfo { PackProcessInfo(pid: pid, ppid: 1, pgid: g, start: 1, zombie: true, command: "") }
            func live(_ pid: Int32) -> PackProcessInfo { PackProcessInfo(pid: pid, ppid: 1, pgid: g, start: 1, zombie: false, command: "") }
            func isGone(_ s: PackProcessTable.GroupState) -> Bool { if case .gone = s { return true }; return false }
            func isLive(_ s: PackProcessTable.GroupState) -> Bool { if case .live = s { return true }; return false }
            func isUnknown(_ s: PackProcessTable.GroupState) -> Bool { if case .unknown = s { return true }; return false }
            PackProcessTable.forceNonAtomicForTests = true
            PackProcessTable.overrideTable = { [z(g)] }
            let zombiesOnly = PackProcessTable.proveGone(g)
            let afterKill = PackProcessTable.proveGone(g, afterGroupKill: true)
            PackProcessTable.overrideTable = { [] }
            let empty = PackProcessTable.proveGone(g)
            PackProcessTable.overrideTable = { [z(g), live(g + 2)] }
            let lateLive = PackProcessTable.proveGone(g, afterGroupKill: true)
            PackProcessTable.overrideTable = { nil }
            let unreadable = PackProcessTable.proveGone(g)
            PackProcessTable.forceNonAtomicForTests = false
            PackProcessTable.overrideTable = { [z(g)] }
            // The platform's own rule: proof on macOS's atomic table, never
            // by scans alone on Linux (round-4 note 1).
            let atomic = PackProcessTable.proveGone(g)
            let platformOK = PackProcessTable.snapshotIsAtomic ? isGone(atomic) : isLive(atomic)
            check("TB129", "proof: on a non-atomic table (Linux) a group that still exists is never proven gone by scans alone; after our own group SIGKILL, or on an atomic table, a scan without live members is proof",
                  isLive(zombiesOnly) && isGone(afterKill) && isLive(empty) && isLive(lateLive) && isUnknown(unreadable) && platformOK,
                  "\(zombiesOnly) \(afterKill) \(empty) \(lateLive) \(unreadable) \(atomic)")
            let q0 = Date()
            let q = PackQuery.run("/bin/sleep", ["30"], timeout: 0.5)
            check("TB133", "queries: a query past its deadline is ended and answers nothing, within a bounded time", q == nil && Date().timeIntervalSince(q0) < 10)
        }
    }

    func runRoundTwoFinal() {
        run("m1b r2 final") {
            try withServer { s in
                use([try toolPin("lt", server: s, script: "#!/bin/sh\nexec sleep 300\n",
                                 selfTest: PackSelfTestSpec(timeoutSeconds: 1, steps: [.init(argv: ["bin/lt"])]))])
                let gate = group.appendingPathComponent("go-final")
                // The watcher is off: only the durable final answer can reply.
                let (p, out) = try startInstallChild("lt", env: ["BRIGLIA_PACK_TEST_NOKILL": "1", "BRIGLIA_PACK_TEST_KILL_WINDOWS": "0.5,1",
                                                                 "BRIGLIA_PACK_TEST_NO_CANCEL_WATCHER": "1",
                                                                 "BRIGLIA_PACK_TEST_PAUSE": "after-final-acks:\(gate.path)"])
                _ = waitFor(60) { FileManager.default.fileExists(atPath: gate.path + ".reached") }
                let t0 = Date()
                var w: PackCancel.WaitOutcome?
                if case .requested(let rid, let aid) = try PackCancel.request(ref("lt")) { w = PackCancel.wait(ref("lt"), requestId: rid, attemptId: aid, timeout: 5) }
                let quick = Date().timeIntervalSince(t0) < 3
                FileManager.default.createFile(atPath: gate.path, contents: Data())
                _ = childResult(p, out)
                var final = false
                if case .survivorsUnconfirmed? = w { final = true }
                check("TB131", "cancel: a request admitted after a retained attempt's final pass gets that final answer at once",
                      final && quick, "\(String(describing: w))")
                if let g = attempt("lt")?.workerGroups.last { killpg(g.pgid, SIGKILL) }
                _ = waitFor(10) { recoverNow("lt")?.kind == .clean }
            }
        }
    }

    func runRoundTwoParkedRecords() {
        run("m1b r2 parked records") {
            let fake = PackPinRef(pack: "prk", version: "1.0", digest: String(repeating: "f", count: 64))
            guard case .acquired(let lock) = PackInstallLock.acquire(fake, timeout: 2) else { throw PackStoreError("lock") }
            defer { lock.release() }
            try PackFS.ensureDir(PackRecovery.parkedDir(fake))
            try PackFS.write(Data("not json".utf8), to: PackRecovery.parkedDir(fake).appendingPathComponent("zz.json"))
            try PackFS.writeJSON(PackReservation(pack: "prk", version: "1.0", pinDigest: fake.digest, attemptId: "zz", peakBytes: 1, pid: 1, start: 1,
                                                 bootId: nil, createdAt: Date()), PackStore.reservationURL(fake, attemptId: "zz"))
            try PackFS.ensureDir(PackRecovery.scratchDir(fake, attemptId: "zz"))
            let rec = PackRecovery.recover(lock)
            var failed = false
            if case .failed = rec.kind { failed = true }
            let st = PackStore.status(table: table)
            check("TB132", "parked: an unreadable parked record stops recovery; its reservation and scratch stay; status lists it",
                  failed && PackStore.reservations().contains { $0.name.contains("zz") } && RuntimeFS.kind(PackRecovery.scratchDir(fake, attemptId: "zz").path) == .directory
                  && st.parked.contains { $0.attemptId == "zz" && $0.attachState == "unreadable" }, "\(rec)")
        }
    }

    func runRoundTwoDetachSurvivor() {
        run("m1b r2 detach survivor") {
            #if os(macOS)
            defer { detachAll(under: base.path) }
            try withServer { s in
                use([try dmgPin("ds", server: s)])
                let r = try install("ds", env: ["BRIGLIA_PACK_TEST_NOKILL": "1", "BRIGLIA_PACK_TEST_KILL_WINDOWS": "0.3,0.5",
                                                "BRIGLIA_PACK_TEST_WORKER_WRAP": "dmg-detach"])
                let a = attempt("ds")
                check("TB134", "dmg: a detach worker that leaves a survivor keeps the whole attempt, whatever error ends it",
                      r.report?.cause == .survivors_unconfirmed && a != nil && !PackStore.generations(of: ref("ds")).isEmpty, outcome(r))
                for g in a?.workerGroups ?? [] where g.step == "dmg-detach" { killpg(g.pgid, SIGKILL) }
                usleep(300_000)
                let rm = PackStore.remove("ds", oldOnly: false, table: table)
                let st = PackStore.status(table: table)
                check("TB134b", "remove and status: an install that recovery parks is reported as attach_unresolved, never removed",
                      rm.items.contains { if case .refused(let rep) = $0.outcome { return rep.cause == .attach_unresolved }; return false }
                      && !rm.items.contains { $0.generation.hasSuffix("(install)") && $0.outcome == .removed(freedBytes: 0) }
                      && st.parked.contains { $0.attemptId == a?.attemptId }, "\(rm.items)")
                for p in PackRecovery.parked(ref("ds")) {
                    let sc = PackRecovery.scratchDir(ref("ds"), attemptId: p.attemptId)
                    if var stt = try PackDiskImage.readState(sc) { stt.bootId = "another-boot"; try PackDiskImage.writeState(stt, sc) }
                }
                _ = recoverNow("ds")
                check("TB134c", "dmg: the parked attempt cleans once resolved", PackRecovery.parked(ref("ds")).isEmpty && attemptLeftovers("ds").isEmpty)
            }
            #else
            check("TB134", "dmg detach survivor: macOS only (skipped)", true)
            #endif
        }
    }
}
