import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Regressions for the round-1 review findings (items 1–5 and the Q4 note).
extension PacksHarness {
    func runRoundOne() {
        run("round one removal identity") {
            // Two pins of one pack and version; the table selects B.
            let pinA = PacksFixture.pin("alpha", "1.0", salt: "A")
            let pinB = PacksFixture.pin("alpha", "1.0", salt: "B")
            let a1 = try PacksFixture.install(pinA)
            let b1 = try PacksFixture.install(pinB)
            table.pins = [pinB]
            var m = PackStore.marker(a1)!
            m.pinDigest = b1.digest                       // a damaged marker naming B
            try PackFS.writeJSON(m, PackStorePaths.genSidecar(a1.pin, 1, "complete"))
            try PackFS.writeJSON(PackRemovingMarker(pid: 1, processStart: nil, startedAt: Date()), PackStorePaths.genSidecar(a1.pin, 1, "removing"))
            let r = PackStore.remove("alpha", oldOnly: true, table: table)
            check("TC53", "a damaged marker never redirects removal: A (interrupted) is finished, B (selected) is untouched",
                  RuntimeFS.kind(PackStorePaths.genDir(a1.pin, 1).path) == .absent
                    && RuntimeFS.kind(PackStorePaths.genDir(b1.pin, 1).path) == .directory
                    && PackStore.isReady("alpha", table: table) == .ready(.init(gen: b1, viaPrevious: false), path: PackStorePaths.genDir(b1.pin, 1).path),
                  "\(r.items)")
        }
        run("round one dependency edges") {
            let fonts = PacksFixture.pin("fonts", "1.0")
            let left = PacksFixture.pin("left", "1.0", deps: ["fonts"])
            let right = PacksFixture.pin("right", "1.0", deps: ["fonts"])
            let root = PacksFixture.pin("root", "1.0", deps: ["left", "right"])
            table.pins = [fonts, left, right, root]
            let f1 = try PacksFixture.install(fonts)
            let f2 = try PacksFixture.install(fonts)
            _ = try PacksFixture.install(left, dependsOn: [f1])
            _ = try PacksFixture.install(right, dependsOn: [f2])
            _ = try PacksFixture.install(root)
            var conflict = false
            if case .failed(let rep) = PackStore.admit("root", table: table), rep.cause == .dependency_failed { conflict = true }
            var free = true
            for g in [f1, f2] {
                if case .locked(let probe) = PackFlock.take(PackStorePaths.genSidecar(g.pin, g.generation, "use"), mode: .exclusive, create: false) {
                    probe.release()
                } else { free = false }
            }
            var leftAlone = false
            if case .admitted(let lease) = PackStore.admit("left", table: table) { leftAlone = lease.selections["fonts"]?.gen == f1; lease.release() }
            check("TC54", "two edges requiring different versions of one pack fail with dependency_failed (no lock left behind)",
                  conflict && free && leftAlone)
        }
        run("round one exact dependency checks") {
            let fonts = PacksFixture.pin("fonts", "1.0")
            let ff = PacksFixture.pin("ffmpeg", "9.1", deps: ["fonts"])
            table.pins = [ff, fonts]
            let f1 = try PacksFixture.install(fonts)
            _ = try PacksFixture.install(ff, dependsOn: [f1])
            _ = try PacksFixture.install(fonts)            // g2 exists and is selected for fonts itself
            func depFailed() -> Bool {
                if case .failed(let rep) = PackStore.admit("ffmpeg", table: table), rep.cause == .dependency_failed { return true }
                return false
            }
            let baseline: Bool
            if case .admitted(let l) = PackStore.admit("ffmpeg", table: table) { baseline = true; l.release() } else { baseline = false }
            try PackFS.write(Data("x".utf8), to: PackStorePaths.pinFile(f1.pin, "refused"))
            let refused = depFailed()
            try PackFS.unlinkFile(PackStorePaths.pinFile(f1.pin, "refused"))
            let bin = PackStorePaths.genDir(f1.pin, 1).appendingPathComponent("bin")
            _ = chmod(bin.path, 0o755)
            let file = bin.appendingPathComponent("fonts")
            _ = chmod(file.path, 0o644)
            try Data("hel".utf8).write(to: file)
            let truncated = depFailed()
            try Data("hello".utf8).write(to: file)
            _ = chmod(file.path, 0o444); _ = chmod(bin.path, 0o555)
            table.pins = [ff, PacksFixture.pin("fonts", "2.0")]    // f1's pin no longer accepted
            let unaccepted = depFailed()
            check("TC55", "a baked dependency must be accepted by this release, not refused, and intact (members)",
                  baseline && refused && truncated && unaccepted, "\(baseline) \(refused) \(truncated) \(unaccepted)")
        }
        runRoundOneRoot()
        runRoundOneVenv()
    }

