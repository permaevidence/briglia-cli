import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Store primitives the installer (M1b) builds on (§4.1, §4.2, §7.3)
//
// Every function that changes a pin's generations takes that pin's install
// lock token. M1a provides the layout-level rules; M1b adds the supervisor,
// worker groups, downloads, extraction and the cancel handshake on top.

struct PackProcessRef: Codable, Equatable, Sendable {
    var pid: Int32
    var start: UInt64?
    static var current: PackProcessRef {
        PackProcessRef(pid: getpid(), start: RuntimeProcessIdentity.startTime(pid: getpid()))
    }
    /// Alive with the same start time. Unknown start counts as alive.
    var isAlive: Bool {
        if kill(pid, 0) != 0 && errno == ESRCH { return false }
        if let start, let live = RuntimeProcessIdentity.startTime(pid: pid), live != start { return false }
        return true
    }
}

/// `<pin>.attempt.json` (§4.1). M1a records the attempt identity and the
/// generation it builds; M1b appends worker groups before each worker runs.
struct PackAttemptRecord: Codable, Equatable, Sendable {
    struct WorkerGroup: Codable, Equatable, Sendable {
        var pgid: Int32
        var leaderPid: Int32
        var leaderStart: UInt64?
        var step: String
    }
    var attemptId: String
    var bootId: String?
    var coordinator: PackProcessRef
    var supervisor: PackProcessRef?
    var generation: Int
    var workerGroups: [WorkerGroup] = []
    var startedAt: Date
}

/// `<pin>.generation`: the durable high-water mark (monotonic, never deleted).
struct PackHighWater: Codable, Equatable, Sendable { var highWater: Int }

/// `<pin>.refused` (§7.3): the second hash mismatch.
struct PackRefusal: Codable, Equatable, Sendable {
    var pinDigest: String
    var actualSha256: [String]
    var urls: [String]
    var at: Date
}

extension PackStore {
    static func attempt(_ ref: PackPinRef) throws -> PackAttemptRecord? {
        try PackFS.readJSON(PackAttemptRecord.self, PackStorePaths.pinFile(ref, "attempt.json"))
    }

    /// The durable high-water mark. A malformed file is an error, never 0;
    /// an absent file falls back to the highest generation number seen on
    /// disk, so a lost mark can never cause reuse.
    static func highWater(_ ref: PackPinRef) throws -> Int {
        let seen = generations(of: ref).map(\.generation).max() ?? 0
        guard let hw = try PackFS.readJSON(PackHighWater.self, PackStorePaths.pinFile(ref, "generation")) else { return seen }
        guard hw.highWater >= 0 else { throw PackStoreError("\(ref.stem).generation is invalid") }
        return max(hw.highWater, seen)
    }

    /// A previous attempt whose generation folder exists without `.complete`
    /// or `.removing` has not been recovered: allocation refuses to overwrite
    /// its record (recovery, M1b, runs first under the same lock).
    static func unrecoveredAttempt(_ ref: PackPinRef) throws -> PackAttemptRecord? {
        guard let a = try attempt(ref) else { return nil }
        guard let g = generations(of: ref).first(where: { $0.generation == a.generation }) else { return nil }
        return (g.dir != .absent && !g.hasComplete && !g.removing) ? a : nil
    }

    /// Generation allocation (§4.1, r3-5): under the install lock,
    /// N = high-water + 1, written and fsynced, then recorded in
    /// `.attempt.json`, and only then the folder is created. A generation
    /// path is never reused.
    static func allocateGeneration(_ lock: PackInstallLock, attemptId: String,
                                   supervisor: PackProcessRef? = nil) throws -> (generation: Int, dir: URL) {
        let ref = lock.ref
        try lock.require(ref)
        if let stale = try unrecoveredAttempt(ref) {
            throw PackStoreError("install attempt \(stale.attemptId) left generation g\(stale.generation) unfinished; it must be recovered first")
        }
        let n = try highWater(ref) + 1
        try PackFS.writeJSON(PackHighWater(highWater: n), PackStorePaths.pinFile(ref, "generation"))
        PackSeams.crash("after-high-water")
        let rec = PackAttemptRecord(attemptId: attemptId, bootId: RuntimeProcessIdentity.bootId(),
                                    coordinator: .current, supervisor: supervisor, generation: n, startedAt: Date())
        try PackFS.writeJSON(rec, PackStorePaths.pinFile(ref, "attempt.json"))
        PackSeams.crash("after-attempt-record")
        let dir = PackStorePaths.genDir(ref, n)
        guard RuntimeFS.kind(dir.path) == .absent else {
            throw PackStoreError("\(dir.lastPathComponent) already exists: a generation path is never reused")
        }
        try PackFS.ensureDir(dir)
        return (n, dir)
    }

