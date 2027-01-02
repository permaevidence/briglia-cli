import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Open a short-lived view under the replacement lock, then intents.lock.
/// No descriptor or lock survives a suspension. A wipe already holds the
/// exclusive replacement lock and enters directly through withFiles.
struct UpgradeIntentStore {
    let root: URL
    let location: URL
    let hostUpdates: HostUpdates
    init(root: URL, hostUpdates: HostUpdates = .shared) {
        self.hostUpdates = hostUpdates
        location = root
        self.root = root.resolvingSymlinksInPath()
    }
    static let live = UpgradeIntentStore(root: MachinePaths.defaultDataRoot())

    enum Read {
        case absent, busy, notKnown, value(Snapshot)
        var value: Snapshot? { if case .value(let snapshot) = self { return snapshot }; return nil }
    }

    struct Uncertain: Error {
        let operationID: String?
        var visible: Admission?
    }

    struct Snapshot {
        var epoch: UpgradeGeneration
        var records: [UpgradeIntent]
        var observation: UpgradeObservation?
        // Hidden from normal history before the next pruning transaction.
        var retiring: [RetiredAppTransaction] = []
        var active: UpgradeIntent? { records.first(where: { $0.active }) }
        func find(_ id: String) -> UpgradeIntent? { records.first { $0.matches(id) } }
    }

    final class Files {
        let directory: HostDir
        let intents: HostDir
        let lock: ProfileFileLock

        private(set) var savedID: String?
        func forgetSaved() { savedID = nil }

        init(directory: HostDir, intents: HostDir, lock: ProfileFileLock) {
            self.directory = directory
            self.intents = intents
            self.lock = lock
        }

        func verify() throws {
            var held = stat(), named = stat()
            guard directory.stillNamed(), intents.stillNamed(), fstat(lock.fd, &held) == 0,
                  fstatat(directory.descriptor, "intents.lock", &named, AT_SYMLINK_NOFOLLOW) == 0,
                  HostDir.FileIdentity(held) == HostDir.FileIdentity(named) else { throw UpgradeRefusal.unreadable }
        }

        func read<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
            switch directory.read(name) {
            case .absent: return nil
            case .notKnown: throw UpgradeRefusal.unreadable
            case .value(let data): return try JSONDecoder().decode(type, from: data)
            }
        }

        // The lock still spans the retry and read-back. Compare the entire
        // encoded mutation (including the alias or cancellation), not merely
        // the existence of the old primary id.
        private func replace(_ folder: HostDir, _ name: String, data: Data, operationID: String? = nil) throws {
            try verify()
            do {
                try folder.replace(name, with: data)
            } catch let error as HostDir.Refused where error.replacedButNotDurable {
                let durable = folder.flushReplacement(name)
                let matches = folder.read(name).value == data
                guard durable, matches, (try? verify()) != nil else { throw Uncertain(operationID: operationID) }
            }
            if let operationID { savedID = operationID }
        }

        func write<T: Encodable>(_ value: T, _ name: String) throws {
            try replace(directory, name, data: JSONEncoder().encode(value))
        }

        func save(_ intent: UpgradeIntent, operationID: String? = nil) throws {
            let data = try JSONEncoder().encode(intent)
            guard intent.valid, UpgradeGeneration.hex(intent.id), data.count <= 1 << 20 else { throw UpgradeRefusal.unreadable }
            let id = operationID ?? intent.id
            guard intent.matches(id) else { throw UpgradeRefusal.unreadable }
            try replace(intents, intent.id + ".json", data: data, operationID: id)
        }

        // A visible rename may still need a directory sync, even after an
        // owner change. Confirm the locked snapshot on explicit lookup or
        // replay without keeping a process-local list of uncertain writes.
        func confirm(_ record: UpgradeIntent, id: String) throws -> Admission {
            let reply = Admission(intent: record, excluded: record.exclusions?[id] ?? [], joined: id != record.id,
                                  nothing: record.joinedNothing?.contains(id) == true)
            guard intents.flushReplacement(record.id + ".json") else {
                throw Uncertain(operationID: id, visible: reply)
            }
            return reply
        }