    func runRoundOneRoot() {
        run("round one linked root") {
            let real = group.appendingPathComponent("real-store")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            let linkRoot = group.appendingPathComponent("linked-store")
            try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: real)
            PackStorePaths.rootOverride = linkRoot
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let g1 = try PacksFixture.install(a)
            let listed = PackStore.status(table: table).generations.contains { $0.pack == "alpha" && $0.info.generation == g1.generation }
            setenv("BRIGLIA_PACK_TEST_FREE_BYTES", "9000000000", 1)
            var reserved = false
            if case .acquired(let l) = PackInstallLock.acquire(g1.pin) {
                if case .admitted = PackStore.reserve(l, attemptId: "x", peakBytes: 1) { reserved = true }
                try? PackStore.releaseReservation(l, attemptId: "x")
                l.release()
            }
            unsetenv("BRIGLIA_PACK_TEST_FREE_BYTES")
            let ready = PackStore.isReady("alpha", table: table).isReady
            let r = PackStore.remove("alpha", oldOnly: false, table: table)
            check("TC56", "a relocated (symlinked) store root: selection, status, disk check and removal all work through it",
                  listed && reserved && ready && removedCount(r) == 1
                    && RuntimeFS.kind(real.appendingPathComponent("alpha/\(g1.pin.stem)-g1").path) == .absent, "\(r.items)")
        }
    }

    func runRoundOneVenv() {
        run("round one venv records") {
            let py = PacksFixture.pin("python", "3.14.10")
            let other = PacksFixture.pin("python", "3.14.11")
            let p1 = try PacksFixture.install(py)
            table.pins = [other]                            // p1 is not selected by this binary
            let venv = group.appendingPathComponent("venv-real")
            try FileManager.default.createDirectory(at: venv, withIntermediateDirectories: true)
            let link = group.appendingPathComponent("venv-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: venv)
            try PackStore.recordDerivedEnvironment(path: link.path, base: p1)
            let keptByLink = cls(p1) == .kept
            try FileManager.default.removeItem(at: link)
            let goneAfter = cls(p1) == .old
            try PackFS.write(Data("{".utf8), to: PackStorePaths.derivedDir.appendingPathComponent("broken.json"))
            let keptByUnreadable = cls(p1) == .kept
            var relativeRefused = false
            do { try PackStore.recordDerivedEnvironment(path: "venv", base: p1) } catch { relativeRefused = true }
            check("TC57", "venv records: a link to a live venv protects; only a positively gone path drops it; an unreadable record keeps python; relative paths refused",
                  keptByLink && goneAfter && keptByUnreadable && relativeRefused)
            // The disk check refuses while a reservation cannot be read (item 4).
            setenv("BRIGLIA_PACK_TEST_FREE_BYTES", "9000000000", 1)
            try PackFS.write(Data("{".utf8), to: PackStorePaths.reservationsDir.appendingPathComponent("0123-bad.json"))
            var blocked = false
            if case .acquired(let l) = PackInstallLock.acquire(p1.pin) {
                if case .blocked(let rep) = PackStore.reserve(l, attemptId: "y", peakBytes: 1), rep.details["reservation"] == "0123-bad.json" { blocked = true }
                l.release()
            }
            unsetenv("BRIGLIA_PACK_TEST_FREE_BYTES")
            check("TC50", "an unreadable reservation blocks new reservations (its amount is unknown) and is named in the report", blocked)
        }
    }
}
