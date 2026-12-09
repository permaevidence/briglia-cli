import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PacksHarness {
    func runSelection() {
        run("marker placement") {
            // Publication by hand (no fixture clean-up afterwards), so a
            // misplaced marker shows here as an assertion, not a setup error.
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let r = PacksFixture.ref(a)
            guard case .acquired(let lock) = PackInstallLock.acquire(r) else { setupFailed("mp-lock", "busy"); return }
            let (n, dir) = try PackStore.allocateGeneration(lock, attemptId: "placement")
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: dir.appendingPathComponent("bin/alpha"))
            try PackStore.publish(lock, marker: PackCompleteMarker(pack: "alpha", version: "1.0", pinDigest: r.digest, generation: n,
                                                                   platform: PacksFixture.platform.rawValue,
                                                                   members: PacksFixture.defaultMembers("alpha"),
                                                                   selfTest: .init(result: "passed", seconds: 0.1), publishedAt: Date()))
            lock.release()
            let g1 = PackGenRef(pin: r, generation: n)
            let inside = PackFS.names(in: dir)
            check("TC13", "publication: payload read-only, .complete and .use beside it (not inside), marker valid",
                  !PacksFixture.hasWriteBit(dir) && inside == ["bin"]
                    && RuntimeFS.kind(dir.path + ".complete") == .regular && RuntimeFS.kind(dir.path + ".use") == .regular
                    && PackStore.marker(g1)?.pinDigest == g1.digest, "\(inside)")
        }
        run("publication and selection") {
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let g1 = try PacksFixture.install(a)
            guard case .acquired(let lock) = PackInstallLock.acquire(g1.pin) else { setupFailed("pub-lock", "busy"); return }
            let again = PackCompleteMarker(pack: "alpha", version: "1.0", pinDigest: g1.digest, generation: 1, platform: "x",
                                           members: [], selfTest: .init(result: "passed"), publishedAt: Date())
            var refusedDouble = false
            do { try PackStore.publish(lock, marker: again) } catch { refusedDouble = true }
            check("TC14", "publication refuses a generation this attempt is not building (or one already published)", refusedDouble)
            lock.release()
            let g2 = try PacksFixture.install(a)
            check("TC15", "selection: the highest valid generation", PackStore.select("alpha", table: table)?.gen == g2)
            guard case .acquired(let lock2) = PackInstallLock.acquire(g1.pin) else { setupFailed("ret-lock", "busy"); return }
            try PackStore.retire(lock2, generation: 1, replacedBy: 2)
            lock2.release()
            try PackFS.writeJSON(PackRemovingMarker(pid: 1, processStart: nil, startedAt: Date()), PackStorePaths.genSidecar(g2.pin, 2, "removing"))
            check("TC16", "selection skips .removing and .retired generations",
                  PackStore.select("alpha", table: table) == nil, "\(String(describing: PackStore.select("alpha", table: table)))")
            try PackFS.unlinkFile(PackStorePaths.genSidecar(g2.pin, 2, "removing"))
            // A marker whose full digest differs (same 32-character prefix) is a collision.
            let g3 = try PacksFixture.install(a)
            let m3 = PackStorePaths.genSidecar(g3.pin, 3, "complete")
            var marker = PackStore.marker(g3)!
            marker.pinDigest = String(g3.digest.prefix(32)) + String(repeating: "0", count: 32)
            try PackFS.writeJSON(marker, m3)
            check("TC17", "a pin collision (same 32-char prefix, other digest) is never selected",
                  PackStore.select("alpha", table: table)?.gen == g2)
            // acceptsPrevious: only when the own pin has nothing ready.
            let oldPin = PacksFixture.pin("beta", "1.0")
            let gOld = try PacksFixture.install(oldPin)
            let newPin = PacksFixture.pin("beta", "2.0", previous: [PackPreviousPin(version: "1.0", digest: gOld.digest)])
            table.pins = [a, newPin]
            let viaPrev = PackStore.select("beta", table: table)
            let gNew = try PacksFixture.install(newPin)
            let own = PackStore.select("beta", table: table)
            check("TC18", "acceptsPrevious is used only while the own pin has no ready generation",
                  viaPrev?.gen == gOld && viaPrev?.viaPrevious == true && own?.gen == gNew && own?.viaPrevious == false)
            runReadiness(a, g2)
        }
    }

    func runReadiness(_ a: PackPin, _ g2: PackGenRef) {
        let file = PackStorePaths.genDir(g2.pin, 2).appendingPathComponent("bin/alpha")
        let binDir = file.deletingLastPathComponent().path
        check("TC19", "readiness: a complete selected generation is ready",
              PackStore.isReady("alpha", table: table).isReady, "\(PackStore.isReady("alpha", table: table))")
        _ = chmod(binDir, 0o755)
        _ = chmod(file.path, 0o644)
        try? Data("hello!".utf8).write(to: file)
        let wrongSize = PackStore.isReady("alpha", table: table)
        try? FileManager.default.removeItem(at: file)
        let missing = PackStore.isReady("alpha", table: table)
        try? Data("hello".utf8).write(to: file)
        _ = chmod(file.path, 0o444)
        _ = chmod(binDir, 0o555)
        var damaged = 0
        for r in [wrongSize, missing] { if case .damaged = r { damaged += 1 } }
        check("TC20", "readiness checks every member's presence and pinned size", damaged == 2, "\(wrongSize) \(missing)")
        try? PackFS.writeJSON(PackRemovingMarker(pid: 1, processStart: nil, startedAt: Date()), PackStorePaths.genSidecar(g2.pin, 2, "removing"))
        let removing = PackStore.isReady("alpha", table: table)
        try? PackFS.unlinkFile(PackStorePaths.genSidecar(g2.pin, 2, "removing"))
        // g1 retired, g2 removing, g3 a collision: the canonical selector has nothing.
        check("TC21", "a fresh readiness check rejects a .removing generation (and picks no other)", removing == .notInstalled, "\(removing)")
        try? PackFS.write(Data("x".utf8), to: PackStorePaths.pinFile(g2.pin, "refused"))
        let refused = PackStore.isReady("alpha", table: table)
        try? PackFS.unlinkFile(PackStorePaths.pinFile(g2.pin, "refused"))
        check("TC22", "a refused pin is never ready (even with an unreadable refusal file)", refused == .refused(g2.pin), "\(refused)")
        // The selected folder replaced by a link to elsewhere. The published
        // folder is read-only (0555); macOS 15 refuses to rename a directory
        // without write access to it (macOS 27 allows it), so the folder gets
        // u+w for the move and its mode back afterwards. The setup is checked:
        // a folder that was never replaced must not pass as a refusal.
        let dir = PackStorePaths.genDir(g2.pin, 2)
        let moved = PackStorePaths.packDir("alpha").appendingPathComponent("moved-g2")
        // The selection as made before the swap, so the folder check of
        // selectedProblem is exercised directly too (the selector itself
        // already skips a non-directory generation).
        let selBefore = PackStore.select("alpha", table: table)
        var st = stat()
        let mode0: mode_t = lstat(dir.path, &st) == 0 ? st.st_mode & 0o7777 : 0o555
        _ = chmod(dir.path, mode0 | 0o200)
        let renamed = rename(dir.path, moved.path) == 0 ? 0 : errno
        _ = chmod(moved.path, mode0)
        var linkError = ""
        do { try FileManager.default.createSymbolicLink(at: dir, withDestinationURL: moved) } catch { linkError = "\(error)" }
        let planted = renamed == 0 && linkError.isEmpty && RuntimeFS.kind(dir.path) == .symlink
        let linked = PackStore.isReady("alpha", table: table)
        let problem = selBefore.flatMap { sel in
            a.platform(PacksFixture.platform).flatMap { pp in a.digest(for: PacksFixture.platform).flatMap { PackStore.selectedProblem(sel, pp, ownDigest: $0) } }
        }
        if RuntimeFS.kind(dir.path) == .symlink { try? FileManager.default.removeItem(at: dir) }
        if RuntimeFS.kind(moved.path) == .directory {
            _ = chmod(moved.path, mode0 | 0o200)
            _ = rename(moved.path, dir.path)
            _ = chmod(dir.path, mode0)
        }
        var after = stat()
        let restored = lstat(dir.path, &after) == 0 && (after.st_mode & S_IFMT) == S_IFDIR && (after.st_mode & 0o7777) == mode0
        if planted {
            check("TC23", "a version folder replaced by a symlink is not ready", !linked.isReady, "\(linked)")
            check("TC23b", "the readiness folder check itself refuses a selected generation whose folder became a symlink",
                  selBefore?.gen == g2 && problem == "the version folder is not a directory", "\(String(describing: selBefore)) \(String(describing: problem))")
        } else {
            setupFailed("TC23", "could not replace the version folder by a symlink (rename errno \(renamed): \(String(cString: strerror(renamed))); link: \(linkError))")
        }
        if !restored { setupFailed("TC23-restore", "the version folder was not put back as a directory with mode \(String(mode0, radix: 8))") }
        let tools = PacksFixture.pin("tools", "0", provider: .distro, distro: ["sh"])
        let gone = PacksFixture.pin("gone", "0", provider: .distro, distro: ["sh", "briglia-no-such-tool"])
        let none = PacksFixture.pin("none", "0", provider: .unsupported)
        let t = PackPinTable(pins: [tools, gone, none], platform: PacksFixture.platform)
        check("TC24", "distro providers resolve every tool; unsupported is never ready",
              PackStore.isReady("tools", table: t).isReady && PackStore.isReady("gone", table: t) == .distroMissing(["briglia-no-such-tool"])
                && PackStore.isReady("none", table: t) == .unsupported && PackStore.isReady("nope", table: t) == .unknownPack)
    }

    func runAdmission() {
        run("admission") {
            let fonts = PacksFixture.pin("fonts", "1.0")
            let fmpeg = PacksFixture.pin("ffmpeg", "9.1", deps: ["fonts"])
            table.pins = [fmpeg, fonts]
            let f1 = try PacksFixture.install(fonts)
            let m1 = try PacksFixture.install(fmpeg, dependsOn: [f1])
            let f2 = try PacksFixture.install(fonts)
            guard case .admitted(let lease) = PackStore.admit("ffmpeg", table: table) else { setupFailed("admit", "not admitted"); return }
            let exBusy: Bool
            if case .busy = PackFlock.take(PackStorePaths.genSidecar(f1.pin, 1, "use"), mode: .exclusive, create: false) { exBusy = true } else { exBusy = false }
            check("TC25", "admission locks the dependsOn closure, using the exact baked generation (fonts g1, not g2)",
                  lease.selections["ffmpeg"]?.gen == m1 && lease.selections["fonts"]?.gen == f1 && exBusy
                    && lease.paths["fonts"] == PackStorePaths.genDir(f1.pin, 1).path && f2.generation == 2)
            var cloexec = lease.descriptors.allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 }
            lease.release()
            if case .admitted(let inh) = PackStore.admit("ffmpeg", table: table, inheritable: true) {
                cloexec = cloexec && inh.descriptors.allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC == 0 }
                inh.release()
            } else { cloexec = false }
            check("TC26", "admission descriptors are close-on-exec unless the lease is inheritable (the exec path)", cloexec)
            // The baked dependency being removed: dependency_failed, never another fonts version.
            try PackFS.writeJSON(PackRemovingMarker(pid: 1, processStart: nil, startedAt: Date()), PackStorePaths.genSidecar(f1.pin, 1, "removing"))
            var depFailed = false
            if case .failed(let rep) = PackStore.admit("ffmpeg", table: table), rep.cause == .dependency_failed { depFailed = true }
            try PackFS.unlinkFile(PackStorePaths.genSidecar(f1.pin, 1, "removing"))
            check("TC27", "a baked dependency that is being removed fails admission (dependency_failed)", depFailed)
            // A remover holding .use exclusively: release all, re-resolve once, busy_removing.
            guard case .locked(let ex) = PackFlock.take(PackStorePaths.genSidecar(f1.pin, 1, "use"), mode: .exclusive, create: false) else {
                setupFailed("ex-lock", "could not take .use"); return
            }
            var busy = false
            if case .failed(let rep) = PackStore.admit("ffmpeg", table: table), rep.cause == .busy_removing { busy = true }
            let ffmpegFree: Bool
            if case .locked(let probe) = PackFlock.take(PackStorePaths.genSidecar(m1.pin, 1, "use"), mode: .exclusive, create: false) {
                ffmpegFree = true; probe.release()
            } else { ffmpegFree = false }
            ex.release()
            // A generation whose .use is gone (removal's last step) admits nobody.
            let use = PackStorePaths.genSidecar(f1.pin, 1, "use")
            try FileManager.default.removeItem(at: use)
            var noUse = false
            if case .failed(let rep) = PackStore.admit("ffmpeg", table: table), rep.cause == .busy_removing { noUse = true }
            try PackFS.write(Data(), to: use)
            busy = busy && noUse
            check("TC28", "contention (or a missing .use) releases every lock already taken and reports busy_removing", busy && ffmpegFree)
            runRevalidate(m1, f1)
        }
    }

    func runRevalidate(_ m1: PackGenRef, _ f1: PackGenRef) {
        let own = PackStore.Resolved(pack: "ffmpeg", sel: .init(gen: m1, viaPrevious: false), exact: false)
        let prev = PackStore.Resolved(pack: "ffmpeg", sel: .init(gen: m1, viaPrevious: true), exact: false)
        var other = own; other.sel.gen.digest = String(repeating: "1", count: 64)
        let baseOK = PackStore.revalidate(own) && !PackStore.revalidate(other)
        let retired = PackStorePaths.genSidecar(m1.pin, 1, "retired")
        try? PackFS.writeJSON(PackRetiredMarker(replacedBy: 9, at: Date()), retired)
        let retiredRule = !PackStore.revalidate(own) && PackStore.revalidate(prev)
        try? PackFS.unlinkFile(retired)
        try? PackFS.writeJSON(PackRemovingMarker(pid: 1, processStart: nil, startedAt: Date()), PackStorePaths.genSidecar(m1.pin, 1, "removing"))
        let removingRule = !PackStore.revalidate(own) && !PackStore.revalidate(prev)
        try? PackFS.unlinkFile(PackStorePaths.genSidecar(m1.pin, 1, "removing"))
        check("TC29", "re-validation: digest as selected, no .removing, .retired only for acceptsPrevious selections",
              baseOK && retiredRule && removingRule)
        // Cross-process: a consumer in another process blocks removal.
        if let holder = try? startHolder(["--op", "hold-use", "--pack", "ffmpeg"]) {
            let r = PackStore.remove("fonts", oldOnly: false, table: table)
            let f1Refused = r.items.contains { $0.generation.hasSuffix("-g1") && refusedCause($0.outcome) == .busy_in_use }
            stop(holder)
            check("TC30", "a consumer admitted in another process makes removal of its dependency refuse (busy_in_use)",
                  f1Refused && RuntimeFS.kind(PackStorePaths.genDir(f1.pin, 1).path) == .directory, "\(r.items)")
        } else { setupFailed("hold-use", "the holder did not start") }
    }

    func refusedCause(_ o: PackRemovalResult.Outcome) -> PackFailureReport.Cause? {
        if case .refused(let r) = o { return r.cause }
        return nil
    }

    func removedCount(_ r: PackRemovalResult) -> Int {
        r.items.filter { if case .removed = $0.outcome { return true }; return false }.count
    }
}
