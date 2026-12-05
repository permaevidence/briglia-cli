import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b round-3 corrections: TB135–TB136

extension PacksHarness {
    func runRoundThree() {
        run("m1b r3 park record") {
            let fake = PackPinRef(pack: "pr3", version: "1.0", digest: String(repeating: "a", count: 64))
            guard case .acquired(let lock) = PackInstallLock.acquire(fake, timeout: 2) else { throw PackStoreError("lock") }
            defer { lock.release() }
            // A finished, published-nothing attempt whose image was detached
            // and is listed again (re-attached): recovery must detach it.
            _ = try PackStore.allocateGeneration(lock, attemptId: "r3")
            let tmp = PackRecovery.scratchDir(fake, attemptId: "r3")
            try PackFS.ensureDir(PackDiskImage.mountURL(tmp))
            #if os(macOS)
            defer { detachAll(under: base.path) }
            let img = group.appendingPathComponent("r3.dmg")
            try makeDMG("r3").write(to: img)
            let mp = PackStore.realPath(PackDiskImage.mountURL(tmp).path) ?? PackDiskImage.mountURL(tmp).path
            try PackDiskImage.writeState(PackAttachState(state: .detached, image: PackStore.realPath(img.path) ?? img.path, mountpoint: mp, device: nil,
                                                         bootId: RuntimeProcessIdentity.bootId(), at: Date()), tmp)
            let attached = attach(img.path, at: mp)
            setenv("BRIGLIA_PACK_TEST_WORKER_WRAP", "dmg-detach", 1)
            setenv("BRIGLIA_PACK_TEST_NOKILL", "1", 1)
            setenv("BRIGLIA_PACK_TEST_KILL_WINDOWS", "0.3,0.5", 1)
            let rec = PackRecovery.recover(lock)
            unsetenv("BRIGLIA_PACK_TEST_WORKER_WRAP"); unsetenv("BRIGLIA_PACK_TEST_NOKILL"); unsetenv("BRIGLIA_PACK_TEST_KILL_WINDOWS")
            let parked = PackRecovery.parked(fake).first
            let detachGroup = parked?.workerGroups.first { $0.step == "dmg-detach" }
            check("TB135", "recovery: a detach that recovery itself starts is recorded and parked with the attempt (the current record, not a stale copy)",
                  attached && !rec.parkedUnresolved.isEmpty && detachGroup != nil, "\(rec) \(String(describing: parked))")
            let rec2 = PackRecovery.recover(lock)
            check("TB135b", "recovery: the parked attempt is not cleaned while its recorded detach worker's group is unproven",
                  !rec2.parkedUnresolved.isEmpty && PackRecovery.parked(fake).count == 1 && RuntimeFS.kind(tmp.path) == .directory, "\(rec2)")
            if let g = detachGroup { killpg(g.pgid, SIGKILL) }
            _ = waitFor(10) { PackRecovery.recover(lock).parkedUnresolved.isEmpty }
            check("TB135c", "recovery: once that group is gone and nothing is attached, the parked attempt cleans",
                  PackRecovery.parked(fake).isEmpty && RuntimeFS.kind(tmp.path) == .absent)
            #else
            check("TB135", "parking a recovery detach: macOS only (skipped)", true)
            #endif
        }
        run("m1b r3 seams") {
            let release = PacksSelftest.honouredSeams(version: "0.2.75")
            let dev = PacksSelftest.honouredSeams(version: "0.2.75-dev")
            check("TB137", "seams: every pack test seam (incl. the cancel-watcher switch) is ignored by a release version and honoured only by -dev",
                  release.isEmpty && dev.count == PacksSelftest.seamKeys.count && PacksSelftest.seamKeys.contains("BRIGLIA_PACK_TEST_NO_CANCEL_WATCHER"),
                  "release honours \(release)")
        }
        run("m1b r3 retained stop") {
            let fake = PackPinRef(pack: "rs3", version: "1.0", digest: String(repeating: "b", count: 64))
            try PackFS.ensureDir(PackCancel.dir(fake))
            try PackFS.writeJSON(PackCancelRequest(attemptId: "x", requestId: "q", requester: .current, at: Date()),
                                 PackCancel.dir(fake).appendingPathComponent("q.json"))
            PackCancel.ack(fake, requestId: "q", .stoppedRetained)
            let w = PackCancel.wait(fake, requestId: "q", attemptId: "x", timeout: 2)
            check("TB136", "cancel: a supervisor that stopped but kept its attempt answers stopped_retained (removal reports it, never `removed`)",
                  w == .stoppedRetained(nil, nil), "\(w)")
        }
    }
}
