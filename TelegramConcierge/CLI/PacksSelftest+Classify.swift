import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PacksHarness {
    func cls(_ g: PackGenRef) -> PackGenClass? {
        PackStore.classify(table: table).first { $0.pack == g.pack && $0.info.generation == g.generation && $0.info.version == g.version }?.cls
    }

    func runClassification() {
        run("old classification") {
            // A repair: g1 retired once g2 is selected → old.
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let a1 = try PacksFixture.install(a)
            let a2 = try PacksFixture.install(a)
            guard case .acquired(let l) = PackInstallLock.acquire(a1.pin) else { setupFailed("cls-lock", "busy"); return }
            try PackStore.retire(l, generation: 1, replacedBy: 2)
            l.release()
            check("TC38", "a repaired pin's g1 is old once g2 is selected; g2 is kept",
                  cls(a1) == .old && cls(a2) == .kept)
            // acceptsPrevious fallback in use: NOT old.
            let pOld = PacksFixture.pin("beta", "1.0")
            let b1 = try PacksFixture.install(pOld)
            let pNew = PacksFixture.pin("beta", "2.0", previous: [PackPreviousPin(version: "1.0", digest: b1.digest)])
            table.pins = [a, pNew]
            check("TC39", "a fallback selected through acceptsPrevious is not old", cls(b1) == .kept)
            // Mixed releases: the current table selects b2; a live process record still selects b1.
            let b2 = try PacksFixture.install(pNew)
            try PackStore.writePinnedRecord(table: table, selections: ["beta": .init(gen: b1, viaPrevious: true)])
            let keptByLive = cls(b1)
            PackStore.removeOwnPinnedRecord()
            let oldAfter = cls(b1)
            check("TC40", "a generation a running Briglia selects is kept; old once that record is gone",
                  keptByLive == .kept && oldAfter == .old && cls(b2) == .kept)
            // A stopped assistant of the current release: no record, but its own selector picks b2.
            check("TC41", "the invoking binary's own selection is kept without any process record",
                  PackStore.pinnedRecords().isEmpty && cls(b2) == .kept)
            // A recorded venv base is kept while the venv exists.
            let venv = group.appendingPathComponent("venv")
            try FileManager.default.createDirectory(at: venv, withIntermediateDirectories: true)
            try PackStore.recordDerivedEnvironment(path: venv.path, base: b1)
            let keptByVenv = cls(b1)
            let rOld = PackStore.remove("beta", oldOnly: true, table: table)
            try FileManager.default.removeItem(at: venv)
            check("TC42", "a recorded venv base is kept (and survives remove --old)",
                  keptByVenv == .kept && removedCount(rOld) == 0 && RuntimeFS.kind(PackStorePaths.genDir(b1.pin, 1).path) == .directory)
            // dependsOn target of a kept generation.
            let fonts = PacksFixture.pin("fonts", "1.0")
            let ff = PacksFixture.pin("ffmpeg", "9.1", deps: ["fonts"])
            table.pins = [a, pNew, fonts, ff]
            let f1 = try PacksFixture.install(fonts)
            _ = try PacksFixture.install(ff, dependsOn: [f1])
            let f2 = try PacksFixture.install(fonts)
            check("TC43", "a dependsOn target of a kept generation is kept (fonts g1 baked into ffmpeg) though not selected",
                  cls(f1) == .kept && cls(f2) == .kept)
            // remove --old: only old ones go; the result lists nothing kept.
            let r = PackStore.remove("alpha", oldOnly: true, table: table)
            let rb = PackStore.remove("beta", oldOnly: true, table: table)
            check("TC44", "remove --old deletes exactly the old generations (alpha g1, beta g1) and spares selected ones",
                  removedCount(r) == 1 && removedCount(rb) == 1 && cls(a2) == .kept && cls(b2) == .kept
                    && RuntimeFS.kind(PackStorePaths.genDir(a1.pin, 1).path) == .absent
                    && RuntimeFS.kind(PackStorePaths.genDir(b1.pin, 1).path) == .absent, "\(r.items) \(rb.items)")
            // remove (all) lists what will stop working.
            try FileManager.default.createDirectory(at: venv, withIntermediateDirectories: true)
            try PackStore.recordDerivedEnvironment(path: venv.path, base: f1)
            let rf = PackStore.remove("fonts", oldOnly: false, table: table)
            check("TC45", "remove (all) deletes selected versions too and lists dependent venvs and generations",
                  removedCount(rf) == 2 && rf.dependentVenvs == [venv.path] && rf.dependentGenerations == ["ffmpeg g1"], "\(rf)")
            runStatusTotals()
        }
    }

    func runStatusTotals() {
        let s = PackStore.status(table: table)
        let syn = PackStoreStatus(generations: s.generations.map { var g = $0; g.cls = .old; g.bytes = 1_100_000_000; return g },
                                  reservations: [], refusedPins: [])
        let offers = syn.removalOffers(table: table)
        check("TC46", "status: old total, the ~2 GB note threshold, and removal offers (text only)",
              !s.oldNoteNeeded && syn.oldNoteNeeded && offers.contains { $0.text.hasPrefix("Remove the previous Test alpha (frees ") },
              "\(offers.map(\.text))")
    }

    func runNoAutomaticDeletion() {
        run("no automatic deletion") {
            let a = PacksFixture.pin("alpha", "1.0")
            let c = PacksFixture.pin("gamma", "1.0")
            table.pins = [a, c]
            let a1 = try PacksFixture.install(a)
            _ = try PacksFixture.install(a)
            guard case .acquired(let l) = PackInstallLock.acquire(a1.pin) else { setupFailed("nad-lock", "busy"); return }
            try PackStore.retire(l, generation: 1, replacedBy: 2)
            l.release()
            let before = PacksFixture.snapshot()
            // Every non-removal entry point, repeatedly: status (also with
            // dead process records), selection, readiness, admission, an
            // install of another pack (and its abandoned attempt), the disk
            // check, process records, offers.
            try PackFS.writeJSON(PackPinnedRecord(pid: 999_999, start: 1, bootId: "other-boot", pinTableDigest: "x", binary: nil,
                                                  selections: [:], updatedAt: Date()),
                                 PackStorePaths.pinnedDir.appendingPathComponent("999999-1.json"))
            for _ in 0..<3 {
                let s = PackStore.status(table: table)
                _ = s.removalOffers(table: table)
                _ = PackStore.isReady("alpha", table: table)
                if case .admitted(let lease) = PackStore.admit("alpha", table: table) { lease.release() }
                try PackStore.writePinnedRecord(table: table, selections: [:])
            }
            let g = try PacksFixture.install(c)
            guard case .acquired(let cl) = PackInstallLock.acquire(g.pin) else { setupFailed("nad-c", "busy"); return }
            _ = try PackStore.allocateGeneration(cl, attemptId: "abandoned")
            try PackStore.discardAttemptGeneration(cl)
            try PackStore.clearAttempt(cl)
            if case .admitted(let url) = PackStore.reserve(cl, attemptId: "abandoned", peakBytes: 1) { _ = url }
            try PackStore.releaseReservation(cl, attemptId: "abandoned")
            cl.release()
            PackStore.removeOwnPinnedRecord()
            let after = PacksFixture.snapshot().filter { !$0.hasPrefix("gamma/") && !$0.hasPrefix("/gamma/") }
            let deadPruned = RuntimeFS.kind(PackStorePaths.pinnedDir.appendingPathComponent("999999-1.json").path) == .absent
            check("TC47", "no automatic deletion: status, selection, readiness, admission, installs, disk checks and records delete no generation",
                  after == before && deadPruned, "before=\(before.count) after=\(after.count)")
        }
    }
}
