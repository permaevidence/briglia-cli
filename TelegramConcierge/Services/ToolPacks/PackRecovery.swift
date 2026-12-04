import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Attempt records and installer recovery (plan §4.1, r5-3, r6-1, r7-1)

enum PackSupervisorRecords {
    /// Appends one worker group to `.attempt.json` (durably) BEFORE the
    /// worker is released from its start gate.
    static func appendWorker(_ lock: PackInstallLock, _ g: PackAttemptRecord.WorkerGroup) throws {
        try lock.require(lock.ref)
        guard var a = try PackStore.attempt(lock.ref) else { throw PackStoreError("no attempt record to append a worker to") }
        a.workerGroups.append(g)
        try PackFS.writeJSON(a, PackStorePaths.pinFile(lock.ref, "attempt.json"))
    }
}

struct PackRecoveryOutcome: Equatable {
    enum Kind: Equatable {
        /// Nothing to recover, or everything of the dead attempt was cleaned.
        case clean
        /// Some recorded worker group could not be proven gone: nothing deleted.
        case survivors([PackProcessInfo])
        /// An interrupted disk-image attach is unresolved: nothing deleted.
        case attachUnresolved(String)
        case failed(String)
    }
    var kind: Kind
    var discardedGeneration: Int?
    var killedGroups: [Int32] = []

    var report: PackFailureReport? {
        switch kind {
        case .clean: return nil
        case .survivors(let list):
            let lines = list.map { "pid \($0.pid) ppid \($0.ppid) started \($0.start): \($0.command.isEmpty ? "(command unknown)" : $0.command)" }
            return PackFailureReport.make("", step: .unpack, cause: .survivors_unconfirmed,
                                          details: ["processes": lines.joined(separator: "\n"),
                                                    "pids": list.map { "\($0.pid)" }.joined(separator: " ")],
                                          userAction: "These processes are in the process group Briglia's installer used. Check that each one is a Briglia installer step (tar, ditto, unzip, hdiutil, pip or a pack self-test) before stopping it: `kill -TERM \(list.map { "\($0.pid)" }.joined(separator: " "))`.",
                                          next: ["briglia-toolchain status"])
        case .attachUnresolved(let why):
            return PackFailureReport.make("", step: .unpack, cause: .attach_unresolved, details: ["reason": why],
                                          userAction: "An interrupted disk-image install may still be completing. Restarting the Mac resolves it.",
                                          next: ["briglia-toolchain status"])
        case .failed(let why):
            return PackFailureReport.make("", step: .unpack, cause: .store_error, details: ["reason": why])
        }
    }
}

enum PackRecovery {
    // MARK: one recorded worker group

    enum GroupVerdict: Equatable { case gone, killed, survivors([PackProcessInfo]) }

    /// §4.1 "Recovery of leftover workers": a different boot → gone; ESRCH
    /// (or only zombies) → gone; the recorded leader alive with its pid AND
    /// start time → the group is ours: SIGTERM, SIGKILL, each preceded by a
    /// re-check of the leader; anything else → reported, never signalled.
    static func settle(_ g: PackAttemptRecord.WorkerGroup, recordedBoot: String?) -> GroupVerdict {
        if let b = recordedBoot, let now = RuntimeProcessIdentity.bootId(), b != now { return .gone }
        if PackProcessTable.groupGone(g.pgid) == true { return .gone }
        func leaderAlive() -> Bool {
            guard let s = g.leaderStart, let live = RuntimeProcessIdentity.startTime(pid: g.leaderPid) else { return false }
            return live == s && getpgid(g.leaderPid) == g.pgid
        }
        guard leaderAlive() else { return .survivors(PackProcessTable.liveMembers(of: g.pgid) ?? []) }
        for (sig, wait) in [(SIGTERM, PackWorkerRunner.termGrace), (SIGKILL, PackWorkerRunner.confirmWindow)] {
            guard leaderAlive() else {
                // The leader left between signals: no authority for more.
                if PackProcessTable.groupGone(g.pgid) == true { return .killed }
                return .survivors(PackProcessTable.liveMembers(of: g.pgid) ?? [])
            }
            killpg(g.pgid, sig)
            let end = Date().addingTimeInterval(wait)
            while Date() < end {
                if PackProcessTable.groupGone(g.pgid) == true { return .killed }
                usleep(50_000)
            }
        }
        return .survivors(PackProcessTable.liveMembers(of: g.pgid) ?? [])
    }