        func names(cleanTemporary: Bool = false, wiping: Bool = false) throws -> [String] {
            let fd = openat(intents.descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw UpgradeRefusal.unreadable }
            guard let dir = fdopendir(fd) else { close(fd); throw UpgradeRefusal.unreadable }
            defer { closedir(dir) }
            var result: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    guard errno == 0 else { throw UpgradeRefusal.unreadable }
                    return result
                }
                let name = withUnsafePointer(to: entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                // Only exact record and private temporary names belong to
                // the store. A wipe leaves every other entry untouched.
                let temporary = name.utf8.count == 79 && name.hasPrefix(".")
                    && UpgradeGeneration.hex(String(name.dropFirst().prefix(32)))
                    && name.dropFirst(33).hasPrefix(".json.tmp-") && UUID(uuidString: String(name.suffix(36))) != nil
                let record = name.hasSuffix(".json") && UpgradeGeneration.hex(String(name.dropLast(5)))
                guard temporary || record else {
                    if wiping { continue }
                    throw UpgradeRefusal.unreadable
                }
                if wiping {
                    var entry = stat()
                    guard fstatat(intents.descriptor, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { throw UpgradeRefusal.unreadable }
                    if entry.st_mode & S_IFMT != S_IFREG { continue }
                }
                if temporary {
                    if cleanTemporary { try intents.remove(name) }
                    else if case .notKnown = intents.read(name) { throw UpgradeRefusal.unreadable }
                    continue
                }
                result.append(name)
            }
        }

