import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Run folders of conversions and raw launches (plan §32.5, §32.6)
//
// `$TMPDIR/briglia-office-<uid>/<pid>-<start>-<uuid>/` (0700): `in/`,
// `profile/`, `out/`, the engine's stdout/stderr and `engine.json`. The
// folder name carries its owner (this process and its start time), so there
// is no moment where a live run is unidentified; `engine.json` is written
// before the engine runs a single instruction. A folder is removed by its
// owner at the end, or by a later run only when the owner is gone AND the
// recorded engine group is proven gone. Recovery never signals anything.

struct OfficeRunFolder {
    let dir: URL
    var inDir: URL { dir.appendingPathComponent("in", isDirectory: true) }
    var profile: URL { dir.appendingPathComponent("profile", isDirectory: true) }
    var out: URL { dir.appendingPathComponent("out", isDirectory: true) }
    var engineRecord: URL { dir.appendingPathComponent("engine.json") }

    struct Failure: Error, CustomStringConvertible { var description: String }

    /// Overridable base (selftests).
    nonisolated(unsafe) static var baseOverride: URL?
    static var base: URL {
        baseOverride ?? FileManager.default.temporaryDirectory.appendingPathComponent("briglia-office-\(getuid())", isDirectory: true)
    }

    /// The base folder must be ours: a real folder, owned by this user, 0700.
    static func ensureBase() throws -> URL {
        let b = base
        if RuntimeFS.kind(b.path) == .absent {
            if mkdir(b.path, 0o700) != 0 && errno != EEXIST { throw Failure(description: "cannot create \(b.path): \(String(cString: strerror(errno)))") }
        }
        var st = stat()
        guard lstat(b.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            throw Failure(description: "\(b.path) is not a folder owned by this user")
        }
        if st.st_mode & 0o077 != 0 { _ = chmod(b.path, 0o700) }
        return b
    }

    static func ownerName(pid: Int32 = getpid(), start: UInt64? = RuntimeProcessIdentity.startTime(pid: getpid())) -> String {
        "\(pid)-\(start ?? 0)-\(UUID().uuidString.lowercased())"
    }