    // MARK: one pin, under its install lock

    /// Recovery of this pin's dead attempt. Deletes only after every
    /// recorded worker group is confirmed gone and any disk-image attach is
    /// resolved: the attempt's unpublished generation (never one with
    /// `.complete` or `.removing`), its scratch folder (never while mounted),
    /// its reservation, its stale cancel requests, then the record itself.
    /// Leftover scratch folders and reservations of this pin that name no
    /// attempt record are removed too (their attempt was cleared).
    static func recover(_ lock: PackInstallLock) -> PackRecoveryOutcome {
        let ref = lock.ref
        do { try lock.require(ref) } catch { return PackRecoveryOutcome(kind: .failed("\(error)")) }
        let attempt: PackAttemptRecord?
        do { attempt = try PackStore.attempt(ref) } catch {
            return PackRecoveryOutcome(kind: .failed("the attempt record is unreadable: \(error)"))
        }
        guard let a = attempt else {
            PackCancel.clearStale(lock, keepAttempt: nil)
            sweepLeftovers(lock, keep: nil)
            return PackRecoveryOutcome(kind: .clean)
        }
        var killed: [Int32] = []
        var survivors: [PackProcessInfo] = []
        for g in a.workerGroups {
            switch settle(g, recordedBoot: a.bootId) {
            case .gone: break
            case .killed: killed.append(g.pgid)
            case .survivors(let s): survivors += s
            }
        }
        if !survivors.isEmpty { return PackRecoveryOutcome(kind: .survivors(survivors), discardedGeneration: nil, killedGroups: killed) }
        let tmp = scratchDir(ref, attemptId: a.attemptId)
        if let unresolved = resolveDiskImage(tmp) {
            return PackRecoveryOutcome(kind: .attachUnresolved(unresolved), discardedGeneration: nil, killedGroups: killed)
        }
        do {
            // A generation that was published (crash after `.complete`) or is
            // being removed is never discarded; only the record is ended.
            let base = PackStorePaths.genDir(ref, a.generation).path
            let finished = RuntimeFS.kind(base + ".complete") != .absent || RuntimeFS.kind(base + ".removing") != .absent
            let discarded = finished ? nil : try PackStore.discardAttemptGeneration(lock)
            PackSeams.crash("recovery-after-discard")
            try removeScratch(tmp)
            try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, "progress"))
            try PackStore.releaseReservation(lock, attemptId: a.attemptId)
            PackCancel.clearStale(lock, keepAttempt: nil)
            try PackStore.clearAttempt(lock)
            sweepLeftovers(lock, keep: nil)
            return PackRecoveryOutcome(kind: .clean, discardedGeneration: discarded, killedGroups: killed)
        } catch {
            return PackRecoveryOutcome(kind: .failed("\(error)"), discardedGeneration: nil, killedGroups: killed)
        }
    }

    static func scratchDir(_ ref: PackPinRef, attemptId: String) -> URL {
        PackStorePaths.tmpDir.appendingPathComponent("\(ref.pin32)-\(attemptId)", isDirectory: true)
    }

    /// nil when no disk image of this scratch folder needs attention, or it
    /// was detached and confirmed gone now; otherwise why it is unresolved.
    static func resolveDiskImage(_ tmp: URL) -> String? {
        let state: PackAttachState?
        do { state = try PackDiskImage.readState(tmp) } catch { return "the disk-image state is unreadable: \(error)" }
        guard let state else {
            return PackDiskImage.isMountPoint(PackDiskImage.mountURL(tmp)) ? "a disk image is mounted in the scratch folder" : nil
        }
        switch PackDiskImage.decide(state: state, currentBoot: RuntimeProcessIdentity.bootId(), listing: PackDiskImage.listing()) {
        case .resolved:
            return PackDiskImage.isMountPoint(PackDiskImage.mountURL(tmp)) ? "a disk image is still mounted in the scratch folder" : nil
        case .detach(let dev):
            guard PackDiskImage.detachAndConfirm(dev, state: state, runner: nil, cwd: tmp.path) else {
                return "the attempt's disk image \(dev) could not be detached"
            }
            var s = state
            s.state = .detached
            try? PackDiskImage.writeState(s, tmp)
            return nil
        case .unresolved(let why):
            return "\(why) (\(PackDiskImage.holders(state.image)))"
        }
    }

    /// Scratch folders are never deleted while something is mounted in them.
    static func removeScratch(_ tmp: URL) throws {
        guard RuntimeFS.kind(tmp.path) != .absent else { return }
        if PackDiskImage.isMountPoint(PackDiskImage.mountURL(tmp)) {
            throw PackStoreError("\(tmp.lastPathComponent)/mount is still a mount point")
        }
        try PackFS.removeTree(tmp)
    }

    /// Under the pin's lock with no live attempt: scratch folders and
    /// reservations of this pin that belong to no recorded attempt.
    static func sweepLeftovers(_ lock: PackInstallLock, keep: String?) {
        let ref = lock.ref
        for name in PackFS.names(in: PackStorePaths.tmpDir) where name.hasPrefix(ref.pin32 + "-") {
            let id = String(name.dropFirst(ref.pin32.count + 1))
            if id == keep { continue }
            let tmp = PackStorePaths.tmpDir.appendingPathComponent(name, isDirectory: true)
            if resolveDiskImage(tmp) == nil { try? removeScratch(tmp) }
        }
        for r in PackStore.reservations() where r.name.hasPrefix(ref.pin32 + "-") {
            let id = String(r.name.dropFirst(ref.pin32.count + 1).dropLast(".json".count))
            if id == keep { continue }
            try? PackFS.unlinkFile(PackStorePaths.reservationsDir.appendingPathComponent(r.name))
        }
    }

    // MARK: other pins' leftovers (global listing → per-pin lock, non-blocking)

    /// Reservations whose owner is positively gone: each candidate pin is
    /// recovered under its own install lock, taken non-blocking (skipped
    /// while busy). Called before a new reservation and by `remove`.
    static func sweepStaleReservations(except current: PackPinRef?) {
        for r in PackStore.reservations() {
            guard let rec = r.record, rec.pinDigest.count >= 32 else { continue }
            let pin32 = String(rec.pinDigest.prefix(32))
            if pin32 == current?.pin32 { continue }
            let owner = PackProcessRef(pid: rec.pid, start: rec.start)
            let otherBoot = rec.bootId.map { b in RuntimeProcessIdentity.bootId().map { $0 != b } ?? false } ?? false
            guard otherBoot || !owner.isAlive else { continue }
            guard let version = rec.version ?? versionForPin(pack: rec.pack, pin32: pin32) else { continue }
            let ref = PackPinRef(pack: rec.pack, version: version, digest: rec.pinDigest)
            guard case .acquired(let lock) = PackInstallLock.acquire(ref, timeout: 0) else { continue }
            _ = recover(lock)
            lock.release()
        }
    }

    static func versionForPin(pack: String, pin32: String) -> String? {
        for n in PackFS.names(in: PackStorePaths.packDir(pack)) where n.hasSuffix("-\(pin32).lock") {
            let v = String(n.dropLast("-\(pin32).lock".count))
            if PackPin.validVersion(v) { return v }
        }
        return nil
    }
}
