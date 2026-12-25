import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `configRoot/settings-pending.json` (KEYLESS_WEB_AND_LIVE_MENU plan B.5):
/// the staged changes (one slot per category, `ai` and `email`), the
/// attempt journal of every commit with a durable auth effect, every scope
/// transition and every pending apply, and the last 20 results. 0600,
/// private atomic write + fsync, serialized by `settings-pending.lock`.
/// Secret-bearing by design (D18): a staged change holds its complete
/// prepared change. Written only by the settings owner.
///
/// Lock order: … → `secrets.lock` → `settings-pending.lock`. A section of
/// this store never writes the secret store.
enum SettingsPendingStore {
    static let fileName = "settings-pending.json"
    static var url: URL { StoragePaths.configRoot.appendingPathComponent(fileName) }
    static var lockURL: URL { StoragePaths.configRoot.appendingPathComponent("settings-pending.lock") }
    /// Results kept (any origin). 20 until 0.2.78; raised so a caller's
    /// request id stays findable longer (Mac app plan H11).
    static let maxResults = 64

    struct Staged: Codable {
        var ticket: String
        var change: PreparedChange
        var stagedAt: Date
        /// At the last try another assistant had its settings in hand. For
        /// /status and the menu only.
        var heldUp: Bool?
    }

    struct Active: Codable {
        var ticket: String
        var attempt: String
        var change: PreparedChange
        /// "claimed" (no durable effect yet) or "persisted" (after 8.4).
        var state: String
        var claimedAt: Date
    }

    struct Slot: Codable {
        var staged: Staged?
        var active: Active?
        var isEmpty: Bool { staged == nil && active == nil }
    }

    /// What a ChatGPT auth store looked like (old) or will look like
    /// (projected) for one attempt (plan B.4a 8.1).
    struct AuthEvidence: Codable, Equatable {
        var absent: Bool
        var generation: String?
        var pending: String?
        var pendingOwner: String?
        var hasCredential: Bool

        init(_ state: SubscriptionAuthState?) {
            absent = state == nil
            generation = state?.generation
            pending = state?.pendingLogin
            pendingOwner = state?.pendingLoginBy
            hasCredential = state?.credential != nil
        }

        func matches(_ state: SubscriptionAuthState?) -> Bool { self == AuthEvidence(state) }
    }

    struct Attempt: Codable {
        var attempt: String
        /// "commit", "pending-apply" or "scope".
        var operation: String
        var category: String
        var ticket: String?
        var clientRequestId: String
        var label: String
        /// An auth-store mutation is part of this attempt.
        var authEffect: Bool
        var authKind: String?
        var storePath: String?
        var oldEvidence: AuthEvidence?
        var projectedEvidence: AuthEvidence?
        var secretsKeys: [String]
        /// "intent", then "secrets-done" — scope: "retire-failed-before-replace",
        /// "retired-unconfirmed", "own-retired", "done".
        var steps: [String]
        /// Scope transitions: "own->shared" / "shared->own"; "own" / "none".
        var direction: String?
        var retirement: String?
        var startedAt: Date
        /// Route-qualified SIWC effects of this attempt (SIWC plan §3.9
        /// "Recovery evidence"): per record or pointer, non-secret.
        var siwcEffects: [SIWCJournalEffect]? = nil
        var phonePicker: PhonePickerBinding?
    }

    struct Result: Codable, Equatable {
        var ticket: String?
        var clientRequestId: String?
        var category: String
        var label: String
        /// applied | persisted | dropped | failed | partial | uncertain | cancelled
        var state: String
        var message: String?
        var at: Date
    }

    /// A change that carried the caller's own request id
    /// (`SettingsCallerRequests`): its digest, and its outcome once known.
    /// Known gap: the phone link's own receipt keeps a message's number, not
    /// which choice it was. After a restart between a choice and its answer
    /// the phone hears "uncertain" and fetches the current choices instead.
    struct CallerRecord: Codable, Equatable {
        var id: String
        var digest: String
        /// Only time-limited selector admissions need protection past the
        /// ordinary replay window while the ID is still admissible.
        var timedSelector: Bool?
        var phonePicker: PhonePickerBinding?
        var pickerAttempt: String?
        /// "in_flight", then applied | pending | busy | refused | partial | uncertain.
        var state: String
        var code: String?
        var message: String?
        var ticket: String?
        var at: Date
    }

    struct Document: Codable {
        var version = 1
        var slots: [String: Slot] = [:]
        var attempts: [String: Attempt] = [:]
        var lastResults: [Result] = []
        /// The last `SettingsCallerRequests.maxRecords` caller ids (0.2.78;
        /// absent in older files, and dropped if an older version rewrites
        /// the file).
        var callerRequests: [CallerRecord]?
        // Only a validated selection can become the shared picker status.
        // Rejected input and caller identities never enter this projection.
        var picker: PickerReceipt?

