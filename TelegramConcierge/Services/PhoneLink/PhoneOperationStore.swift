import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Machine state, outside every profile's memory export and picker store.
/// Provision once, separately from opening for requests. Neither a missing
/// directory nor a missing index on an upgrade/restart means "first use".
/// Every profile must resolve the SAME default data root.
struct PhoneOperationStore: Sendable {
    typealias Denied = PhonePrivateFile.Unknown
    let root: URL
    static let folder = "phone-operations"
    static let index = "heads.json"
    static let mutex = "phone-operations.lock"
    static let limit = 96 * 1024
    static let capacity = 256
    let activation: PhoneOperationActivation.Ticket?
    enum Phase: Equatable, Sendable { case initialized, beforePage, allocated, beforeRename, afterPage, afterIndex }
    var checkpoint: @Sendable (Phase) throws -> Void = { _ in }

    init(root: URL, activation: PhoneOperationActivation.Ticket? = nil,
         checkpoint: @escaping @Sendable (Phase) throws -> Void = { _ in }) {
        self.root = root
        self.activation = activation
        self.checkpoint = checkpoint
    }

    // At most 256 pages of 256 bindings. Never age out a binding. Reserve
    // room for every started operation to grow into its largest outcome.
    struct Entry {
        let slot: String
        let body: String
        let scope: String
        enum State: String { case journal, started, stale, unavailable, applied }
        let state: State
        var resolved: String? = nil

        var json: LinkJSON {
            .array([slot, body, scope, state.rawValue, resolved ?? ""].map(LinkJSON.string))
        }

        static func parse(_ json: LinkJSON) throws -> Self {
            guard let fields = json.arrayValue, fields.count == 5,
                  let slot = fields[0].stringValue, let body = fields[1].stringValue,
                  let scope = fields[2].stringValue, let word = fields[3].stringValue,
                  let state = State(rawValue: word), let key = fields[4].stringValue,
                  [slot, body, scope].allSatisfy(PhoneOperationStore.digest),
                  state == .applied ? PhoneOperationStore.digest(key) : key.isEmpty else { throw Denied() }
            return Self(slot: slot, body: body, scope: scope, state: state, resolved: key.isEmpty ? nil : key)
        }
    }

    private static func digest(_ text: String) -> Bool {
        text.utf8.count == 64 && LinkHex.decode(text) != nil
    }

    static func encode(_ value: LinkJSON) throws -> Data {
        let checksum = RuntimeFS.sha256(Data(value.encoded().utf8))
        let data = Data(LinkJSON.array([.integer(1), value, .string(checksum)]).encoded().utf8)
        guard data.count <= limit else { throw Denied() }
        return data
    }

    static func decode(_ data: Data) throws -> LinkJSON {
        guard let fields = try LinkJSON.parse(bytes: Array(data), maximumBytes: limit).arrayValue,
              fields.count == 3, try encode(fields[1]) == data else { throw Denied() }
        return fields[1]
    }

    struct Files {
        let machine: HostDir
        let directory: HostDir
        let replacement: ProfileFileLock
        let lock: ProfileFileLock
        var admission: () throws -> Void = {}
        var authorizeWrite: () throws -> Void = {}
        var witness: HostDir?

        func verify() throws {
            try admission()
            guard replacement.verifyName(), lock.verifyName(), directory.stillNamed() else { throw Denied() }
            for fd in [replacement.fd, lock.fd] {
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw Denied() }
                try PhonePrivateFile.check(info)
            }
            for dir in [machine, directory] { try PhoneOperationStore.privateDirectory(dir) }
        }

        func load(_ name: String, in parent: HostDir? = nil) throws -> Data? {
            try verify()
            return try PhoneOperationStore.read(name, in: parent ?? directory)
        }