    /// Sweeps stale folders, then creates this run's folder.
    static func create() throws -> OfficeRunFolder {
        let b = try ensureBase()
        _ = sweep()
        let dir = b.appendingPathComponent(ownerName(), isDirectory: true)
        guard mkdir(dir.path, 0o700) == 0 else { throw Failure(description: "cannot create the run folder: \(String(cString: strerror(errno)))") }
        let r = OfficeRunFolder(dir: dir)
        for d in [r.inDir, r.profile, r.out] where mkdir(d.path, 0o700) != 0 {
            throw Failure(description: "cannot create \(d.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        return r
    }

    /// Durable: temp file, fsync, rename, directory fsync.
    func recordEngine(_ id: OfficeChildIdentity) -> Bool {
        guard let data = try? JSONEncoder().encode(id) else { return false }
        do { _ = try PrivateStorage.writeAtomically(data, to: engineRecord, mode: 0o600) } catch { return false }
        return true
    }

    /// The owner's own clean-up. `engineProvenGone`: the run proved the
    /// engine's group gone while it still owned the group number; otherwise a
    /// recorded engine keeps the folder unless its group is proven gone now
    /// (§32.5: never delete what a live engine uses).
    func remove(engineProvenGone: Bool = false) {
        if !engineProvenGone, RuntimeFS.kind(engineRecord.path) != .absent {
            guard let d = FileManager.default.contents(atPath: engineRecord.path),
                  let e = try? JSONDecoder().decode(OfficeChildIdentity.self, from: d) else { return }
            guard case .gone = PackProcessTable.proveGone(e.pgid) else { return }
        }
        try? PackFS.removeTree(dir, contained: false)
    }

    // MARK: stale folders

    struct Owner: Equatable { var pid: Int32; var start: UInt64 }

    static func parseOwner(_ name: String) -> Owner? {
        let parts = name.split(separator: "-", maxSplits: 2)
        guard parts.count == 3, let pid = Int32(parts[0]), pid > 0, let start = UInt64(parts[1]) else { return nil }
        return Owner(pid: pid, start: start)
    }

    /// Gone only when proven: no such process (ESRCH) or a different start
    /// time for that pid. A denied probe (EPERM) or an unreadable start
    /// time is not proof (Codex implementation review r4; the same rule as
    /// RuntimeProcessIdentity.ownerGone).
    static func ownerAlive(_ o: Owner) -> Bool {
        ownerAlive(o, probe: { kill($0, 0) == 0 ? 0 : errno }, startTime: { RuntimeProcessIdentity.startTime(pid: $0) })
    }

    static func ownerAlive(_ o: Owner, probe: (Int32) -> Int32, startTime: (Int32) -> UInt64?) -> Bool {
        if probe(o.pid) == ESRCH { return false }
        // A folder named without a start time (the lookup failed when it was
        // made) cannot be told from a reused pid: while the pid exists, its
        // owner counts as alive (Codex implementation review r3).
        if o.start == 0 { return true }
        guard let live = startTime(o.pid) else { return true }
        return live == o.start
    }

    enum Verdict: Equatable { case keepOwnerAlive, keepEngineAlive, keepUnknown, remove }

    /// What a later run may do with `dir` (pure apart from the process checks
    /// it is given).
    static func verdict(name: String, engine: OfficeChildIdentity?, engineRecordUnreadable: Bool,
                        ownerAlive: (Owner) -> Bool, groupGone: (Int32) -> Bool?) -> Verdict {
        verdict(name: name, readEngine: { (engine, engineRecordUnreadable) }, ownerAlive: ownerAlive, groupGone: groupGone)
    }

    /// The engine record is read only after the owner is known to be gone:
    /// an owner that records its engine and dies between an earlier read and
    /// the liveness check would otherwise lose a live engine's folder
    /// (Codex implementation review r1, P1).
    static func verdict(name: String, readEngine: () -> (OfficeChildIdentity?, Bool),
                        ownerAlive: (Owner) -> Bool, groupGone: (Int32) -> Bool?) -> Verdict {
        guard let owner = parseOwner(name) else { return .keepUnknown }
        if ownerAlive(owner) { return .keepOwnerAlive }
        let (engine, engineRecordUnreadable) = readEngine()
        if engineRecordUnreadable { return .keepUnknown }
        guard let engine else { return .remove }        // the owner died before the engine was recorded
        switch groupGone(engine.pgid) {
        case true?: return .remove
        case false?: return .keepEngineAlive
        case nil: return .keepUnknown
        }
    }

    /// (engine, unreadable) from a run folder's `engine.json`.
    /// Only a record proven absent (ENOENT) counts as none; any other
    /// lookup failure (a folder without search permission, an I/O error) is
    /// unreadable, so the folder is kept (Codex implementation review r2).
    static func readEngineRecord(_ rec: URL) -> (OfficeChildIdentity?, Bool) {
        var st = stat()
        if lstat(rec.path, &st) != 0 { return (nil, errno != ENOENT) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return (nil, true) }
        if let d = FileManager.default.contents(atPath: rec.path), let e = try? JSONDecoder().decode(OfficeChildIdentity.self, from: d) {
            return (e, false)
        }
        return (nil, true)
    }

    /// Removes the stale folders it may; returns (removed, kept).
    @discardableResult
    static func sweep(isOwnerAlive: (Owner) -> Bool = OfficeRunFolder.ownerAlive) -> (removed: Int, kept: Int) {
        var removed = 0, kept = 0
        let b = base
        for name in PackFS.namesAnywhere(b) where !name.hasPrefix(".") {
            let dir = b.appendingPathComponent(name, isDirectory: true)
            guard RuntimeFS.kind(dir.path) == .directory else { continue }
            let rec = dir.appendingPathComponent("engine.json")
            let v = verdict(name: name, readEngine: { readEngineRecord(rec) }, ownerAlive: isOwnerAlive, groupGone: { pgid in
                switch PackProcessTable.proveGone(pgid) {
                case .gone: return true
                case .live: return false
                case .unknown: return nil
                }
            })
            if v == .remove, (try? PackFS.removeTree(dir, contained: false)) != nil, RuntimeFS.kind(dir.path) == .absent {
                removed += 1
            } else {
                kept += 1
            }
        }
        return (removed, kept)
    }
}