        var isEmpty: Bool {
            picker == nil && slots.values.allSatisfy(\.isEmpty) && attempts.isEmpty && lastResults.isEmpty && (callerRequests ?? []).isEmpty
        }

        mutating func appendResult(_ result: Result, pickerCode: String? = nil, confirmedAttempt: String? = nil) {
            var r = result
            if let id = r.clientRequestId, PickerIntent.isReceipt(id) { r.message = nil }
            if let id = r.clientRequestId, let caller = callerRequests?.last(where: { $0.id == id }),
               caller.phonePicker != nil {
                guard ["pending", "in_flight"].contains(caller.state), caller.ticket == r.ticket,
                      caller.pickerAttempt == confirmedAttempt,
                      confirmedAttempt != nil || !["applied", "persisted"].contains(r.state) else { return }
            }
            if let id = r.clientRequestId, picker?.id == id {
                picker?.settle(r.state, code: pickerCode)
            }
            lastResults.append(r)
            if lastResults.count > SettingsPendingStore.maxResults {
                lastResults.removeFirst(lastResults.count - SettingsPendingStore.maxResults)
            }
            // A caller's change settles in its own record too (in the same
            // write), so its outcome never depends on the shorter result
            // history (SettingsCallerRequests).
            if let id = r.clientRequestId, var records = callerRequests,
               let index = records.lastIndex(where: { $0.id == id }) {
                records[index].state = r.state
                if picker?.id == id { records[index].code = picker?.code }
                if records[index].phonePicker != nil {
                    records[index].code = PickerReceipt.outcome(r.state, code: pickerCode)
                    records[index].pickerAttempt = nil
                }
                records[index].message = r.message
                if r.ticket != nil { records[index].ticket = r.ticket }
                callerRequests = records
            }
        }

        var stagedCategories: [String] { slots.filter { $0.value.staged != nil }.map(\.key).sorted() }
    }

    struct Damaged: Error, CustomStringConvertible { let description: String }

    private static let processLock = HostContext.LaunchLock()
    /// Selftest seam: fail the next writes (nothing reaches disk).
    nonisolated(unsafe) static var failWritesForTesting = false
    /// Selftest seam: runs after each successful write with the new document.
    nonisolated(unsafe) static var afterWriteForTesting: ((Document) -> Void)?

    // Keep the process and file decisions together. Ordinary snapshots
    // use only the process side. Only serialized snapshots wait for flock.
    enum Access {
        case snapshot, idle, maintenance

        func enter(_ lock: HostContext.LaunchLock) throws {
            switch self {
            case .snapshot: lock.read()
            case .idle: guard lock.tryRead() else { throw PhonePrivateFile.Unknown() }
            case .maintenance: guard lock.tryWrite() else { throw PhonePrivateFile.Unknown() }
            }
        }

        var fileMode: Int32 {
            switch self {
            case .snapshot: return LOCK_SH
            case .idle: return LOCK_SH | LOCK_NB
            case .maintenance: return LOCK_EX | LOCK_NB
            }
        }
    }

    // Never create, convert or retry here. PhonePrivateFile's exclusive
    // mode would add a wait to the maintenance path.
    private static func existingLock(_ before: stat, _ access: Access) throws -> ProfileFileLock {
        let flags = (access == .idle ? O_RDONLY : O_RDWR) | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let fd = open(lockURL.path, flags)
        guard fd >= 0 else { throw Damaged(description: "cannot open \(lockURL.path)") }
        let lock = ProfileFileLock.adopting(fd, path: lockURL.path)
        var held = stat()
        guard fstat(fd, &held) == 0, HostDir.FileIdentity(before) == HostDir.FileIdentity(held)
        else { throw Damaged(description: "changed \(lockURL.path)") }
        try PhonePrivateFile.check(held)
        guard flock(fd, access.fileMode) == 0, try MainIdentity.named(lock)
        else { throw Damaged(description: "cannot lock \(lockURL.path)") }
        return lock
    }

    private struct IdleIdentity {
        typealias File = PhonePrivateFile
        let lock: ProfileFileLock?
        let stamp: String?

        init(_ access: Access) throws {
            // Keep the original inconclusive result on lock contention.
            do { lock = try File.info(lockURL).map { try existingLock($0, access) } }
            catch { throw File.Unknown() }
            stamp = try File.info(url).map(PhonePublicIdentity.fileStamp)
            guard stamp == nil || lock != nil else { throw File.Unknown() }
            if stamp != nil {
                guard let data = try File.read(url) else { throw File.Unknown() }
                let doc = try decodeDocument(data)
                guard doc.attempts.isEmpty, doc.slots.values.allSatisfy(\.isEmpty) else { throw File.Unknown() }
            }
        }

        func validate() throws {
            guard try File.info(url).map(PhonePublicIdentity.fileStamp) == stamp else { throw File.Unknown() }
            if let lock {
                guard try MainIdentity.named(lock) else { throw File.Unknown() }
            } else if try File.info(lockURL) != nil { throw File.Unknown() }
        }
    }