    /// Publication: the payload is made read-only, its `.use` admission file
    /// is created, and `.complete` is written LAST, outside the payload
    /// (temp, fsync, rename, directory fsync). M1b wraps this in the cancel
    /// handshake (`cancel.lock`, §6.4).
    static func publish(_ lock: PackInstallLock, marker: PackCompleteMarker) throws {
        let ref = lock.ref
        try lock.require(ref)
        guard marker.pack == ref.pack, marker.version == ref.version, marker.pinDigest == ref.digest else {
            throw PackStoreError("the marker does not describe \(ref.pack)/\(ref.stem)")
        }
        let n = marker.generation
        let dir = PackStorePaths.genDir(ref, n)
        guard RuntimeFS.kind(dir.path) == .directory else { throw PackStoreError("\(dir.lastPathComponent) is not a directory") }
        guard try attempt(ref)?.generation == n else { throw PackStoreError("g\(n) is not the generation this attempt is building") }
        let base = dir.path
        guard RuntimeFS.kind(base + ".complete") == .absent, RuntimeFS.kind(base + ".removing") == .absent else {
            throw PackStoreError("g\(n) is already published or being removed")
        }
        try PackFS.makeReadOnly(dir)
        let use = URL(fileURLWithPath: base + ".use")
        if RuntimeFS.kind(use.path) == .absent { try PackFS.write(Data(), to: use) }
        PackSeams.crash("before-complete")
        try PackFS.writeJSON(marker, URL(fileURLWithPath: base + ".complete"))
    }

    /// A repair published g<replacedBy>; the old generation stays on disk,
    /// never moved, marked retired until someone removes it (§7.2 `fix`).
    static func retire(_ lock: PackInstallLock, generation n: Int, replacedBy: Int) throws {
        let ref = lock.ref
        try lock.require(ref)
        guard replacedBy > n, highestSelectable(ref) == replacedBy else {
            throw PackStoreError("g\(n) can be retired only after g\(replacedBy) is published")
        }
        try PackFS.writeJSON(PackRetiredMarker(replacedBy: replacedBy, at: Date()), PackStorePaths.genSidecar(ref, n, "retired"))
    }

    /// Installer recovery's only deletion (§4.1): the single generation that
    /// this pin's own `.attempt.json` names as being built, and only when it
    /// has neither `.complete` nor `.removing`. Any other markerless folder
    /// is left alone (status reports it as unknown). M1b calls this only
    /// after every recorded worker group is confirmed gone.
    @discardableResult
    static func discardAttemptGeneration(_ lock: PackInstallLock) throws -> Int? {
        let ref = lock.ref
        try lock.require(ref)
        guard let a = try attempt(ref) else { return nil }
        let base = PackStorePaths.genDir(ref, a.generation).path
        guard RuntimeFS.kind(base + ".complete") == .absent, RuntimeFS.kind(base + ".removing") == .absent else {
            throw PackStoreError("g\(a.generation) has a .complete or .removing marker: recovery never deletes it")
        }
        guard RuntimeFS.kind(base) != .absent else { return nil }
        try PackFS.removeTree(URL(fileURLWithPath: base, isDirectory: true))
        return a.generation
    }

    /// Ends an attempt record whose generation is published or discarded.
    static func clearAttempt(_ lock: PackInstallLock) throws {
        let ref = lock.ref
        try lock.require(ref)
        if let stale = try unrecoveredAttempt(ref) {
            throw PackStoreError("attempt \(stale.attemptId) still names unfinished g\(stale.generation)")
        }
        try PackFS.unlinkFile(PackStorePaths.pinFile(ref, "attempt.json"))
    }

    // MARK: Refusal (§7.3)

    static func recordRefusal(_ lock: PackInstallLock, actualSha256: [String], urls: [String]) throws {
        let ref = lock.ref
        try lock.require(ref)
        try PackFS.writeJSON(PackRefusal(pinDigest: ref.digest, actualSha256: actualSha256, urls: urls, at: Date()),
                             PackStorePaths.pinFile(ref, "refused"))
    }

    /// Only `briglia-toolchain retry <pack>` (M1c) calls this; `fix` never
    /// clears a refusal.
    static func clearRefusalForRetry(_ lock: PackInstallLock) throws {
        let ref = lock.ref
        try lock.require(ref)
        try PackFS.unlinkFile(PackStorePaths.pinFile(ref, "refused"))
    }

    /// The single install function (M1b) calls this right after taking the
    /// lock: a refused pin is never installed.
    static func refusalUnderLock(_ lock: PackInstallLock) throws -> PackRefusal? {
        try lock.require(lock.ref)
        let url = PackStorePaths.pinFile(lock.ref, "refused")
        guard RuntimeFS.kind(url.path) != .absent else { return nil }
        // Present but unreadable still refuses (fail closed).
        return (try? PackFS.readJSON(PackRefusal.self, url)) ?? PackRefusal(pinDigest: lock.ref.digest, actualSha256: [], urls: [], at: Date())
    }
}
