import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension PhoneOperationStore {
    // Independent of the machine subtree. Even an empty replacement of
    // that entire subtree must not turn a restart into a first use.
    static let installation = "phone-operations-installation.json" // default config
    static let confirmed = "phone-operations-head"                  // default data

    // Deliberately without a computer key or a disk identity. Every entry
    // already names its computer, and an installation restored from a
    // backup, moved to a new Mac or paired again is still the same one.
    static func record(_ phase: String) throws -> Data { try encode(.array([.string(phase)])) }
    static func isReady(_ seal: Data) -> Bool { (try? record("ready")) == seal }

    static func openRoot(_ url: URL) throws -> HostDir {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0), let dir = HostDir.root(url) else { throw Denied() }
        try privateDirectory(dir)
        dir.requireSingleLink = true
        return dir
    }

    static func info(_ name: String, in dir: HostDir) throws -> stat? {
        guard dir.stillNamed() else { throw Denied() }
        var value = stat()
        if fstatat(dir.descriptor, name, &value, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Denied() }
            return nil
        }
        return value
    }

    static func read(_ name: String, in dir: HostDir, maximum: Int = limit) throws -> Data? {
        guard let before = try info(name, in: dir) else { return nil }
        try PhonePrivateFile.check(before)
        guard before.st_mode & 0o7777 == 0o600, before.st_size <= maximum else { throw Denied() }
        let read = dir.readIdentified(name)
        guard case .value(let data) = read.stored, data.count == before.st_size,
              read.identity == HostDir.FileIdentity(before), let after = try info(name, in: dir),
              PhonePublicIdentity.fileStamp(before) == PhonePublicIdentity.fileStamp(after) else { throw Denied() }
        try PhonePrivateFile.check(after)
        return data
    }

    static func identity(_ fd: Int32) throws -> String {
        var file = stat()
        guard fstat(fd, &file) == 0 else { throw Denied() }
        return "\(file.st_dev)/\(file.st_ino)"
    }

    static func checkedLock(_ lock: ProfileFileLock) throws -> String {
        var file = stat()
        guard lock.verifyName(), fstat(lock.fd, &file) == 0, file.st_mode & 0o7777 == 0o600 else { throw Denied() }
        try PhonePrivateFile.check(file)
        return PhonePublicIdentity.fileStamp(file)
    }

    // Before publication even one page, or an unknown child, is evidence
    // against resumption. A crash can strand HostDir's unpublished staging
    // file. Never read it as an index, rename it or remove it.
    static func initialContents(_ dir: HostDir) throws {
        let fd = openat(dir.descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Denied() }
        guard let stream = fdopendir(fd) else { close(fd); throw Denied() }
        defer { closedir(stream) }
        let prefix = "." + index + ".tmp-"
        for _ in 0..<64 {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0, dir.stillNamed() else { throw Denied() }
                return
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." || name == index { continue }
            guard name.hasPrefix(prefix), name.utf8.count == prefix.utf8.count + 36,
                  UUID(uuidString: String(name.suffix(36))) != nil,
                  let file = try info(name, in: dir), file.st_size <= limit else { throw Denied() }
            try PhonePrivateFile.check(file)
        }
        throw Denied()
    }
}

extension PhoneOperationStore.Files {
    private typealias Store = PhoneOperationStore
    private typealias Denied = PhonePrivateFile.Unknown

    // A separate high-water mark prevents a valid old (even empty) index
    // plus a lost page from authorizing a second reservation. Only one
    // successor may be outstanding. An ordinary reopen never writes.
    func checkedIndex(recover: Bool, current: () -> Bool) throws -> (Data, [String]) {
        guard let data = try load(Store.index) else { throw Denied() }
        let decoded = try Store.decode(data)
        guard let witness else { return (data, try Store.heads(decoded)) }
        let parent: String?
        let heads: [String]
        if let fields = decoded.arrayValue, fields.count == 2, let hash = fields[0].stringValue,
           hash.utf8.count == 64, LinkHex.decode(hash) != nil {
            parent = hash
            heads = try Store.heads(fields[1])
        } else {
            guard data == (try Store.emptyIndex()) else { throw Denied() }
            parent = nil
            heads = try Store.heads(decoded)
        }
        guard let saved = try load(Store.confirmed, in: witness), current() else { throw Denied() }
        let digest = Data(RuntimeFS.sha256(data).utf8)
        if saved != digest {
            guard let parent, saved == Data(parent.utf8), directory.flush() else { throw Denied() }
            if recover {
                try save(Store.confirmed, digest, in: witness, replacing: saved, current: current) {
                    guard try self.load(Store.index) == data else { throw Denied() }
                }
            }
        }
        guard witness.flush(), try load(Store.index) == data, current() else { throw Denied() }
        return (data, heads)
    }