        func snapshot(now: Int, prune: Bool) throws -> Snapshot {
            guard try read(PendingUpgradeWipe.self, "pending-wipe") == nil,
                  var epoch = try read(UpgradeGeneration.self, "generation"), epoch.valid else { throw UpgradeRefusal.unreadable }
            var ids = Set<String>()
            var records: [UpgradeIntent] = []
            var retiring: [RetiredAppTransaction] = []
            for name in try names(cleanTemporary: prune) {
                let read = intents.readIdentified(name)
                guard let bytes = read.stored.value, let identity = read.identity else { throw UpgradeRefusal.unreadable }
                let record: UpgradeIntent
                do { record = try JSONDecoder().decode(UpgradeIntent.self, from: bytes) }
                catch {
                    // A broken evidence field must still leave a decided
                    // step identifiable, so recovery can fail it permanently.
                    guard var object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                          let steps = object["steps"] as? [[String: Any]],
                          let state = steps.first?["state"] as? String,
                          ["deciding", "installing", "restart_pending"].contains(state) else { throw error }
                    for key in ["evidence", "previousPair", "barrierID"] { object.removeValue(forKey: key) }
                    record = try JSONDecoder().decode(UpgradeIntent.self, from: JSONSerialization.data(withJSONObject: object))
                }
                guard name == record.id + ".json", record.generation <= epoch.generation,
                      record.valid,
                      ([record.id] + record.aliases).allSatisfy({ UpgradeGeneration.hex($0) && ids.insert($0).inserted })
                else { throw UpgradeRefusal.unreadable }
                if record.generation < epoch.generation || (!record.active && record.updated <= now - 30 * 86_400) {
                    if prune {
                        // Persist expiry before unlink. Repeat the write even if
                        // an earlier rename was visible but not yet durable.
                        // Ordinary results never spent an admission token.
                        if record.generation == epoch.generation, record.ordinaryOrigin == nil {
                            let issued = ([record.id] + record.aliases).compactMap { Int($0.prefix(8), radix: 16) }
                            guard let latest = issued.max() else { throw UpgradeRefusal.unreadable }
                            epoch.expiredThrough = max(epoch.expiredThrough ?? 0, latest)
                            try write(epoch, "generation")
                        }
                        try preserveTransaction(record)
                        try intents.remove(name, ifStill: identity, contents: bytes)
                    } else if let key = RetiredAppTransaction(record) {
                        retiring.append(key)
                    }
                } else {
                    records.append(record)
                }
            }
            guard records.filter({ $0.active }).count <= 1 else { throw UpgradeRefusal.unreadable }
            return Snapshot(epoch: epoch, records: records, observation: try read(UpgradeObservation.self, "check.json"), retiring: retiring)
        }
    }

    func child(_ parent: HostDir, _ name: String, create: Bool) throws -> HostDir {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(parent.descriptor, name, flags)
        if fd < 0, errno == ENOENT, create {
            guard parent.stillNamed() else { throw UpgradeRefusal.unreadable }
            if mkdirat(parent.descriptor, name, 0o700) == 0 {
                // A 0777 umask even prevents reopening. Never follow a
                // substituted symlink, or chmod an existing child.
                guard fchmodat(parent.descriptor, name, 0o700, AT_SYMLINK_NOFOLLOW) == 0,
                      parent.flush() else { throw UpgradeRefusal.unreadable }
            } else if errno != EEXIST { throw UpgradeRefusal.unreadable }
            fd = openat(parent.descriptor, name, flags)
        }
        guard fd >= 0 else { throw UpgradeRefusal.unreadable }
        var info = stat()
        guard fstat(fd, &info) == 0 else { close(fd); throw UpgradeRefusal.unreadable }
        let identity = HostDir.FileIdentity(info)
        return HostDir(descriptor: fd) {
            var named = stat()
            return parent.stillNamed() && fstatat(parent.descriptor, name, &named, AT_SYMLINK_NOFOLLOW) == 0
                && HostDir.FileIdentity(named) == identity
        }
    }

    private func upgradeDirectory(create: Bool) throws -> HostDir {
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw UpgradeRefusal.unreadable }
        let base = HostDir(descriptor: fd) {
            var held = stat(), named = stat()
            return fstat(fd, &held) == 0 && lstat(root.path, &named) == 0
                && HostDir.FileIdentity(held) == HostDir.FileIdentity(named)
        }
        return try child(base, "upgrade", create: create)
    }

    // Keep the shared descriptor private for the entire inspection. Only
    // withFiles hands out Files, even for callbacks that write elsewhere.
    struct SnapshotReader {
        private let files: Files

        init(_ store: UpgradeIntentStore) throws {
            let directory = try store.upgradeDirectory(create: false)
            switch directory.lockOutcome("intents.lock", waitSeconds: 0, create: false,
                                         shared: true, verifyContention: true) {
            case .acquired(let lock):
                let intents = try store.child(directory, "intents", create: false)
                files = Files(directory: directory, intents: intents, lock: lock)
            case .busy: throw UpgradeRefusal.busy
            case .failed: throw UpgradeRefusal.unreadable
            }
        }

        func snapshot(now: Int) throws -> Snapshot {
            try files.verify()
            let view = try files.snapshot(now: now, prune: false)
            // Recheck the epoch and wipe fence after walking the records.
            guard try files.read(PendingUpgradeWipe.self, "pending-wipe") == nil,
                  let epoch = try files.read(UpgradeGeneration.self, "generation"),
                  epoch.generation == view.epoch.generation, epoch.seed == view.epoch.seed,
                  epoch.expiredThrough == view.epoch.expiredThrough else { throw UpgradeRefusal.unreadable }
            try files.verify()
            return view
        }
    }

    func withFiles<T>(create: Bool = false, wiping: Bool = false, _ body: (Files) throws -> T) throws -> T {
        let directory = try upgradeDirectory(create: create)
        let lock: ProfileFileLock
        switch directory.lockOutcome("intents.lock", waitSeconds: 0, create: create) {
        case .acquired(let held): lock = held
        case .busy: throw UpgradeRefusal.busy
        case .failed:
            if wiping { throw Repair("intents.lock") }
            throw UpgradeRefusal.unreadable
        }
        defer { lock.release() }
        let pending: Bool
        if case .value = directory.read("pending-wipe") { pending = true } else { pending = false }
        let initial: Bool
        if case .absent = directory.read("generation") { initial = create && !pending } else { initial = false }
        let intents: HostDir
        do { intents = try child(directory, "intents", create: initial || wiping || (pending && create)) }
        catch {
            if wiping { throw Repair("intents") }
            throw error
        }
        let files = Files(directory: directory, intents: intents, lock: lock)
        try files.verify()
        if initial && !wiping {
            guard try files.names().isEmpty, case .absent = directory.read("pending-wipe") else { throw UpgradeRefusal.unreadable }
            try files.write(UpgradeGeneration(), "generation")
        }
        do {
            let result = try body(files)
            try files.verify()
            return result
        } catch {
            if let id = files.savedID { throw Uncertain(operationID: id) }
            throw error
        }
    }

    func transaction<T>(now: Int, startup: Bool = false, prune: Bool = true, _ body: (Files, Snapshot) throws -> T) throws -> T {
        guard AssistantProfile.isDefault else { throw UpgradeRefusal.revoked }
        let replacement: ProfileFileLock
        switch MemoryReplacementLock.shared(waitSeconds: 0) {
        case .admitted(let lock): replacement = lock
        case .busy: throw UpgradeRefusal.busy
        case .failed: throw UpgradeRefusal.unreadable
        }
        defer { replacement.release() }
        return try withFiles(create: startup) { files in
            if startup { try files.resolveWipe(root: root) }
            return try body(files, files.snapshot(now: now, prune: prune))
        }
    }

    @discardableResult
    func startup(now: Int) throws -> Snapshot {
        try transaction(now: now, startup: true) { _, view in view }
    }

    func read(now: Int) -> Read {
        var info = stat()
        if lstat(root.appendingPathComponent("upgrade").path, &info) != 0 {
            return errno == ENOENT ? .absent : .notKnown
        }
        let reader: SnapshotReader
        do { reader = try SnapshotReader(self) }
        catch UpgradeRefusal.busy { return .busy }
        catch { return .notKnown }
        do { return .value(try reader.snapshot(now: now)) }
        catch { return .notKnown }
    }

    struct Admission {
        let intent: UpgradeIntent
        var excluded: [UpgradeIntent.Kind] = []
        var joined = false
        /// Joined, but the running update has nothing of what was asked for.
        var nothing = false
    }

    func lookup(now: Int, id: String) throws -> Admission? {
        try withFiles { files in
            guard let record = try files.snapshot(now: now, prune: false).find(id) else { return nil }
            return try files.confirm(record, id: id)
        }
    }

    func admit(now: Int, generation: Int, id: String, authority: UpgradeAuthority, token: String?,
               joinOnly: Bool = false, offerID: String? = nil, bindCurrent: Bool = true, automatic: Bool = false,
               terminalRestartPhones: [UpgradeAuthority]? = nil) throws -> Admission? {
        // `briglia upgrade` holds this lock from before its question until it is done.
        let turn = automatic ? try? UpgradeCoordinator.acquire().get() : nil
        defer { turn?.release() }
        return try transaction(now: now) { files, view in
            guard view.epoch.generation == generation else { throw UpgradeRefusal.stale }
            guard view.epoch.accepts(id, now: now) else { throw UpgradeRefusal.token }
            if let original = view.find(id) {
                return try files.confirm(original, id: id)
            }
            guard !joinOnly || view.active != nil else { return nil }
            guard authority.validity() == .valid else { throw UpgradeRefusal.revoked }
            let check = UpgradeObservation.current(view, now: now)
            let host = hostUpdates.view(generation: generation)
            if authority == .app && !host.managed { throw UpgradeRefusal.busy }
            var shown = host.selection(check)
            if let offerID, offerID != shown.offerID { throw UpgradeRefusal.superseded }
            if !bindCurrent && offerID == nil {
                if token != nil && shown.offerID != nil { throw UpgradeRefusal.superseded }
                shown.offerID = nil
            }
            if let token, token != shown.token { throw UpgradeRefusal.superseded }
            let wanted = check.fresh(now: now) ? shown : UpgradeSelection(offerID: shown.offerID, pending: true)
            // Nobody asked: only by itself, only what was looked at, and only once its wait is over.
            if automatic, turn == nil || view.active != nil || wanted.pending || token == nil
                || (wanted.cli != nil && check.automaticAt.map { $0 <= now } != true) { throw UpgradeRefusal.busy }
            if automatic, let cli = wanted.cli, let refusal = UpgradeBarrier.automaticRefusal(cli.sequence) { throw refusal }
            if var current = view.active, current.automatic == true, !current.decided, !current.began {
                // Nobody asked for that one. It makes room, so that nothing of it is left in the person's.
                current.cancel("cancelled_user", now: now)
                do { try files.save(current) } catch is Uncertain { throw UpgradeRefusal.busy }
                // If the person's can't be stored now, they hear about theirs, not about this one.
                files.forgetSaved()
            } else if var current = view.active {
                // A token-bound join never grants an open-ended pending
                // check. A bare join can join that same one-shot check.
                let joining = token != nil ? shown : (current.effectiveSelection.pending || shown.cli == nil ? wanted : shown)
                let excluded = current.join(id: id, authority: authority, wanted: joining, now: now)
                try files.save(current, operationID: id)
                return Admission(intent: current, excluded: excluded, joined: true, nothing: current.joinedNothing?.contains(id) == true)
            }
            var record = UpgradeIntent(id: id, generation: generation, now: now, selection: wanted, authority: authority)
            if authority == .terminal { record.terminalRestartPhones = terminalRestartPhones }
            if automatic { record.startByItself(for: host.report?.adoption_id) }
            if wanted.pending && token != nil { record.displayed = shown }
            if wanted.offerID != nil {
                record.offer = host.offer
                record.lastHostAt = host.at
            }
            record.plan(check, now: now)
            try files.save(record)
            return Admission(intent: record)
        }
    }

    /// `automatic`: the Mac app takes back what it started by itself, never what a person asked for.
    func cancel(now: Int, generation: Int, id: String?, stopped: Bool = false, automatic: Bool = false) throws -> UpgradeIntent {
        try transaction(now: now) { files, view in
            guard generation == view.epoch.generation else { throw UpgradeRefusal.stale }
            let selected: UpgradeIntent?
            if let id { selected = view.find(id) } else { selected = view.active }
            guard var record = selected else { throw UpgradeRefusal.unknown }
            if record.cancellable, !automatic || record.automatic == true {
                record.cancel(stopped ? "cancelled_stop" : "cancelled_user", detail: automatic ? "taken_back" : nil, now: now)
                try files.save(record, operationID: id)
            } else {
                _ = try files.confirm(record, id: id ?? record.id)
            }
            return record
        }
    }
}
