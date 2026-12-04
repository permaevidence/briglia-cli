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
    static func appendWorker(_ lock: PackInstallLock, _ g: PackAttemptRecord.WorkerGroup, record: URL? = nil) throws {
        try lock.require(lock.ref)
        let url = record ?? PackStorePaths.pinFile(lock.ref, "attempt.json")
        guard var a = try PackFS.readJSON(PackAttemptRecord.self, url) else { throw PackStoreError("no attempt record to append a worker to") }
        a.workerGroups.append(g)
        try PackFS.writeJSON(a, url)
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

    /// §4.1 "Recovery of leftover workers": a different boot → gone; proven
    /// extinction (`PackProcessTable.proveGone`) → gone; the recorded leader
    /// alive with its pid AND start time, still leading the group, and no
    /// member older than it → the group is ours: SIGTERM, then a group
    /// SIGKILL, each preceded by a re-check of the leader, then proof of
    /// extinction; anything else → reported, never signalled.
    static func settle(_ g: PackAttemptRecord.WorkerGroup, recordedBoot: String?) -> GroupVerdict {
        if let b = recordedBoot, let now = RuntimeProcessIdentity.bootId(), b != now { return .gone }
        let first: [PackProcessInfo]
        switch PackProcessTable.proveGone(g.pgid) {
        case .gone: return .gone
        case .unknown: return .unresolved(unreadable(g.pgid))
        case .live(let l): first = l
        }
        func leaderAlive() -> Bool {
            guard let s = g.leaderStart, let live = RuntimeProcessIdentity.startTime(pid: g.leaderPid) else { return false }
            return live == s && getpgid(g.leaderPid) == g.pgid
        }
        guard leaderAlive(), let leaderStart = g.leaderStart else { return .unresolved(first) }
        // A member that started before the recorded leader cannot be its
        // descendant: the group is not provably ours.
        if first.contains(where: { $0.pid != g.leaderPid && $0.start < leaderStart }) { return .unresolved(first) }
        var last = first
        for (sig, wait) in [(SIGTERM, PackWorkerRunner.termGrace), (SIGKILL, PackWorkerRunner.confirmWindow)] {
            guard leaderAlive() else {
                // The leader left between signals: no authority for more.
                switch PackProcessTable.proveGone(g.pgid) {
                case .gone: return .killed
                case .unknown: return .unresolved(unreadable(g.pgid))
                case .live(let l): return .unresolved(l)
                }
            }
            killpg(g.pgid, sig)
            let end = Date().addingTimeInterval(wait)
            repeat {
                // After SIGTERM a member may still be forking; only the scans
                // after the group SIGKILL are complete on Linux, so the
                // TERM phase ends early only on an atomic table or ESRCH.
                if sig == SIGKILL || PackProcessTable.snapshotIsAtomic || (killpg(g.pgid, 0) != 0 && errno == ESRCH) {
                    switch PackProcessTable.proveGone(g.pgid, afterGroupKill: sig == SIGKILL) {
                    case .gone: return .killed
                    case .unknown: last = unreadable(g.pgid)
                    case .live(let l): last = l
                    }
                } else if let l = PackProcessTable.liveMembers(of: g.pgid), l.isEmpty { break }
                usleep(100_000)
            } while Date() < end
        }
        return .unresolved(last)
    }

    // MARK: one pin, under its install lock

    /// `<stem>.parked.d/<attemptId>.json`: attempts whose worker groups are
    /// gone but whose disk-image attach is unresolved (§25.3 item 9). They
    /// keep their record, generation folder, scratch and reservation; a new
    /// attempt may proceed if the reservation check admits it.
    static func parkedDir(_ ref: PackPinRef) -> URL { PackStorePaths.pinFile(ref, "parked.d") }

    static func parked(_ ref: PackPinRef) -> [PackAttemptRecord] { parkedListing(ref).records }

    struct ParkedListing {
        var records: [PackAttemptRecord] = []
        /// Attempt ids of parked records that cannot be read: their scratch
        /// and reservation are kept, and recovery refuses to proceed.
        var unreadableIds: [String] = []
        var listingFailed: String?
        var keepIds: Set<String> { Set(records.map(\.attemptId) + unreadableIds) }
    }

    /// The parked records, never silently dropping one (round-2 review, C3).
    static func parkedListing(_ ref: PackPinRef) -> ParkedListing {
        var out = ParkedListing()
        let dir = parkedDir(ref)
        switch RuntimeFS.kind(dir.path) {
        case .absent: return out
        case .directory: break
        default: out.listingFailed = "\(dir.lastPathComponent) is not a folder"; return out
        }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: dir.path) } catch {
            out.listingFailed = "\(dir.lastPathComponent) cannot be listed: \(error.localizedDescription)"; return out
        }
        for n in names.sorted() where !n.hasPrefix(".") {
            guard n.hasSuffix(".json") else { out.unreadableIds.append(n); continue }
            let id = String(n.dropLast(".json".count))
            if let r = try? PackFS.readJSON(PackAttemptRecord.self, dir.appendingPathComponent(n)), r.attemptId == id {
                out.records.append(r)
            } else {
                out.unreadableIds.append(id)
            }
        }
        return out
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
        let listing = parkedListing(ref)
        if let why = listing.listingFailed {
            return PackRecoveryOutcome(kind: .failed("parked attempts cannot be read (\(why)); nothing was cleaned"))
        }
        if !listing.unreadableIds.isEmpty {
            // Their scratch and reservation must stay: refuse rather than
            // clean without knowing what they protect.
            return PackRecoveryOutcome(kind: .failed("unreadable parked attempt record(s) \(listing.unreadableIds.joined(separator: ", ")) in \(parkedDir(ref).path); nothing was cleaned. Check the files, then remove them by hand if their disk images are no longer attached."))
        }
        for p in listing.records {
            if let why = settleParked(lock, p) { parkedReasons.append("\(p.attemptId): \(why)") }
        }
        let attempt: PackAttemptRecord?
        do { attempt = try PackStore.attempt(ref) } catch {
            return PackRecoveryOutcome(kind: .failed("the attempt record is unreadable: \(error)"))
        }
        guard let a = attempt else {
            PackCancel.clearStale(lock, keepAttempt: nil)
            sweepLeftovers(lock, keep: parkedListing(ref).keepIds)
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
        if let why = resolveDiskImage(tmp, lock: lock, record: PackStorePaths.pinFile(ref, "attempt.json")) {
            // Park it: everything stays, the pin may try again.
            do {
                // The CURRENT durable record: recovery's own detach workers
                // were appended to it meanwhile and must stay owned (R3 C4).
                guard let current = try PackStore.attempt(ref), current.attemptId == a.attemptId else {
                    throw PackStoreError("the attempt record changed while it was being parked")
                }
                try PackFS.ensureDir(parkedDir(ref))
                try PackFS.writeJSON(current, parkedDir(ref).appendingPathComponent("\(a.attemptId).json"))
                PackCancel.clearStale(lock, keepAttempt: nil)
                try PackFS.unlinkFile(PackStorePaths.pinFile(ref, "attempt.json"))
            } catch {
                return PackRecoveryOutcome(kind: .attachUnresolved(why), discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons)
            }
            return PackRecoveryOutcome(kind: .clean, discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons + ["\(a.attemptId): \(why)"])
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
            sweepLeftovers(lock, keep: parkedListing(ref).keepIds)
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
        let record = parkedDir(lock.ref).appendingPathComponent("\(p.attemptId).json")
        // Workers recorded on the parked record (recovery's own detach runs)
        // must be proven gone too.
        if let current = try? PackFS.readJSON(PackAttemptRecord.self, record) {
            for g in current.workerGroups {
                if case .unresolved(let l) = settle(g, recordedBoot: current.bootId) {
                    return "a recorded detach is still running (pids \(l.map { "\($0.pid)" }.joined(separator: " ")))"
                }
            }
        }
        if let why = resolveDiskImage(tmp, lock: lock, record: record) { return why }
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
    static func resolveDiskImage(_ tmp: URL, lock: PackInstallLock?, record: URL?) -> String? {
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
            // The detach runs as a recorded worker (ownership kept if it
            // outlives its deadline); without a record nothing is detached.
            guard let lock, let record else { return "a disk image of this scratch folder is attached and no attempt record owns it" }
            let runner = PackWorkerRunner(lock: lock, selfPath: PackInstaller.selfPath, record: record, shouldCancel: { false })
            guard PackDiskImage.detachAndConfirm(state: state, runner: runner, cwd: tmp.path) else {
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
            // Without a record nothing is detached here: a scratch folder with
            // any disk-image state or mount stays.
            guard RuntimeFS.kind(PackDiskImage.stateURL(tmp).path) == .absent else { continue }
            try? removeScratch(tmp)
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
