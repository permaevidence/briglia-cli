import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PacksHarness {
    func runRemoval() {
        run("explicit removal") {
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let g1 = try PacksFixture.install(a)
            let before = PacksFixture.snapshot()
            // Install lock busy (another descriptor in this process).
            guard case .acquired(let busyLock) = PackInstallLock.acquire(g1.pin) else { setupFailed("rm-lock", "busy"); return }
            let r1 = PackStore.remove("alpha", oldOnly: false, table: table)
            busyLock.release()
            check("TC31", "removal refuses with busy_in_use while the install lock is held, deleting nothing",
                  r1.items.count == 1 && refusedCause(r1.items[0].outcome) == .busy_in_use && PacksFixture.snapshot() == before,
                  "\(r1.items)")
            // A consumer's admission lock.
            guard case .admitted(let lease) = PackStore.admit("alpha", table: table) else {
                check("TC31", "a consumer can still be admitted after the refused removal", false); return
            }
            let r2 = PackStore.remove("alpha", oldOnly: false, table: table)
            lease.release()
            check("TC31", "removal refuses with busy_in_use while a .use lock is held, deleting nothing",
                  r2.items.count == 1 && refusedCause(r2.items[0].outcome) == .busy_in_use
                    && PacksFixture.snapshot() == before, "\(r2.items)")
            let g2 = try PacksFixture.install(a)
            guard case .acquired(let rl) = PackInstallLock.acquire(g1.pin) else { setupFailed("rm-ret", "busy"); return }
            try PackStore.retire(rl, generation: 1, replacedBy: 2)
            rl.release()
            let r3 = PackStore.remove("alpha", oldOnly: false, table: table)
            let leftovers = PackFS.names(in: PackStorePaths.packDir("alpha")).filter { $0.contains("-g") }
            check("TC32", "removal deletes read-only payloads and every sidecar; the high-water mark stays",
                  removedCount(r3) == 2 && r3.freedBytes > 0 && leftovers.isEmpty
                    && RuntimeFS.kind(PackStorePaths.pinFile(g1.pin, "generation").path) == .regular
                    && (try? PackStore.highWater(g2.pin)) == 2, "\(r3.items) \(leftovers)")
            // Registration records (macOS LibreOffice/Chromium, §25.3) keep the version.
            let g3 = try PacksFixture.install(a)
            try PackFS.write(Data(), to: PackStorePaths.genSidecar(g3.pin, 3, "lsreg-dirty"))
            let r4 = PackStore.remove("alpha", oldOnly: false, table: table)
            try PackFS.unlinkFile(PackStorePaths.genSidecar(g3.pin, 3, "lsreg-dirty"))
            check("TC33", "removal refuses (lsreg_cleanup_failed) while app-registration records exist",
                  r4.items.count == 1 && refusedCause(r4.items[0].outcome) == .lsreg_cleanup_failed
                    && RuntimeFS.kind(PackStorePaths.genDir(g3.pin, 3).path) == .directory)
            // Markerless folders are left to installer recovery.
            guard case .acquired(let al) = PackInstallLock.acquire(g3.pin) else { setupFailed("rm-alloc", "busy"); return }
            let (n, dir) = try PackStore.allocateGeneration(al, attemptId: "building")
            al.release()
            let unknown = PackStorePaths.packDir("alpha").appendingPathComponent("\(g3.pin.stem)-g99")
            try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
            let r5 = PackStore.remove("alpha", oldOnly: false, table: table)
            // M1b: plain `remove` ends an install whose lock nobody holds through
            // installer recovery, which may delete only the generation its own
            // attempt record names; an unknown folder is still left alone.
            check("TC34", "removal deletes no markerless folder itself: a dead install goes to recovery, an unknown folder stays",
                  RuntimeFS.kind(dir.path) == .absent && RuntimeFS.kind(unknown.path) == .directory
                    && r5.items.filter { if case .leftInPlace = $0.outcome { return true }; return false }.count == 1
                    && r5.items.contains { $0.generation.hasSuffix("(install)") } && n == 4, "\(r5.items)")
        }
    }

    func runRemovalCrash() {
        run("interrupted removal") {
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            for point in ["after-removing-marker", "mid-payload-delete", "after-complete-deleted"] {
                let g = try PacksFixture.install(a)
                let child = try runChild(["--op", "remove", "--pack", "alpha"], env: ["BRIGLIA_PACK_TEST_CRASH": point])
                let info = PackStore.generations(of: g.pin).first { $0.generation == g.generation }
                let cls = PackStore.classify(table: table).first { $0.info.generation == g.generation }?.cls
                let skipped = PackStore.select("alpha", table: table) == nil && !PackStore.isReady("alpha", table: table).isReady
                // An install of the same pin racing that state never deletes it.
                guard case .acquired(let lock) = PackInstallLock.acquire(g.pin) else { setupFailed("crash-lock", "busy"); return }
                let discarded = try? PackStore.discardAttemptGeneration(lock)
                let (n2, _) = try PackStore.allocateGeneration(lock, attemptId: "racer")
                try PackStore.discardAttemptGeneration(lock)
                try PackStore.clearAttempt(lock)
                lock.release()
                // Before .complete's own turn it stays: never mistaken for an unfinished install.
                let keepsComplete = point == "after-complete-deleted" || info?.hasComplete == true
                let stillThere = keepsComplete && info?.removing == true && PackStore.generations(of: g.pin).contains { $0.generation == g.generation && $0.removing }
                let finish = PackStore.remove("alpha", oldOnly: point == "after-complete-deleted", table: table)
                let gone = !PackStore.generations(of: g.pin).contains { $0.generation == g.generation }
                check("TC35", "crash at \(point): .removing kept, skipped, listed as interrupted, untouched by a racing install, finished by the next remove",
                      child.killed && stillThere && cls == .removalInterrupted && skipped && n2 > g.generation
                        && (discarded ?? nil) == nil && removedCount(finish) >= 1 && gone,
                      "killed=\(child.killed) cls=\(String(describing: cls)) info=\(String(describing: info)) finish=\(finish.items)")
            }
        }
    }

    func runRecovery() {
        run("installer recovery rules") {
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let g1 = try PacksFixture.install(a)
            let r = g1.pin
            guard case .acquired(let lock) = PackInstallLock.acquire(r) else { setupFailed("rec-lock", "busy"); return }
            // An attempt record naming a PUBLISHED generation: never deleted.
            try PackFS.writeJSON(PackAttemptRecord(attemptId: "lying", bootId: nil, coordinator: .current, generation: 1, startedAt: Date()),
                                 PackStorePaths.pinFile(r, "attempt.json"))
            var refusedComplete = false
            do { try PackStore.discardAttemptGeneration(lock) } catch { refusedComplete = true }
            // .removing without .complete (crash after .complete was deleted): never deleted by recovery.
            let (n, dir) = try PackStore.allocateGeneration(lock, attemptId: "two")
            try PackFS.writeJSON(PackRemovingMarker(pid: 1, processStart: nil, startedAt: Date()), PackStorePaths.genSidecar(r, n, "removing"))
            var refusedRemoving = false
            do { try PackStore.discardAttemptGeneration(lock) } catch { refusedRemoving = true }
            try PackFS.unlinkFile(PackStorePaths.genSidecar(r, n, "removing"))
            // Another markerless folder the attempt does not name stays.
            let stray = PackStorePaths.genDir(r, 77)
            try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
            let discarded = try PackStore.discardAttemptGeneration(lock)
            check("TC36", "recovery deletes only the generation its own attempt names, never one with .complete or .removing, never another folder",
                  refusedComplete && refusedRemoving && discarded == n && RuntimeFS.kind(dir.path) == .absent
                    && RuntimeFS.kind(stray.path) == .directory && RuntimeFS.kind(PackStorePaths.genDir(r, 1).path) == .directory)
            lock.release()
            var guarded = 0
            do { try PackStore.discardAttemptGeneration(lock) } catch { guarded += 1 }
            let other = PacksFixture.ref(PacksFixture.pin("beta", "1.0"))
            if case .acquired(let otherLock) = PackInstallLock.acquire(other) {
                var forged = PackCompleteMarker(pack: "alpha", version: "1.0", pinDigest: r.digest, generation: 1, platform: "x",
                                                members: [], selfTest: .init(result: "passed"), publishedAt: Date())
                do { try PackStore.publish(otherLock, marker: forged) } catch { guarded += 1 }
                forged.pack = "beta"
                do { try PackStore.recordRefusal(otherLock, actualSha256: [], urls: []); guarded += 1 } catch {}
                try? PackStore.clearRefusalForRetry(otherLock)
                otherLock.release()
            }
            check("TC37", "lock-requiring operations refuse a released token and another pin's token", guarded == 3)
        }
    }
}
