import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - pinned/, derived/, reservations/ (§4.1, §4.2, §10)

/// `pinned/<pid>-<start>.json`: what one running Briglia process currently
/// SELECTS, per pack (fallbacks included). Rewritten atomically whenever its
/// selection changes. Used only for status and the "old" classification.
struct PackPinnedRecord: Codable, Equatable, Sendable {
    var pid: Int32
    var start: UInt64?
    var bootId: String?
    var pinTableDigest: String
    var binary: String?
    var selections: [String: PackGenRef]
    var updatedAt: Date

    /// Positively alive: same boot, the pid exists, same start time.
    var isLive: Bool {
        if let b = bootId, let now = RuntimeProcessIdentity.bootId(), b != now { return false }
        return PackProcessRef(pid: pid, start: start).isAlive
    }
}

/// `derived/<sha256(path)>.json`: a venv made with `briglia-python -m venv`
/// (written by M2's wrapper) and the python generation it is based on.
struct PackDerivedRecord: Codable, Equatable, Sendable {
    var path: String
    /// The generation the latest `-m venv` for this path ran with.
    var base: PackGenRef
    var createdAt: Date
    /// Bases of earlier `-m venv` runs for the same path (M2 round 1, R2):
    /// an invocation that failed leaves the folder on its old base, so the
    /// old base stays protected unless the folder says otherwise.
    var previous: [PackGenRef] = []

    init(path: String, base: PackGenRef, createdAt: Date, previous: [PackGenRef] = []) {
        self.path = path; self.base = base; self.createdAt = createdAt; self.previous = previous
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        base = try c.decode(PackGenRef.self, forKey: .base)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        previous = try c.decodeIfPresent([PackGenRef].self, forKey: .previous) ?? []
    }

    var allBases: [PackGenRef] { [base] + previous.filter { $0 != base } }
}

/// `reservations/<pin32>-<attempt>.json` (§10).
struct PackReservation: Codable, Equatable, Sendable {
    var pack: String
    /// The pin's version (stem = `<version>-<pin32>`), so another installer
    /// can find the pin's lock and recover a dead owner's reservation.
    var version: String?
    var pinDigest: String
    var attemptId: String
    var peakBytes: Int64
    var pid: Int32
    var start: UInt64?
    var bootId: String?
    var createdAt: Date
}

extension PackStore {
    // MARK: pinned/

    static func ownPinnedURL() -> URL {
        let me = PackProcessRef.current
        return PackStorePaths.pinnedDir.appendingPathComponent("\(me.pid)-\(me.start ?? 0).json")
    }

    /// Called by the running assistant (M1c) whenever its selection changes.
    static func writePinnedRecord(table: PackPinTable, selections: [String: Selection]) throws {
        let me = PackProcessRef.current
        let rec = PackPinnedRecord(pid: me.pid, start: me.start, bootId: RuntimeProcessIdentity.bootId(),
                                   pinTableDigest: table.digest, binary: Bundle.main.executableURL?.path,
                                   selections: selections.mapValues(\.gen), updatedAt: Date())
        try PackFS.writeJSON(rec, ownPinnedURL())
    }

    static func removeOwnPinnedRecord() { try? PackFS.unlinkFile(ownPinnedURL()) }

