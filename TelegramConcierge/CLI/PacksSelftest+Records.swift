import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PacksHarness {
    func runRecords() {
        run("refusal disk and records") {
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let r = PacksFixture.ref(a)
            guard case .acquired(let lock) = PackInstallLock.acquire(r) else { setupFailed("rec-lock", "busy"); return }
            try PackStore.recordRefusal(lock, actualSha256: ["11", "22"], urls: ["https://example.invalid/a"])
            let refusedNotInstalled = PackStore.isReady("alpha", table: table) == .refused(r)
            let underLock = try PackStore.refusalUnderLock(lock)
            try PackFS.write(Data("garbage".utf8), to: PackStorePaths.pinFile(r, "refused"))
            let garbageStillRefuses = try PackStore.refusalUnderLock(lock) != nil
            try PackStore.clearRefusalForRetry(lock)
            let clearedNow = try PackStore.refusalUnderLock(lock) == nil
            check("TC48", "a refusal blocks readiness and the install function (even unreadable) until the retry path clears it",
                  refusedNotInstalled && underLock?.actualSha256 == ["11", "22"] && garbageStillRefuses
                    && clearedNow)
            // Disk check (§10): free − Σ reservations ≥ peak + 500 MB.
            setenv("BRIGLIA_PACK_TEST_FREE_BYTES", "2000000000", 1)
            var first = false, second: PackFailureReport?
            if case .admitted = PackStore.reserve(lock, attemptId: "one", peakBytes: 1_000_000_000) { first = true }
            let b = PacksFixture.ref(PacksFixture.pin("beta", "1.0"))
            guard case .acquired(let bl) = PackInstallLock.acquire(b) else { setupFailed("rec-b", "busy"); return }
            if case .diskFull(let rep) = PackStore.reserve(bl, attemptId: "two", peakBytes: 1_000_000_000) { second = rep }
            try PackStore.releaseReservation(lock, attemptId: "one")
            var third = false
            if case .admitted = PackStore.reserve(bl, attemptId: "two", peakBytes: 1_000_000_000) { third = true }
            try PackStore.releaseReservation(bl, attemptId: "two")
            check("TC49", "the disk check counts live reservations and reports disk_full with numbers and a user action",
                  first && third && second?.cause == .disk_full && second?.userMustAct == true
                    && second?.details["free_bytes"] == "2000000000" && second?.details["reserved_bytes"] == "1000000000"
                    && second?.details["needed_bytes"] == "1500000000" && second?.userAction?.contains("500 MB") == true,
                  "\(String(describing: second?.json))")
            try PackFS.write(Data("{".utf8), to: PackStorePaths.reservationsDir.appendingPathComponent("bad-x.json"))
            var withBad = false
            if case .admitted = PackStore.reserve(bl, attemptId: "three", peakBytes: 1_000_000_000) { withBad = true }
            try PackStore.releaseReservation(bl, attemptId: "three")
            check("TC50", "an unreadable reservation is listed and counts zero", withBad && PackStore.reservations().contains { $0.name == "bad-x.json" && $0.record == nil })
            unsetenv("BRIGLIA_PACK_TEST_FREE_BYTES")
            bl.release()
            let cloexec = fcntl(lock.descriptor, F_GETFD) & FD_CLOEXEC != 0
            lock.release()
            // Cross-process install lock.
            if let holder = try startHolder(["--op", "hold-install", "--pack", "alpha"]) {
                var busy = false
                if case .busy = PackInstallLock.acquire(r, timeout: 0) { busy = true }
                stop(holder)
                var freed = false
                if case .acquired(let again) = PackInstallLock.acquire(r, timeout: 5) { freed = true; again.release() }
                check("TC51", "the install lock excludes other processes, is close-on-exec, and dies with its holder",
                      busy && freed && cloexec)
            } else { setupFailed("hold-install", "the holder did not start") }
            runPinnedLiveness()
        }
    }

    func runPinnedLiveness() {
        let me = PackProcessRef.current
        let live = PackPinnedRecord(pid: me.pid, start: me.start, bootId: RuntimeProcessIdentity.bootId(), pinTableDigest: "t",
                                    binary: nil, selections: [:], updatedAt: Date())
        var reused = live; reused.start = (me.start ?? 0) &+ 1
        var otherBoot = live; otherBoot.bootId = "not-this-boot"
        var dead = live; dead.pid = 999_998
        check("TC52", "process records: live only for the same boot, pid and start time",
              live.isLive && !reused.isLive && !otherBoot.isLive && !dead.isLive)
    }
}
