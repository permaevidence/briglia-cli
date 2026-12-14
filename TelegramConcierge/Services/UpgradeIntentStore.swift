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
    static var live: Self { Self(root: MachinePaths.defaultDataRoot()) }

    struct Snapshot {
        var epoch: UpgradeGeneration
        var records: [UpgradeIntent]
        var observation: UpgradeObservation?
        var active: UpgradeIntent? { records.first(where: { $0.active }) }
        func find(_ id: String) -> UpgradeIntent? { records.first { $0.matches(id) } }
    }

    struct Files {
        let directory: HostDir
        let intents: HostDir
        let lock: ProfileFileLock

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

        func write<T: Encodable>(_ value: T, _ name: String) throws {
            try verify()
            try directory.replace(name, with: JSONEncoder().encode(value))
        }

        func save(_ intent: UpgradeIntent) throws {
            try verify()
            let data = try JSONEncoder().encode(intent)
            guard intent.valid, UpgradeGeneration.hex(intent.id), data.count <= 1 << 20 else { throw UpgradeRefusal.unreadable }
            try intents.replace(intent.id + ".json", with: data)
        }

        func names(cleanTemporary: Bool = false) throws -> [String] {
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
                // A crash before rename can leave the private temporary.
                if name.hasPrefix("."), name.contains(".json.tmp-") {
                    guard name.utf8.count == 79, UpgradeGeneration.hex(String(name.dropFirst().prefix(32))),
                          UUID(uuidString: String(name.suffix(36))) != nil, case .value = intents.read(name)
                    else { throw UpgradeRefusal.unreadable }
                    if cleanTemporary { try intents.remove(name) }
                    continue
                }
                guard name.hasSuffix(".json"), UpgradeGeneration.hex(String(name.dropLast(5))) else { throw UpgradeRefusal.unreadable }
                result.append(name)
            }
        }

        func snapshot(now: Int, prune: Bool) throws -> Snapshot {
            guard try read(PendingUpgradeWipe.self, "pending-wipe") == nil,
                  let epoch = try read(UpgradeGeneration.self, "generation"),
                  epoch.generation >= 0, UUID(uuidString: epoch.seed) != nil else { throw UpgradeRefusal.unreadable }
            var ids = Set<String>()
            var records: [UpgradeIntent] = []
            for name in try names(cleanTemporary: prune) {
                let read = intents.readIdentified(name)
                guard let bytes = read.stored.value, let identity = read.identity else { throw UpgradeRefusal.unreadable }
                let record = try JSONDecoder().decode(UpgradeIntent.self, from: bytes)
                guard name == record.id + ".json", record.generation <= epoch.generation,
                      record.valid,
                      ([record.id] + record.aliases).allSatisfy({ UpgradeGeneration.hex($0) && ids.insert($0).inserted })
                else { throw UpgradeRefusal.unreadable }
                if record.generation < epoch.generation || (!record.active && record.updated <= now - 30 * 86_400) {
                    if prune { try intents.remove(name, ifStill: identity, contents: bytes) }
                } else {
                    records.append(record)
                }
            }
            guard records.filter({ $0.active }).count <= 1 else { throw UpgradeRefusal.unreadable }
            return Snapshot(epoch: epoch, records: records, observation: try read(UpgradeObservation.self, "check.json"))
        }
    }

    private func child(_ parent: HostDir, _ name: String, create: Bool) throws -> HostDir {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(parent.descriptor, name, flags)
        if fd < 0, errno == ENOENT, create {
            guard mkdirat(parent.descriptor, name, 0o700) == 0 || errno == EEXIST,
                  parent.flush() else { throw UpgradeRefusal.unreadable }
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

    func withFiles<T>(create: Bool = false, _ body: (Files) throws -> T) throws -> T {
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw UpgradeRefusal.unreadable }
        let base = HostDir(descriptor: fd) {
            var held = stat(), named = stat()
            return fstat(fd, &held) == 0 && lstat(root.path, &named) == 0
                && HostDir.FileIdentity(held) == HostDir.FileIdentity(named)
        }
        let directory = try child(base, "upgrade", create: create)
        if !create {
            guard case .value = directory.read("intents.lock") else { throw UpgradeRefusal.unreadable }
        }
        guard let lock = directory.lock("intents.lock", waitSeconds: 0) else { throw UpgradeRefusal.unreadable }
        defer { lock.release() }
        let initial: Bool
        if case .absent = directory.read("generation") { initial = create } else { initial = false }
        let intents = try child(directory, "intents", create: initial)
        let files = Files(directory: directory, intents: intents, lock: lock)
        try files.verify()
        if initial {
            guard try files.names().isEmpty, case .absent = directory.read("pending-wipe") else { throw UpgradeRefusal.unreadable }
            try files.write(UpgradeGeneration(), "generation")
        }
        let result = try body(files)
        try files.verify()
        return result
    }

    func transaction<T>(now: Int, startup: Bool = false, _ body: (Files, Snapshot) throws -> T) throws -> T {
        guard AssistantProfile.isDefault else { throw UpgradeRefusal.revoked }
        guard case .admitted(let replacement) = MemoryReplacementLock.shared(waitSeconds: 0) else { throw UpgradeRefusal.busy }
        defer { replacement.release() }
        return try withFiles(create: startup) { files in
            if startup { try files.resolveWipe(root: root) }
            return try body(files, files.snapshot(now: now, prune: true))
        }
    }

    func startup(now: Int) throws {
        try transaction(now: now, startup: true) { _, _ in () }
    }

    func read(now: Int) -> HostStored<Snapshot> {
        var info = stat()
        if lstat(root.appendingPathComponent("upgrade").path, &info) != 0 {
            return errno == ENOENT ? .absent : .notKnown
        }
        do { return .value(try withFiles { try $0.snapshot(now: now, prune: false) }) }
        catch { return .notKnown }
    }

    struct Admission {
        let intent: UpgradeIntent
        var excluded: [UpgradeIntent.Kind] = []
        var joined = false
    }

    func admit(now: Int, generation: Int, id: String, authority: UpgradeAuthority, token: String?,
               joinOnly: Bool = false) throws -> Admission? {
        try transaction(now: now) { files, view in
            guard view.epoch.generation == generation else { throw UpgradeRefusal.stale }
            guard view.epoch.accepts(id, now: now) else { throw UpgradeRefusal.token }
            if let original = view.find(id) { return Admission(intent: original) }
            guard !joinOnly || view.active != nil else { return nil }
            guard authority.validity() == .valid else { throw UpgradeRefusal.revoked }
            let check = UpgradeObservation.current(view, now: now)
            let shown = check.selection
            if let token, token != shown.token(generation: generation) { throw UpgradeRefusal.superseded }
            let wanted = check.fresh(now: now) ? shown : UpgradeSelection(pending: true)
            if var current = view.active {
                // A token-bound join never grants an open-ended pending
                // check. A bare join can join that same one-shot check.
                let joining = token != nil ? shown : (current.pending || shown.cli == nil ? wanted : shown)
                let excluded = current.join(id: id, authority: authority, wanted: joining, now: now)
                try files.save(current)
                return Admission(intent: current, excluded: excluded, joined: true)
            }
            var record = UpgradeIntent(id: id, generation: generation, now: now, selection: wanted, authority: authority)
            if wanted.pending && token != nil { record.displayed = shown }
            if !wanted.pending && check.noBuild {
                record.steps = [.init(kind: .cli, state: .failed, outcome: "no_build")]
                record.outcome = "failed"
            }
            try files.save(record)
            return Admission(intent: record)
        }
    }

    func cancel(now: Int, generation: Int, id: String?, stopped: Bool = false) throws -> UpgradeIntent {
        try transaction(now: now) { files, view in
            guard generation == view.epoch.generation else { throw UpgradeRefusal.stale }
            let selected: UpgradeIntent?
            if let id { selected = view.find(id) } else { selected = view.active }
            guard var record = selected else { throw UpgradeRefusal.unknown }
            if record.active {
                record.finish(.cancelled, code: stopped ? "cancelled_stop" : "cancelled_user", now: now)
                try files.save(record)
            }
            return record
        }
    }
}