    /// Every readable record, with liveness. A record of a process that is
    /// positively gone is metadata about nothing and may be dropped by
    /// `status` (`pruneDead`); generations are never touched.
    static func pinnedRecords(pruneDead: Bool = false) -> [PackPinnedRecord] {
        var out: [PackPinnedRecord] = []
        for name in PackFS.names(in: PackStorePaths.pinnedDir) where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let url = PackStorePaths.pinnedDir.appendingPathComponent(name)
            guard let rec = try? PackFS.readJSON(PackPinnedRecord.self, url) else { continue }
            if rec.isLive { out.append(rec) } else if pruneDead { try? PackFS.unlinkFile(url) }
        }
        return out
    }

    // MARK: derived/

    static func recordDerivedEnvironment(path rawPath: String, base: PackGenRef) throws {
        guard rawPath.hasPrefix("/") else { throw PackStoreError("a derived environment path must be absolute") }
        let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = PackStorePaths.derivedDir.appendingPathComponent("\(key).json")
        // An earlier record for this path keeps its bases (never narrowed here).
        var previous: [PackGenRef] = []
        if RuntimeFS.kind(url.path) != .absent {
            guard let old = try? PackFS.readJSON(PackDerivedRecord.self, url) else {
                throw PackStoreError("the existing record for \(path) cannot be read; it is left as it is")
            }
            previous = old.allBases.filter { $0 != base }
        }
        try PackFS.writeJSON(PackDerivedRecord(path: path, base: base, createdAt: Date(), previous: previous), url)
    }

    /// Drops the record of an environment Briglia itself deleted (the
    /// user's Python environment, M2b). Nothing else calls this.
    static func forgetDerivedEnvironment(path rawPath: String) {
        let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        try? PackFS.unlinkFile(PackStorePaths.derivedDir.appendingPathComponent("\(key).json"))
    }

    /// The generations a recorded venv may run on: the one its own
    /// `pyvenv.cfg` names (`home = <generation>/python/bin`) when it can be
    /// read and names a listed python generation; otherwise every base the
    /// record holds.
    static func venvBases(_ r: PackDerivedRecord) -> [PackGenRef] {
        // A rebase is established only when the configuration and every
        // interpreter link agree on one generation (M2 round 2: CPython
        // rewrites pyvenv.cfg but keeps an existing interpreter symlink).
        // Anything less keeps every generation any evidence names.
        let cfg = venvHome(r.path).flatMap(generationContaining)
        var links: [PackGenRef] = []
        // Evidence that cannot be inspected is unknown, never "no link"
        // (M2 round 3): only a folder that is positively absent has none.
        var linkUnknown = false
        let bin = r.path + "/bin"
        var bst = stat()
        var names: [String] = []
        if lstat(bin, &bst) != 0 {
            if errno != ENOENT && errno != ENOTDIR { linkUnknown = true }
        } else if (bst.st_mode & S_IFMT) != S_IFDIR {
            linkUnknown = true
        } else if let n = try? FileManager.default.contentsOfDirectory(atPath: bin) {
            names = n
        } else {
            linkUnknown = true
        }
        for name in names where name.hasPrefix("python") {
            let p = bin + "/" + name
            var st = stat()
            guard lstat(p, &st) == 0 else { linkUnknown = true; continue }
            guard (st.st_mode & S_IFMT) == S_IFLNK else { continue }      // a copy runs from home (cfg)
            if let g = generationContaining(p) { links.append(g) } else if realPath(p) == nil { linkUnknown = true }
        }
        let evidence = Set((cfg.map { [$0] } ?? []) + links)
        if let cfg, !linkUnknown, evidence == [cfg] { return [cfg] }
        var out = r.allBases
        for g in evidence.sorted(by: { $0.generation < $1.generation }) where !out.contains(g) { out.append(g) }
        return out
    }

    static func venvHome(_ venv: String) -> String? {
        guard let data = FileManager.default.contents(atPath: venv + "/pyvenv.cfg"), data.count < 64 * 1024 else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "home" else { continue }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// The listed python generation whose folder contains `path` (real paths).
    static func generationContaining(_ path: String) -> PackGenRef? {
        guard let real = realPath(path) else { return nil }
        for g in generations(PythonPack.id) {
            guard let ref = g.genRef, let dir = realPath(PackStorePaths.genDir(ref.pin, ref.generation).path) else { continue }
            if real == dir || real.hasPrefix(dir + "/") { return ref }
        }
        return nil
    }

    /// Records whose venv is not positively gone: only ENOENT/ENOTDIR on the
    /// recorded path drops the protection; a link, a file, or a path that
    /// cannot be inspected keeps it.
    /// Record files that cannot be read: their base is unknown, so the
    /// classification keeps every python generation while one exists.
    static func unreadableDerivedRecords() -> [String] {
        PackFS.names(in: PackStorePaths.derivedDir).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.filter {
            (try? PackFS.readJSON(PackDerivedRecord.self, PackStorePaths.derivedDir.appendingPathComponent($0))) == nil
        }
    }

    static func derivedRecords() -> [PackDerivedRecord] {
        PackFS.names(in: PackStorePaths.derivedDir).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap {
            guard let r = try? PackFS.readJSON(PackDerivedRecord.self, PackStorePaths.derivedDir.appendingPathComponent($0)) else { return nil }
            var st = stat()
            if lstat(r.path, &st) != 0 && (errno == ENOENT || errno == ENOTDIR) { return nil }
            return r
        }
    }

    // MARK: reservations/ and the disk check (§10)

    static let diskMargin: Int64 = 500 * 1_000_000

    static func reservationURL(_ ref: PackPinRef, attemptId: String) -> URL {
        PackStorePaths.reservationsDir.appendingPathComponent("\(ref.pin32)-\(attemptId).json")
    }

    /// Every reservation file, readable or not (an unreadable one blocks new
    /// reservations: its amount cannot be established, and its workers may
    /// still be writing).
    static func reservations() -> [(name: String, record: PackReservation?)] {
        PackFS.names(in: PackStorePaths.reservationsDir).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map {
            (name: $0, record: try? PackFS.readJSON(PackReservation.self, PackStorePaths.reservationsDir.appendingPathComponent($0)))
        }
    }

    enum ReservationOutcome { case admitted(URL), diskFull(PackFailureReport), blocked(PackFailureReport), failed(String) }

    /// Admits an install only if `free − Σ reservations ≥ peakBytes + 500 MB`.
    /// Every reservation on disk counts until its supervisor releases it or
    /// recovery removes it under that pin's lock (it may belong to workers
    /// that still write).
    static func reserve(_ lock: PackInstallLock, attemptId: String, peakBytes: Int64) -> ReservationOutcome {
        let ref = lock.ref
        do { try lock.require(ref); try PackFS.ensureDir(PackStorePaths.reservationsDir) } catch { return .failed("\(error)") }
        let guardLock: PackFlock
        switch PackFlock.take(PackStorePaths.reservationsLock, mode: .exclusive, create: true, timeout: 10) {
        case .locked(let f): guardLock = f
        case .busy: return .failed("reservations.lock is busy")
        case .absent: return .failed("reservations.lock could not be created")
        case .failed(let why): return .failed(why)
        }
        defer { guardLock.release() }
        guard let free = PackFS.freeBytes() else { return .failed("cannot read the free space of the store's disk") }
        let all = reservations()
        if let bad = all.first(where: { $0.record == nil || $0.record!.peakBytes < 0 }) {
            return .blocked(.make(ref.pack, ref: ref, step: .disk, cause: .store_error,
                                  details: ["reservation": bad.name,
                                            "reason": "an earlier install's disk reservation cannot be read, so the space it holds is unknown; installer recovery for that version clears it"],
                                  next: ["briglia-toolchain status"]))
        }
        let reserved = all.reduce(Int64(0)) { $0 + $1.record!.peakBytes }
        let needed = peakBytes + diskMargin
        guard free - reserved >= needed else {
            let mb = (needed - (free - reserved) + 999_999) / 1_000_000
            return .diskFull(.make(ref.pack, ref: ref, step: .disk, cause: .disk_full,
                                   details: ["free_bytes": "\(free)", "needed_bytes": "\(needed)", "reserved_bytes": "\(reserved)"],
                                   userAction: "Free at least \(mb) MB on this disk, then run `briglia-toolchain retry \(ref.pack)`.",
                                   next: ["briglia-toolchain status"]))
        }
        let me = PackProcessRef.current
        let url = reservationURL(ref, attemptId: attemptId)
        do {
            try PackFS.writeJSON(PackReservation(pack: ref.pack, version: ref.version, pinDigest: ref.digest, attemptId: attemptId, peakBytes: peakBytes,
                                                 pid: me.pid, start: me.start, bootId: RuntimeProcessIdentity.bootId(),
                                                 createdAt: Date()), url)
        } catch { return .failed("\(error)") }
        return .admitted(url)
    }

    /// At commit or failure by the supervisor, or by recovery (M1b) once
    /// every recorded worker group of that attempt is confirmed gone; both
    /// hold the pin's install lock.
    static func releaseReservation(_ lock: PackInstallLock, attemptId: String) throws {
        try lock.require(lock.ref)
        try PackFS.unlinkFile(reservationURL(lock.ref, attemptId: attemptId))
    }
}