    func confirm(_ data: Data, after previous: Data, current: () -> Bool) throws {
        guard let witness else { return }
        try save(Store.confirmed, Data(RuntimeFS.sha256(data).utf8), in: witness,
                 replacing: Data(RuntimeFS.sha256(previous).utf8), current: current) {
            guard try self.load(Store.index) == data else { throw Denied() }
        }
    }
}

extension PhoneOperationActivation {
    // A reader can only compare pins and return the verified installation.
    // No ticket, recovery, store handle or caller-supplied work under SH.
    func verifiedReadySeal(expected: Data? = nil, directorySeal: Data? = nil) throws -> Data {
        try installation(preparing: false, ticket: nil, directorySeal: directorySeal, expected: expected, use: nil)
    }

    // Even an ordinary reopen can reserve a page or protect publication in
    // another store. Keep the callback nonescaping and always take EX.
    func withStore<T>(preparing: Bool, ticket: Ticket? = nil, directorySeal: Data? = nil,
                      _ body: (PhoneOperationStore.Files, Data) throws -> T) throws -> T {
        try withoutActuallyEscaping(body) { body in
            var result: T?
            _ = try installation(preparing: preparing, ticket: ticket, directorySeal: directorySeal, expected: nil) {
                result = .some(try body($0, $1))
            }
            guard let result else { throw Denied() }
            return result
        }
    }