        func save(_ name: String, _ bytes: Data, in parent: HostDir? = nil, replacing previous: Data?, current: () -> Bool,
                  staged: () throws -> Void = {}) throws {
            guard try load(name, in: parent) == previous else { throw Denied() }
            try (parent ?? directory).replace(name, with: bytes) {
                try staged()
                guard try load(name, in: parent) == previous, !Task.isCancelled else { throw Denied() }
                try authorizeWrite()
                try verify()
                guard current(), !Task.isCancelled else { throw Denied() }
            }
            guard try load(name, in: parent) == bytes else { throw Denied() }
        }
    }

    static func privateDirectory(_ dir: HostDir) throws {
        var info = stat()
        guard dir.stillNamed(), fstat(dir.descriptor, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o7777 == 0o700 else { throw Denied() }
    }

    // The coordinator already owns membership and sometimes registry.
    // Live handles try upgrade, default replacement and store locks.
    // No dispatch, waiting on an owner or locking a second journal here.
    private func withFiles<T>(creating: Bool, _ body: (Files) throws -> T) throws -> T {
        if let activation {
            guard !creating, root == activation.source.root else { throw Denied() }
            return try activation.source.withStore(preparing: false, ticket: activation) { files, _ in
                return try body(files)
            }
        }
        // The original, unsealed format is confined to the isolated ledger
        // fixtures. It cannot open an activated installation.
        guard adaCLIVersion.hasSuffix("-dev"), root.path != MachinePaths.defaultDataRoot().path else { throw Denied() }
        func take(_ url: URL, in dir: HostDir, create: Bool, shared: Bool) throws -> ProfileFileLock {
            switch UpgradeFiles.take(url, in: dir, waitSeconds: 0, create: create, shared: shared) {
            case .acquired(let lock): return lock
            case .busy: throw Denied(busy: true)
            case .failed: throw Denied()
            }
        }
        let base = try Self.openRoot(root)
        let fence = root.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)
        let replacement = try take(fence, in: base, create: creating, shared: true)
        defer { replacement.release() }
        let machine = try UpgradeIntentStore.live.child(base, "machine", create: creating)
        try Self.privateDirectory(machine)
        let url = root.appendingPathComponent("machine").appendingPathComponent(Self.mutex)
        if creating {
            var info = stat()
            guard fstatat(machine.descriptor, Self.folder, &info, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { throw Denied() }
            let marker = openat(machine.descriptor, Self.mutex, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard marker >= 0 else { throw Denied() }
            defer { close(marker) }
            guard fchmod(marker, 0o600) == 0, fsync(marker) == 0, machine.flush(), base.flush() else { throw Denied() }
        }
        let lock = try take(url, in: machine, create: false, shared: false)
        defer { lock.release() }
        var info = stat()
        guard fstat(lock.fd, &info) == 0, info.st_size == 0 else { throw Denied() }
        let directory = try UpgradeIntentStore.live.child(machine, Self.folder, create: creating)
        directory.requireSingleLink = true
        let files = Files(machine: machine, directory: directory, replacement: replacement, lock: lock)
        try files.verify()
        let result = try body(files)
        try files.verify()
        return result
    }

    /// Isolated fixtures with a known fresh root. Live provisioning has
    /// its own durable intent and never calls this on an open failure.
    func initialize() throws {
        try withFiles(creating: true) { files in
            try files.save(Self.index, Self.emptyIndex(), replacing: nil, current: { true })
            try checkpoint(.initialized)
        }
    }

    /// The index entry of a page that is about to be written for the first time.
    static let allocated = "allocated"

    static func pageName(_ number: Int) -> String { String(format: "%02x.json", number) }

    /// An interrupted save that `finish` can complete. Not damage.
    struct Unfinished: Error {}

    /// The index entry that a page was written over, and its records.
    static func page(_ bytes: Data, _ number: Int) throws -> (parent: String, records: [Entry]) {
        let prefix = String(pageName(number).prefix(2))
        guard let page = try decode(bytes).arrayValue, page.count == 3,
              page[0] == .string(prefix), let parent = page[1].stringValue,
              parent == allocated || digest(parent), let values = page[2].arrayValue,
              (1...capacity).contains(values.count) else { throw Denied() }
        var records = [Entry]()
        for value in values {
            let record = try Entry.parse(value)
            guard record.slot.hasPrefix(prefix), record.slot > (records.last?.slot ?? "") else { throw Denied() }
            records.append(record)
        }
        return (parent, records)
    }

    /// The index and its pages, for a holder of the exclusive lock. An
    /// interrupted save is finished from its exact predecessor on the way.
    private struct Book {
        typealias Store = PhoneOperationStore
        let files: Files
        var index: Data
        var heads: [String]

        init(_ files: Files, _ current: () -> Bool) throws {
            self.files = files
            (index, heads) = try files.checkedIndex(recover: true, current: current)
        }

        func evidence() throws {
            guard let witness = files.witness else { return }
            guard try files.load(Store.index) == index,
                  try files.load(Store.confirmed, in: witness) == Data(RuntimeFS.sha256(index).utf8)
            else { throw Denied() }
        }

        mutating func advance(_ number: Int, to hash: String, _ current: () -> Bool) throws {
            heads[number] = hash
            let values = LinkJSON.array(heads.map(LinkJSON.string))
            let bytes = try Store.encode(files.witness == nil ? values : .array([.string(RuntimeFS.sha256(index)), values]))
            try files.save(Store.index, bytes, replacing: index, current: current, staged: evidence)
            try files.confirm(bytes, after: index, current: current)
            index = bytes
        }

        /// Nil while nothing was ever saved on the page. That includes an
        /// allocation without its page: the save ended before the page was
        /// there, so its request was refused and never carried out. A page
        /// that the index names by its hash was there and must still be.
        mutating func page(_ number: Int, _ current: () -> Bool) throws -> (bytes: Data, records: [Entry])? {
            guard let bytes = try files.load(Store.pageName(number)) else {
                guard heads[number].isEmpty || heads[number] == Store.allocated else { throw Denied() }
                return nil
            }
            let (parent, records) = try Store.page(bytes, number)
            let hash = RuntimeFS.sha256(bytes)
            if hash != heads[number] {
                guard parent == heads[number], files.directory.flush() else { throw Denied() }
                try advance(number, to: hash, current)
            }
            return (bytes, records)
        }
    }

    /// For the list, which needs every page: the recovery that an update
    /// makes for its own page. Only with the exclusive lock.
    static func finish(_ files: Files) throws {
        let current = { !Task.isCancelled }
        var book = try Book(files, current)
        for number in book.heads.indices where !book.heads[number].isEmpty { _ = try book.page(number, current) }
    }

    /// The page is the decision. Flush it before advancing its index.
    /// One interrupted advance can be finished from the exact predecessor.
    /// Mark an empty index position first. Never fall back to an older or
    /// missing page. Checksums detect damage. Rewriting or rolling back
    /// the entire private installation is outside this guarantee.
    func update<T>(_ slot: String, current: () -> Bool, _ decide: (Entry?) throws -> (T, Entry?)) throws -> T {
        guard Self.digest(slot), current(), let number = Int(slot.prefix(2), radix: 16) else { throw Denied() }
        return try withFiles(creating: false) { files in
            var book = try Book(files, current)
            let previous = try book.page(number, current)
            var records = previous?.records ?? []

            let position = records.firstIndex { $0.slot == slot }
            let (answer, change) = try decide(position.map { records[$0] })
            if let change {
                guard change.slot == slot else { throw Denied() }
                if let position {
                    let old = records[position]
                    guard old.state == .started, old.body == change.body, old.scope == change.scope,
                          change.state != .started, change.state != .journal else { throw Denied() }
                    records[position] = change
                } else {
                    guard records.count < Self.capacity, change.state == .started || change.state == .journal else { throw Denied() }
                    records.append(change)
                    records.sort { $0.slot < $1.slot }
                }
                try checkpoint(.beforePage)
                if book.heads[number].isEmpty {
                    try book.advance(number, to: Self.allocated, current)
                    try checkpoint(.allocated)
                }
                let data = try Self.encode(.array([.string(String(slot.prefix(2))), .string(book.heads[number]),
                                                   .array(records.map(\.json))]))
                try files.save(Self.pageName(number), data, replacing: previous?.bytes, current: current) {
                    try checkpoint(.beforeRename)
                    try book.evidence()
                }
                try checkpoint(.afterPage)
                try book.advance(number, to: RuntimeFS.sha256(data), current)
                try checkpoint(.afterIndex)
            }
            guard try files.load(Self.index) == book.index, files.directory.flush(), current(), !Task.isCancelled
            else { throw Denied() }
            try book.evidence()
            return answer
        }
    }

    static func emptyIndex() throws -> Data {
        try encode(.array(Array(repeating: .string(""), count: 256)))
    }

    static func heads(_ value: LinkJSON) throws -> [String] {
        guard let fields = value.arrayValue, fields.count == 256 else { throw Denied() }
        return try fields.map { field in
            guard let text = field.stringValue, text.isEmpty || text == allocated || digest(text) else { throw Denied() }
            return text
        }
    }
}