    /// Immediate observation only. Neither file is created, and no
    /// maintenance scope or caller callback runs under the reader.
    static func checkIdleMainIdentity() throws {
        try Access.idle.enter(processLock)
        defer { processLock.unlock() }
        let idle = try IdleIdentity(.idle)
        defer { idle.lock?.release() }
        try idle.validate()
    }

    /// Called under the main settings gate and secrets writer. Prove that
    /// there is nothing to supersede, keeping pending work excluded through
    /// the rename. The ordinary hooks would recursively lock this store.
    static func withIdleMainIdentity(_ body: (() throws -> Void) throws -> Void) throws {
        try Access.maintenance.enter(processLock)
        defer { processLock.unlock() }
        let idle = try IdleIdentity(.maintenance)
        defer { idle.lock?.release() }
        try SettingsSupersede.$maintenanceWrite.withValue(true) {
            try body(idle.validate)
        }
    }

    /// Strict read: absent → empty; unreadable or malformed → throws.
    static func read() throws -> Document {
        try Access.snapshot.enter(processLock)
        defer { processLock.unlock() }
        return try readUnlocked()
    }

    /// Is the pending file there? Only a verified "not found" (lstat
    /// ENOENT) is absence; a path that can't be looked up (an unsearchable
    /// configuration folder) throws — unknown, never "no waiting changes"
    /// (Codex live-menu R5-1).
    static func presence() throws -> Bool {
        var st = stat()
        if lstat(url.path, &st) == 0 { return true }
        let err = errno
        if err == ENOENT { return false }
        throw Damaged(description: "\(url.path) can't be checked: \(String(cString: strerror(err)))")
    }

    private static func readUnlocked() throws -> Document {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            if try !presence() { return Document() }
            throw Damaged(description: "\(url.path) cannot be read: \(error.localizedDescription)")
        }
        return try decodeDocument(data)
    }

    private static func decodeDocument(_ data: Data) throws -> Document {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let doc = try? decoder.decode(Document.self, from: data), doc.version == 1 else {
            throw Damaged(description: "\(url.path) is damaged; move it aside to drop the waiting settings changes")
        }
        return doc
    }

    private static func withStoreLock<T>(_ body: () throws -> T) throws -> T {
        processLock.write(); defer { processLock.unlock() }
        try PrivateStorage.ensureDirectory(StoragePaths.configRoot)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Damaged(description: "cannot open \(lockURL.path)") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Damaged(description: "cannot lock \(lockURL.path)") }
        return try body()
    }

    /// Wait out even a writer paused between its admission check and rename.
    /// Do not encode, normalize or write the settings document on a lookup.
    static func serializedRead() throws -> Document {
        // Choose before taking either lock. First use and directory
        // tightening still belong to the original exclusive path.
        var root = stat()
        guard lstat(StoragePaths.configRoot.path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR,
              root.st_mode & 0o077 == 0, let before = try PhonePrivateFile.info(lockURL)
        else { return try withStoreLock { try readUnlocked() } }

        try Access.snapshot.enter(processLock)
        defer { processLock.unlock() }
        let lock = try existingLock(before, .snapshot)
        defer { lock.release() }
        let doc = try readUnlocked()
        guard try MainIdentity.named(lock) else { throw Damaged(description: "changed \(lockURL.path)") }
        return doc
    }

    /// Read-modify-write under the in-process lock and the cross-process
    /// flock. An unchanged document is not written; an empty one is removed.
    @discardableResult
    static func update<T>(_ body: (inout Document) throws -> T) throws -> T {
        try withStoreLock {
            var doc = try readUnlocked()
            let before = try encode(doc)
            let value = try body(&doc)
            let after = try encode(doc)
            if after != before { try write(doc, data: after) }
            return value
        }
    }

    private static func encode(_ doc: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(doc)
    }

    private static func write(_ doc: Document, data: Data) throws {
        if failWritesForTesting { throw Damaged(description: "injected settings-pending write failure") }
        if doc.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
                try? PrivateStorage.fsyncDirectory(StoragePaths.configRoot.path)
            }
        } else {
            try PrivateStorage.writeAtomically(data, to: url, mode: 0o600)
        }
        afterWriteForTesting?(doc)
    }

    /// Wait for and briefly hold the lock (the upgrade barrier's exit path,
    /// plan B.10): no write of this store is cut in half.
    static func holdLockForExit() -> Int32 {
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd >= 0 { _ = flock(fd, LOCK_EX) }
        return fd
    }

    /// `/deleteuserdata` deletes the file; Mind import discards it.
    static func remove() throws {
        SettingsSupersede.discardInvalidations()
        processLock.write(); defer { processLock.unlock() }
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        defer { if fd >= 0 { close(fd) } }
        if fd >= 0 { _ = flock(fd, LOCK_EX) }
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
            try? PrivateStorage.fsyncDirectory(StoragePaths.configRoot.path)
        }
    }
}