    // The running main already has publication.lock. Take upgrade.lock
    // nonblocking to serialize first add, upgrade and initial provisioning.
    // No installation folders, registry, membership or keys are bootstrapped.
    private func installation(preparing: Bool, ticket: Ticket?, directorySeal: Data?, expected: Data?,
                              use: ((Store.Files, Data) throws -> Void)?) throws -> Data {
        let inspecting = use == nil
        guard !inspecting || (!preparing && ticket == nil) else { throw Denied() }
        guard !preparing || (main && mayPrepare && ticket == nil) else { throw Denied() }
        if directorySeal != nil, preparing || ticket != nil || !main { throw Denied() }
        try check()
        let base = try Store.openRoot(root)
        let config = try Store.openRoot(configuration)
        let machine = try UpgradeIntentStore.live.child(base, "machine", create: false)
        let upgrade = try UpgradeIntentStore.live.child(machine, "upgrade", create: false)
        for dir in [machine, upgrade] {
            try Store.privateDirectory(dir)
            dir.requireSingleLink = true
        }
        let record = Store.installation
        var saved = try Store.read(record, in: config)
        let first = preparing && saved == nil
        func pristine() throws {
            guard try Store.info(record, in: config) == nil,
                  try Store.info(Store.confirmed, in: base) == nil,
                  try Store.info(Store.mutex, in: machine) == nil,
                  try Store.info(Store.folder, in: machine) == nil else { throw Denied() }
        }
        if first { try pristine() }
        else { guard saved != nil else { throw Denied() } }
        try check()
        let paths = UpgradeBarrier.Paths(root: root.appendingPathComponent("machine/upgrade", isDirectory: true))
        // A lock that is only busy can be asked for again; nothing was done.
        func take(_ url: URL, in dir: HostDir, create: Bool, shared: Bool) throws -> ProfileFileLock {
            switch UpgradeFiles.take(url, in: dir, waitSeconds: 0, create: create, shared: shared) {
            case .acquired(let lock): return lock
            case .busy: throw Denied(busy: true)
            case .failed: throw Denied()
            }
        }
        let gate = try take(paths.lock, in: upgrade, create: first, shared: !preparing)
        defer { gate.release() }
        if first { try pristine() }
        let gateID = try Store.checkedLock(gate)
        guard try Store.info(paths.journal.lastPathComponent, in: upgrade) == nil,
              UpgradeBarrier.current(paths)?.isActive != true else { throw Denied() }
        try check()
        let replacement = try take(MemoryReplacementLock.url, in: base, create: first, shared: true)
        defer { replacement.release() }
        let fenceID = try Store.checkedLock(replacement)
        let pending = try Store.record("preparing")
        let mutex = try Store.record("mutex")
        let ready = try Store.record("ready")
        // Pairings (including first pairing before a membership journal
        // exists) and reset use this same synchronous publication fence.
        // Never hold it around a handler, replay, or ordinary reopen.
        let installing = first || (preparing && saved == pending)
        if installing, !UpgradeAuthority.publication.try() { throw Denied() }
        defer { if installing { UpgradeAuthority.publication.unlock() } }
        func named() throws {
            for dir in [config, base, machine, upgrade] { try Store.privateDirectory(dir) }
            guard try Store.checkedLock(gate) == gateID, try Store.checkedLock(replacement) == fenceID,
                  try Store.read(record, in: config) == saved else { throw Denied() }
        }
        func authorized() throws {
            try named()
            try check()
            try named()
            try Task.checkCancellation()
        }
        try authorized()
        if first {
            guard fsync(gate.fd) == 0, fsync(replacement.fd) == 0,
                  upgrade.flush(), machine.flush(), base.flush() else { throw Denied() }
            try config.replace(record, with: pending) {
                try checkpoint(.beforeIntent)
                try pristine()
                try authorized()
            }
            saved = pending
            try checkpoint(.intent)
        }
        let resuming = preparing && saved == pending
        if resuming {
            // Re-flush even on a restart after a visible but uncertain rename.
            try authorized()
            guard config.flush() else { throw Denied() }
            if try Store.info(Store.mutex, in: machine) == nil {
                func untouched() throws {
                    guard try Store.info(Store.mutex, in: machine) == nil,
                          try Store.info(Store.folder, in: machine) == nil,
                          try Store.info(Store.confirmed, in: base) == nil else { throw Denied() }
                    try authorized()
                }
                try untouched()
                try machine.replace(Store.mutex, with: mutex, validate: untouched)
                try checkpoint(.mutex)
            }
        }
        let path = root.appendingPathComponent("machine").appendingPathComponent(Store.mutex)
        guard try Store.read(Store.mutex, in: machine) == mutex else { throw Denied() }
        let lock = try take(path, in: machine, create: false, shared: inspecting)
        defer { lock.release() }
        let mutexID = try Store.checkedLock(lock)
        func admitted() throws {
            guard try Store.checkedLock(lock) == mutexID,
                  try Store.read(Store.mutex, in: machine) == mutex else { throw Denied() }
            try named()
        }
        if resuming, try Store.info(Store.folder, in: machine) == nil {
            guard try Store.info(Store.confirmed, in: base) == nil, machine.flush() else { throw Denied() }
            try admitted()
            try check()
            guard mkdirat(machine.descriptor, Store.folder, 0o700) == 0,
                  fchmodat(machine.descriptor, Store.folder, 0o700, AT_SYMLINK_NOFOLLOW) == 0,
                  machine.flush() else { throw Denied() }
            try checkpoint(.folder)
        }
        let directory = try UpgradeIntentStore.live.child(machine, Store.folder, create: false)
        directory.requireSingleLink = true
        let files = Store.Files(machine: machine, directory: directory, replacement: replacement, lock: lock,
                                admission: admitted, authorizeWrite: {
                                    guard !inspecting else { throw Denied() }
                                    try self.check()
                                }, witness: base)
        try files.verify()
        if resuming {
            let empty = try Store.emptyIndex()
            let hash = Data(RuntimeFS.sha256(empty).utf8)
            func unused() throws {
                try Store.initialContents(directory)
                try files.verify()
            }
            guard machine.flush() else { throw Denied() }
            try unused()
            if try files.load(Store.index) == nil {
                guard try files.load(Store.confirmed, in: base) == nil else { throw Denied() }
                try files.save(Store.index, empty, replacing: nil, current: { !Task.isCancelled }) {
                    try unused()
                    guard try files.load(Store.confirmed, in: base) == nil else { throw Denied() }
                }
                try checkpoint(.index)
            }
            guard try files.load(Store.index) == empty, directory.flush() else { throw Denied() }
            if try files.load(Store.confirmed, in: base) == nil {
                try files.save(Store.confirmed, hash, in: base, replacing: nil, current: { !Task.isCancelled }) {
                    try unused()
                    guard try files.load(Store.index) == empty else { throw Denied() }
                }
                try checkpoint(.confirmed)
            }
            guard base.flush() else { throw Denied() }
            try config.replace(record, with: ready) {
                try checkpoint(.beforeReady)
                try unused()
                guard try files.load(Store.index) == empty, try files.load(Store.confirmed, in: base) == hash
                else { throw Denied() }
                try check()
                try files.verify()
                try Task.checkCancellation()
            }
            saved = ready
            try checkpoint(.ready)
        }
        guard saved == ready, ticket == nil || ticket?.seal == ready, config.flush() else { throw Denied() }
        try files.verify()
        if ticket == nil {
            let (index, heads) = try files.checkedIndex(recover: false, current: { !Task.isCancelled })
            if let directorySeal {
                // Readers share the lock, so they never finish a save that
                // was interrupted. They only tell it from damage.
                guard directorySeal == ready else { throw Denied() }
                guard try files.load(Store.confirmed, in: base) == Data(RuntimeFS.sha256(index).utf8)
                else { throw Store.Unfinished() }
                for (number, head) in heads.enumerated() where !head.isEmpty {
                    try Task.checkCancellation()
                    guard let page = try files.load(Store.pageName(number)) else {
                        guard head == Store.allocated else { throw Denied() }
                        continue
                    }
                    if RuntimeFS.sha256(page) == head { continue }
                    guard try Store.page(page, number).parent == head else { throw Denied() }
                    throw Store.Unfinished()
                }
            }
        }
        if let expected, expected != ready { throw Denied() }
        try use?(files, ready)
        try files.verify()
        try check()
        return ready
    }
}
