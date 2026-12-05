import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b: the cancel handshake (§6.4), plain `remove` of an install (§7.2), reservations (§10)

extension PacksHarness {
    /// A pack whose download trickles (≈ 64 KiB every 0.2 s): time to act.
    func slowPin(_ id: String, server s: PacksHTTPServer) throws -> PackPin {
        // Incompressible (a fixed xorshift stream), so the download really
        // takes ≈ 50 s at 8 KiB every 0.2 s.
        var blob = Data(count: 2 << 20)
        var x: UInt64 = 0x9E37_79B9_7F4A_7C15
        blob.withUnsafeMutableBytes { p in
            for i in 0..<p.count { x ^= x << 13; x ^= x >> 7; x ^= x << 17; p[i] = UInt8(truncatingIfNeeded: x) }
        }
        let tgz = try PacksTar.tgz([.dir("p"), PacksTar.Member(name: "p/blob", data: blob)])
        let pin = servedPin(id, [PacksServed(path: "/\(id).tgz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "p/", to: "")])], server: s,
                            installed: 4 << 20, peak: 16 << 20)
        s.set("/\(id).tgz", .init(body: tgz, chunk: 8192, pauseMicros: 200_000))
        return pin
    }

    func waitDownloading(_ id: String) -> Bool {
        waitFor(20) { (try? PackFS.readJSON(PackProgressRecord.self, PackStorePaths.pinFile(ref(id), "progress"))).flatMap { $0 }.map { $0.bytes > 0 } ?? false }
    }

    func runCancel() {
        run("cancel handshake") {
            try withServer { s in
                use([try slowPin("cx", server: s)])
                let (p, out) = try startInstallChild("cx")
                _ = waitDownloading("cx")
                let t0 = Date()
                let w = try PackCancel.cancelAndWait(ref("cx"))
                let elapsed = Date().timeIntervalSince(t0)
                let res = childResult(p, out)
                check("TB92", "cancel: a live download stops; the requester gets `stopped` (accepted first) within 7 s",
                      w == .stopped && elapsed < 7 && res.contains("cancelled"), "\(String(describing: w)) \(elapsed)s \(res)")
                check("TB93", "cancel: nothing of the attempt is left", attemptLeftovers("cx").isEmpty && PackStore.generations(of: ref("cx")).isEmpty,
                      "\(attemptLeftovers("cx"))")
                check("TB94", "cancel: a requester with no live attempt is answered not_running", (try? PackCancel.request(ref("cx"))) == .notRunning)
                // The coordinator dies: the supervisor cancels through its stdin.
                let (p2, out2) = try startInstallChild("cx")
                _ = waitDownloading("cx")
                p2.terminate()
                kill(p2.processIdentifier, SIGKILL)
                _ = childResult(p2, out2)
                check("TB95", "cancel: coordinator death cancels the install and cleans up", waitFor(15) { attemptLeftovers("cx").isEmpty },
                      "\(attemptLeftovers("cx"))")
            }
        }
    }

    func runCancelEdges() {
        run("cancel edges") {
            try withServer { s in
                use([try toolPin("ce", server: s)])
                let gate = group.appendingPathComponent("go")
                // Just before publication: the request wins.
                var (p, out) = try startInstallChild("ce", env: ["BRIGLIA_PACK_TEST_PAUSE": "before-publish:\(gate.path)"])
                _ = waitFor(30) { FileManager.default.fileExists(atPath: gate.path + ".reached") }
                let r1 = try PackCancel.request(ref("ce"))
                let r2 = try PackCancel.request(ref("ce"))
                FileManager.default.createFile(atPath: gate.path, contents: Data())
                var w1: PackCancel.WaitOutcome?, w2: PackCancel.WaitOutcome?
                if case .requested(let a, let b) = r1 { w1 = PackCancel.wait(ref("ce"), requestId: a, attemptId: b) }
                if case .requested(let a, let b) = r2 { w2 = PackCancel.wait(ref("ce"), requestId: a, attemptId: b) }
                let res = childResult(p, out)
                check("TB96", "cancel: two requesters just before publication both get `stopped`; nothing is published",
                      w1 == .stopped && w2 == .stopped && res.contains("cancelled") && PackStore.highestSelectable(ref("ce")) == nil, "\(String(describing: w1)) \(String(describing: w2)) \(res)")
                // A requester that times out: the supervisor is held before publication.
                try? FileManager.default.removeItem(at: gate)
                try? FileManager.default.removeItem(atPath: gate.path + ".reached")
                (p, out) = try startInstallChild("ce", env: ["BRIGLIA_PACK_TEST_PAUSE": "before-publish:\(gate.path)"])
                _ = waitFor(30) { FileManager.default.fileExists(atPath: gate.path + ".reached") }
                var timedOut: PackCancel.WaitOutcome?
                if case .requested(let a, let b) = try PackCancel.request(ref("ce")) { timedOut = PackCancel.wait(ref("ce"), requestId: a, attemptId: b, timeout: 2.5) }
                check("TB97", "cancel: a requester that times out reports cancel_pending with the last acknowledgement", timedOut == .pending("accepted"),
                      "\(String(describing: timedOut))")
                FileManager.default.createFile(atPath: gate.path, contents: Data())
                _ = childResult(p, out)
                _ = waitFor(10) { attemptLeftovers("ce").isEmpty }
                // Just after publication: already_complete.
                try? FileManager.default.removeItem(at: gate)
                try? FileManager.default.removeItem(atPath: gate.path + ".reached")
                (p, out) = try startInstallChild("ce", env: ["BRIGLIA_PACK_TEST_PAUSE": "after-publish:\(gate.path)"])
                _ = waitFor(30) { FileManager.default.fileExists(atPath: gate.path + ".reached") }
                let late = try PackCancel.request(ref("ce"))
                FileManager.default.createFile(atPath: gate.path, contents: Data())
                let res3 = childResult(p, out)
                check("TB98", "cancel: a request just after publication answers already_complete", { if case .alreadyComplete = late { return true }; return false }()
                      && res3.contains("installed"), "\(late) \(res3)")
                check("TB99", "cancel: a late requester after the supervisor exited gets not_running", (try? PackCancel.request(ref("ce"))) == .notRunning)
            }
        }
    }

    func runRemoveInstall() {
        run("remove install") {
            try withServer { s in
                use([try slowPin("rm", server: s)])
                let (p, out) = try startInstallChild("rm")
                _ = waitDownloading("rm")
                let t0 = Date()
                let r = PackStore.remove("rm", oldOnly: false, table: table)
                let elapsed = Date().timeIntervalSince(t0)
                _ = childResult(p, out)
                check("TB100", "remove: a plain remove cancels an in-flight install and cleans it within 7 s",
                      r.refusedCount == 0 && r.items.contains { $0.generation.contains("install") } && elapsed < 7 && attemptLeftovers("rm").isEmpty,
                      "\(r.items) \(elapsed)s")
                // A dead attempt (supervisor killed after allocation): remove recovers it.
                let dead = try install("rm", env: ["BRIGLIA_PACK_TEST_CRASH": "after-allocate"])
                let had = attempt("rm") != nil && !PackStore.generations(of: ref("rm")).isEmpty
                let r2 = PackStore.remove("rm", oldOnly: false, table: table)
                check("TB101", "remove: a crashed install is recovered under its lock (generation, scratch, reservation, record)",
                      dead.outcome == .failed && had && r2.refusedCount == 0 && attemptLeftovers("rm").isEmpty && PackStore.generations(of: ref("rm")).isEmpty,
                      "\(r2.items) \(attemptLeftovers("rm"))")
                _ = try install("rm", env: ["BRIGLIA_PACK_TEST_CRASH": "after-allocate"])
                let r3 = PackStore.remove("rm", oldOnly: true, table: table)
                check("TB102", "remove --old never touches an install", attempt("rm") != nil && !r3.items.contains { $0.generation.contains("install") })
                _ = PackStore.remove("rm", oldOnly: false, table: table)
            }
        }
    }

    func runReservations() {
        run("reservations") {
            try withServer { s in
                use([try toolPin("ra", server: s), try toolPin("rb", server: s)])
                // A dead installer's reservation for another pin.
                guard let gone = PacksRun.spawnGroup(["/usr/bin/true"]) else { throw PackStoreError("spawn") }
                var st: Int32 = 0; waitpid(gone, &st, 0)
                let rb = ref("rb")
                try PackFS.writeJSON(PackReservation(pack: "rb", version: rb.version, pinDigest: rb.digest, attemptId: "dead", peakBytes: 1 << 20,
                                                     pid: gone, start: 1, bootId: RuntimeProcessIdentity.bootId(), createdAt: Date()),
                                     PackStore.reservationURL(rb, attemptId: "dead"))
                try PackFS.ensureDir(PackRecovery.scratchDir(rb, attemptId: "dead"))
                let r = try install("ra")
                check("TB103", "reservations: released by the supervisor at commit", r.outcome == .installed && !PackStore.reservations().contains { $0.name.hasPrefix(ref("ra").pin32) })
                check("TB104", "reservations: a dead installer's reservation (and scratch) of another pin is swept under that pin's lock",
                      !PackStore.reservations().contains { $0.name.hasPrefix(rb.pin32) } && RuntimeFS.kind(PackRecovery.scratchDir(rb, attemptId: "dead").path) == .absent,
                      "\(PackStore.reservations().map(\.name))")
                let full = try install("rb", env: ["BRIGLIA_PACK_TEST_FREE_BYTES": "1000"])
                check("TB105", "reservations: too little disk refuses before any generation exists",
                      full.report?.cause == .disk_full && full.report?.userMustAct == true && PackStore.generations(of: rb).isEmpty && attemptLeftovers("rb").isEmpty, outcome(full))
                s.set("/rb.tar.gz", .init(body: Data(), status: 500))
                let failed = try install("rb")
                check("TB106", "reservations: released by the supervisor on failure", failed.outcome == .failed && PackStore.reservations().isEmpty, outcome(failed))
            }
        }
    }
}
