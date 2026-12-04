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
    /// Parked attempts of this pin that are still unresolved (status).
    var parkedUnresolved: [String] = []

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

    enum GroupVerdict: Equatable {
        case gone, killed
        /// Not proven gone (members listed, or a placeholder when the
        /// process table cannot be read): never evidence of extinction.
        case unresolved([PackProcessInfo])
    }

    static func unreadable(_ pgid: Int32) -> [PackProcessInfo] {
        [PackProcessInfo(pid: pgid, ppid: 0, pgid: pgid, start: 0, zombie: false, command: "(process table unreadable: the group may still exist)")]
    }

    /// §4.1 "Recovery of leftover workers": a different boot → gone; no live
    /// member (or ESRCH) → gone; the recorded leader alive with its pid AND
    /// start time, still leading the group, and no member older than it →
    /// the group is ours: SIGTERM, SIGKILL, each preceded by a re-check of the
    /// leader; anything else → reported, never signalled.
    static func settle(_ g: PackAttemptRecord.WorkerGroup, recordedBoot: String?) -> GroupVerdict {
        if let b = recordedBoot, let now = RuntimeProcessIdentity.bootId(), b != now { return .gone }
        func members() -> [PackProcessInfo]? { PackProcessTable.liveMembers(of: g.pgid) }
        guard let first = members() else {
            return PackProcessTable.groupGone(g.pgid) == true ? .gone : .unresolved(unreadable(g.pgid))
        }
        if first.isEmpty { return .gone }
        func leaderAlive() -> Bool {
            guard let s = g.leaderStart, let live = RuntimeProcessIdentity.startTime(pid: g.leaderPid) else { return false }
            return live == s && getpgid(g.leaderPid) == g.pgid
        }
        guard leaderAlive(), let leaderStart = g.leaderStart else { return .unresolved(first) }
        // A member that started before the recorded leader cannot be its
        // descendant: the group is not provably ours.
        if first.contains(where: { $0.pid != g.leaderPid && $0.start < leaderStart }) { return .unresolved(first) }
        for (sig, wait) in [(SIGTERM, PackWorkerRunner.termGrace), (SIGKILL, PackWorkerRunner.confirmWindow)] {
            guard leaderAlive() else {
                // The leader left between signals: no authority for more.
                guard let now = members() else { return .unresolved(unreadable(g.pgid)) }
                return now.isEmpty ? .killed : .unresolved(now)
            }
            killpg(g.pgid, sig)
            let end = Date().addingTimeInterval(wait)
            while Date() < end {
                guard let now = members() else { return .unresolved(unreadable(g.pgid)) }
                if now.isEmpty { return .killed }
                usleep(50_000)
            }
        }
        return .unresolved(members() ?? unreadable(g.pgid))
    }

    // MARK: one pin, under its install lock

    /// `<stem>.parked.d/<attemptId>.json`: attempts whose worker groups are
    /// gone but whose disk-image attach is unresolved (§25.3 item 9). They
    /// keep their record, generation folder, scratch and reservation; a new
    /// attempt may proceed if the reservation check admits it.
    static func parkedDir(_ ref: PackPinRef) -> URL { PackStorePaths.pinFile(ref, "parked.d") }

    static func parked(_ ref: PackPinRef) -> [PackAttemptRecord] {
        PackFS.names(in: parkedDir(ref)).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap {
            try? PackFS.readJSON(PackAttemptRecord.self, parkedDir(ref).appendingPathComponent($0))
        }
    }

    /// Recovery of this pin's dead attempt. Deletes only after every
    /// recorded worker group is confirmed gone and any disk-image attach is
    /// resolved: the attempt's unpublished generation (never one with
    /// `.complete` or `.removing`), its scratch folder (never while mounted),
    /// its reservation, its stale cancel requests, then the record itself.
    /// An attempt whose groups are gone but whose attach is unresolved is
    /// parked (kept whole) and recovery reports it without blocking a new
    /// attempt. Leftover scratch folders and reservations of this pin that
    /// no record names are removed too.
    static func recover(_ lock: PackInstallLock) -> PackRecoveryOutcome {
        let ref = lock.ref
        do { try lock.require(ref) } catch { return PackRecoveryOutcome(kind: .failed("\(error)")) }
        var parkedReasons: [String] = []
        for p in parked(ref) {
            if let why = settleParked(lock, p) { parkedReasons.append(why) }
        }
        let attempt: PackAttemptRecord?
        do { attempt = try PackStore.attempt(ref) } catch {
            return PackRecoveryOutcome(kind: .failed("the attempt record is unreadable: \(error)"))
        }
        guard let a = attempt else {
            PackCancel.clearStale(lock, keepAttempt: nil)
            sweepLeftovers(lock, keep: Set(parked(ref).map(\.attemptId)))
            return PackRecoveryOutcome(kind: .clean, parkedUnresolved: parkedReasons)
        }
        var killed: [Int32] = []
        var unresolved: [PackProcessInfo] = []
        var anyUnresolved = false
        for g in a.workerGroups {
            switch settle(g, recordedBoot: a.bootId) {
            case .gone: break
            case .killed: killed.append(g.pgid)
            case .unresolved(let s): anyUnresolved = true; unresolved += s
            }
        }
        if anyUnresolved {
            return PackRecoveryOutcome(kind: .survivors(unresolved), discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons)
        }
        let tmp = scratchDir(ref, attemptId: a.attemptId)
        if let why = resolveDiskImage(tmp) {
            // Park it: everything stays, the pin may try again.
            do {
                try PackFS.ensureDir(parkedDir(ref))
                try PackFS.writeJSON(a, parkedDir(ref).appendingPathComponent("\(a.attemptId).json"))
                PackCancel.clearStale(lock, keepAttempt: nil)
                try PackFS.unlinkFile(PackStorePaths.pinFile(ref, "attempt.json"))
            } catch {
                return PackRecoveryOutcome(kind: .attachUnresolved(why), discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons)
            }
            return PackRecoveryOutcome(kind: .clean, discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons + [why])
        }
        do {
            // A generation that was published (crash after `.complete`) or is
            // being removed is never discarded; only the record is ended.
            let discarded = try discard(lock, a)
            PackSeams.crash("recovery-after-discard")
            try removeScratch(tmp)
            try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, "progress"))
            try PackStore.releaseReservation(lock, attemptId: a.attemptId)
            PackCancel.clearStale(lock, keepAttempt: nil)
            try PackStore.clearAttempt(lock)
            sweepLeftovers(lock, keep: Set(parked(ref).map(\.attemptId)))
            return PackRecoveryOutcome(kind: .clean, discardedGeneration: discarded, killedGroups: killed, parkedUnresolved: parkedReasons)
        } catch {
            return PackRecoveryOutcome(kind: .failed("\(error)"), discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons)
        }
    }

    /// The generation `record` names, only when it has neither `.complete`
    /// nor `.removing` (the §4.1 recovery deletion).
    static func discard(_ lock: PackInstallLock, _ record: PackAttemptRecord) throws -> Int? {
        try lock.require(lock.ref)
        let base = PackStorePaths.genDir(lock.ref, record.generation).path
        guard RuntimeFS.kind(base + ".complete") == .absent, RuntimeFS.kind(base + ".removing") == .absent else { return nil }
        guard RuntimeFS.kind(base) != .absent else { return nil }
        try PackFS.removeTree(URL(fileURLWithPath: base, isDirectory: true))
        return record.generation
    }

    /// A parked attempt: nil once it was cleaned (its attach resolved), else
    /// why it stays.
    static func settleParked(_ lock: PackInstallLock, _ p: PackAttemptRecord) -> String? {
        let tmp = scratchDir(lock.ref, attemptId: p.attemptId)
        if let why = resolveDiskImage(tmp) { return why }
        do {
            _ = try discard(lock, p)
            try removeScratch(tmp)
            try PackStore.releaseReservation(lock, attemptId: p.attemptId)
            try PackFS.unlinkFile(parkedDir(lock.ref).appendingPathComponent("\(p.attemptId).json"))
            return nil
        } catch { return "\(error)" }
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
            _ = dev   // ownership is re-established from a fresh listing before each detach
            guard PackDiskImage.detachAndConfirm(state: state, runner: nil, cwd: tmp.path) else {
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
    static func sweepLeftovers(_ lock: PackInstallLock, keep: Set<String>) {
        let ref = lock.ref
        for name in PackFS.names(in: PackStorePaths.tmpDir) where name.hasPrefix(ref.pin32 + "-") {
            let id = String(name.dropFirst(ref.pin32.count + 1))
            if keep.contains(id) { continue }
            let tmp = PackStorePaths.tmpDir.appendingPathComponent(name, isDirectory: true)
            if resolveDiskImage(tmp) == nil { try? removeScratch(tmp) }
        }
        for r in PackStore.reservations() where r.name.hasPrefix(ref.pin32 + "-") {
            let id = String(r.name.dropFirst(ref.pin32.count + 1).dropLast(".json".count))
            if keep.contains(id) { continue }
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
