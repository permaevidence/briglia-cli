import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Who started this Briglia, and which Briglia it is.
///
/// **Host.** A managing program (the Mac app's starter) launches `briglia
/// daemon` with `BRIGLIA_HOST` (its contract version) and
/// `BRIGLIA_HOST_NONCE` (a new value per launch). Such a daemon is *hosted*:
/// it records why it ended (`HostExitRecord`) and, when it accepts a stop,
/// the durable intent (`HostIntent`). Nothing else changes: the lease, the
/// socket and the settings writer are the ordinary ones.
///
/// **Instance.** Every chat or daemon has an instance id (random, 128 bits)
/// made at process start and an image number that starts at 1. The in-place
/// restart (`/restart`, `/upgrade`) keeps the PID, so the id is handed to the
/// new image and the image number grows by one. The two values travel in the
/// environment only across the `execv` itself: they are set right before it
/// and taken out again by the new image, and the image value names the PID,
/// so a value that reached some other process is never believed.
///
/// **What children see.** The host variables stay in the environment of the
/// processes this Briglia starts in the ordinary way (the host finds what a
/// dead daemon left behind by its nonce). So that a Briglia started from one
/// of those children is not taken for the host's own launch, a hosted daemon
/// also sets `inheritedKey` in its environment once it has read its own.
/// Anything started with a life of its own (the supervisor for other
/// assistants, its members) gets `independentEnvironment`, without any of
/// these variables.
enum HostContext {
    static let hostKey = "BRIGLIA_HOST"
    static let featuresKey = "BRIGLIA_HOST_FEATURES"
    static let nonceKey = "BRIGLIA_HOST_NONCE"
    static let instanceKey = "BRIGLIA_INSTANCE_ID"
    static let imageKey = "BRIGLIA_IMAGE"
    static let inheritedKey = "BRIGLIA_HOST_INHERITED"

    /// Every variable an independent Briglia must not inherit.
    static let allKeys = [hostKey, nonceKey, instanceKey, imageKey, inheritedKey, featuresKey]

    /// The version of this contract (`host_api` in `host_status` and
    /// `setup-api discover`).
    static let apiVersion = 1

    enum OwnerKind: String {
        case host
        case supervised
        case terminalDaemon = "terminal_daemon"
        case terminalChat = "terminal_chat"
    }

    struct State {
        /// `BRIGLIA_HOST` as it was found (nil: absent or empty).
        var hostValue: String?
        /// `BRIGLIA_HOST_NONCE` as it was found.
        var nonce: String?
        /// Found `inheritedKey`: this process descends from a hosted daemon.
        var inherited = false
        var headless = false
        var supervised = false
        var instanceID = ""
        var image = 1
        var adopted = false
        var features = Set<String>()
        var maximum = 1
        var parent: HostPeer.Parent?
    }

    /// Keep a stable address across concurrent pthread calls. Passing a stored
    /// Swift value by inout would require exclusive access even for readers.
    final class LaunchLock: @unchecked Sendable {
        private let raw = UnsafeMutablePointer<pthread_rwlock_t>.allocate(capacity: 1)

        init() {
            raw.initialize(to: pthread_rwlock_t())
            requireSuccess(pthread_rwlock_init(raw, nil))
        }

        deinit {
            requireSuccess(pthread_rwlock_destroy(raw))
            raw.deinitialize(count: 1)
            raw.deallocate()
        }

        private func requireSuccess(_ result: Int32) {
            guard result == 0 else { fatalError("Host launch lock failed (\(result))") }
        }

        func read() { requireSuccess(pthread_rwlock_rdlock(raw)) }
        func write() { requireSuccess(pthread_rwlock_wrlock(raw)) }
        func tryRead() -> Bool { pthread_rwlock_tryrdlock(raw) == 0 }
        func tryWrite() -> Bool { pthread_rwlock_trywrlock(raw) == 0 }
        func unlock() { requireSuccess(pthread_rwlock_unlock(raw)) }
    }

    final class LaunchStore: @unchecked Sendable {
        private let lock: LaunchLock
        private var state = State()

        init(lock: LaunchLock) { self.lock = lock }

        private var hostedLocked: Bool {
            state.adopted && state.headless && state.hostValue != nil && !state.inherited && !state.supervised
        }

        var isAdopted: Bool {
            lock.read(); defer { lock.unlock() }
            return state.adopted
        }

        var isHosted: Bool {
            lock.read(); defer { lock.unlock() }
            return hostedLocked
        }

        fileprivate func adopt(headless: Bool) {
            guard !isAdopted else { return }
            lock.write(); defer { lock.unlock() }
            guard !state.adopted else { return }
            state = HostContext.read(environment: ProcessInfo.processInfo.environment, pid: getpid(), headless: headless)
            state.parent = HostPeer.parent()
            // The instance values are for this image only.
            unsetenv(HostContext.instanceKey)
            unsetenv(HostContext.imageKey)
            if hostedLocked { setenv(HostContext.inheritedKey, "1", 1) }
        }

        func current() -> State {
            lock.read()
            if state.adopted || !state.instanceID.isEmpty {
                defer { lock.unlock() }
                return state
            }
            lock.unlock()

            // A bare front-end gets its own instance. Another reader may
            // have initialized it, or adoption may have won the race.
            lock.write(); defer { lock.unlock() }
            if !state.adopted && state.instanceID.isEmpty {
                state.instanceID = HostContext.newInstanceID()
            }
            return state
        }

        var directoryLaunch: (state: State, hosted: Bool)? {
            guard lock.tryRead() else { return nil }
            defer { lock.unlock() }
            guard state.adopted else { return nil }
            return (state, hostedLocked)
        }

        func setForTesting(_ new: State?) {
            lock.write(); defer { lock.unlock() }
            state = new ?? State()
        }
    }

    private static let launch = LaunchStore(lock: LaunchLock())

    /// Reads the environment once, at the entry of chat or daemon, before
    /// anything is started. Later calls change nothing (the menu's Start
    /// turns the same process into the chat).
    static func adopt(headless: Bool) {
        launch.adopt(headless: headless)
    }

    /// Pure: what `adopt` makes of an environment (selftests).
    static func read(environment: [String: String], pid: Int32, headless: Bool) -> State {
        var s = State()
        s.adopted = true
        s.headless = headless
        let features = (environment[featuresKey] ?? "").split { $0 == "," || $0.isWhitespace }.map(String.init)
        s.features = Set(features)
        let maxima = features.filter { $0.hasPrefix("host_api_max=") }
        if maxima.count == 1 {
            let digits = maxima[0].dropFirst("host_api_max=".count)
            if digits.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(digits), n > 0 { s.maximum = n }
        }
        s.hostValue = environment[hostKey].flatMap { $0.isEmpty ? nil : $0 }
        s.nonce = environment[nonceKey].flatMap { $0.isEmpty ? nil : $0 }
        s.inherited = environment[inheritedKey] == "1"
        s.supervised = environment[Supervisor.supervisedKey] == "1"
        // `<pid>:<n>`: only this PID's own previous image wrote it.
        if let raw = environment[imageKey], let id = environment[instanceKey], isInstanceID(id) {
            let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, let p = Int32(parts[0]), p == pid, let n = Int(parts[1]), n >= 2, n < 1_000_000 {
                s.instanceID = id
                s.image = n
            }
        }
        if s.instanceID.isEmpty { s.instanceID = newInstanceID() }
        return s
    }

    static func isInstanceID(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func newInstanceID() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    private static func current() -> State { launch.current() }

    /// The entry of chat or daemon has read the start environment.
    static var isAdopted: Bool { launch.isAdopted }

    /// A `briglia daemon` launched by a host (and not by one of a hosted
    /// daemon's own children).
    static var isHosted: Bool { launch.isHosted }

    /// `BRIGLIA_HOST` is in this process's start environment at all: such a
    /// start never records its `PATH` (`LastPath`).
    static var hostVariablePresent: Bool { current().hostValue != nil }

    static var parent: HostPeer.Parent? { current().parent }
    static var unified: Bool { isHosted && current().features.contains("unified_updates") }
    static var managesExtras: Bool { isHosted && current().features.contains("runner_v1") }

    /// One nonblocking snapshot for directory publication. Neither a writer
    /// nor a missing adoption can be interpreted as a terminal launch.
    static var directoryLaunch: (state: State, hosted: Bool)? {
        launch.directoryLaunch
    }
    static var hostMaximum: Int {
        #if os(macOS)
        return isHosted ? current().maximum : Int.max
        #else
        return Int.max
        #endif
    }

    static var nonce: String? { isHosted ? current().nonce : nil }
    static var instanceID: String { current().instanceID }
    static var image: Int { current().image }

    static var ownerKind: OwnerKind {
        let s = current()
        if isHosted { return .host }
        if s.supervised { return .supervised }
        return s.headless ? .terminalDaemon : .terminalChat
    }

    /// Right before the in-place `execv`: the new image is the same instance
    /// and the next image, and (for the host's launch) the host's launch again.
    static func prepareForReexec() {
        let s = current()
        if s.supervised { ExtrasWorker.prepareForReexec() }
        setenv(instanceKey, s.instanceID, 1)
        setenv(imageKey, "\(getpid()):\(s.image + 1)", 1)
        // Only the host's own launch takes the marker off again (it set it
        // for its children). A daemon that found the marker keeps it: its
        // next image is still not the host's launch.
        if isHosted { unsetenv(inheritedKey) }
    }

    /// The environment for a Briglia whose life is its own.
    static func independentEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var out = environment
        for key in allKeys { out.removeValue(forKey: key) }
        return out
    }

    /// Selftests only.
    static func setForTesting(_ new: State?) {
        launch.setForTesting(new)
    }
}

/// A stored file as a reader finds it: unreadable or undecodable is "not
/// known", never "absent".
enum HostStored<Value> {
    case absent
    case value(Value)
    case notKnown

    var value: Value? { if case .value(let v) = self { return v } else { return nil } }
}

/// The folder of the host contract's files inside the data root.
enum HostFiles {
    static var directory: URL { StoragePaths.dataRoot.appendingPathComponent("host", isDirectory: true) }
    static var intent: URL { directory.appendingPathComponent("intent.json") }
    static var intentLock: URL { directory.appendingPathComponent("intent.lock") }
    static var exit: URL { directory.appendingPathComponent("exit.json") }
    static var lastPath: URL { directory.appendingPathComponent("last-path.json") }

    /// `host/` inside a data root that already exists, created 0700 when
    /// absent. The data root itself is never created for these files: a
    /// start that was refused before the roots existed leaves no trace. A
    /// `host` that is a link, or anything but a plain folder, is refused;
    /// an existing one is used as it is (its mode is not changed).
    static func ensureDirectory() throws {
        _ = try HostDir.opened(create: true)
    }

    /// One of the host contract's files, replaced atomically and owner-only
    /// inside the plain `host/`, by its descriptor (`HostDir`): never
    /// through a link, and nothing is created or changed when it is refused.
    static func write(_ data: Data, to url: URL) throws {
        try HostDir.opened(create: true).replace(url.lastPathComponent, with: data)
    }

    /// Reads a file: only a confirmed "no such file" is absence.
    static func read(_ url: URL) -> HostStored<Data> {
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno == ENOENT ? .absent : .notKnown }
        guard info.st_mode & S_IFMT == S_IFREG, let data = try? Data(contentsOf: url) else { return .notKnown }
        return .value(data)
    }
}

/// The host folder, used by its descriptor: `<data root>/host` is opened
/// once, without following a link, and every file of the host contract is
/// then read, created, replaced, locked and removed relative to that
/// descriptor. A `host` that is (or becomes) a link, or that is anything
/// but a plain folder, is never used; one that is moved or replaced after
/// it was opened is not followed either. An existing folder's mode is left
/// as it is.
final class HostDir {
    let descriptor: Int32

    // Nested state directories can also require the opened directory and
    // every ancestor to retain their names through the final entry check.
    let stillNamed: () -> Bool
    var requireSingleLink = false
    init(descriptor: Int32, stillNamed: @escaping () -> Bool = { true }) {
        self.descriptor = descriptor
        self.stillNamed = stillNamed
    }
    deinit { close(descriptor) }

    struct Refused: Error, CustomStringConvertible {
        let description: String
        /// The new file is in place, but the folder could not be flushed.
        var replacedButNotDurable = false
        init(_ description: String, replacedButNotDurable: Bool = false) {
            self.description = description
            self.replacedButNotDurable = replacedButNotDurable
        }
    }

    /// Inject a failed directory sync after the rename, including a retry.
    nonisolated(unsafe) static var failReplaceFlushForTesting: ((String) -> Bool)?

    func flushReplacement(_ name: String) -> Bool {
        if adaCLIVersion.hasSuffix("-dev"), Self.failReplaceFlushForTesting?(name) == true { return false }
        return flush()
    }

    /// Development builds only: runs right after the folder was opened
    /// (the selftest replaces `host` by a link there).
    nonisolated(unsafe) static var afterOpenForTesting: (() -> Void)?
    /// Development builds only: runs right before the last look at an
    /// entry that is about to be replaced or removed (the selftest swaps the
    /// entry there).
    nonisolated(unsafe) static var beforeFinalLookForTesting: ((String) -> Void)?
    /// Development builds only: runs after the last read of a record that
    /// is about to be removed, before its entry is looked at once more (the
    /// selftest renames a newer record over it there).
    nonisolated(unsafe) static var afterFinalReadForTesting: ((String) -> Void)?

    /// Which file an entry is (its device and inode), to tell a file that
    /// was read from one that took its name since.
    struct FileIdentity: Codable, Equatable {
        let device: UInt64
        let inode: UInt64
        init(device: UInt64, inode: UInt64) {
            self.device = device
            self.inode = inode
        }
        init(_ info: stat) {
            #if os(Linux)
            device = UInt64(info.st_dev)
            #else
            device = UInt64(UInt32(bitPattern: info.st_dev))
            #endif
            inode = UInt64(info.st_ino)
        }
    }

    /// Opens a folder of the person, or one that Briglia has among them. It
    /// may be reached through links (see `PhonePrivateFile.directory`), as
    /// long as they lead to the same one. For the first assistant's data
    /// that is the one which this process has used from its start.
    static func root(_ url: URL, while valid: @escaping () -> Bool = { true }) -> HostDir? {
        let path = url.path
        let data = path == MachinePaths.defaultDataRoot().path
        var info = stat()
        guard followed(path, &info) else { return nil }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        return HostDir(descriptor: fd) {
            var named = stat(), held = stat()
            return stat(path, &named) == 0 && fstat(fd, &held) == 0 && FileIdentity(named) == FileIdentity(held)
                && (!data || UpgradeIntentStore.live.sameDataRoot) && valid()
        }
    }

    /// `stat`, with one difference: a link that leads nowhere, for example
    /// while its disk is not connected, is no absent folder (ENOENT).
    static func followed(_ path: String, _ info: inout stat) -> Bool {
        if stat(path, &info) == 0 { return true }
        if errno == ENOENT, lstat(path, &info) == 0 { errno = ENOTDIR }
        return false
    }

    /// Opens `<data root>/host`. `create`: made (0700) when absent; the data
    /// root itself must exist.
    static func opened(create: Bool) throws -> HostDir {
        let root = open(StoragePaths.dataRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { throw Refused("the data root cannot be opened (\(String(cString: strerror(errno))))") }
        defer { close(root) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(root, "host", flags)
        if fd < 0, errno == ENOENT, create {
            if mkdirat(root, "host", 0o700) == 0 {
                // A folder this call made is 0700 whatever the umask
                // (`mkdirat` applies it, and a strict one leaves a folder
                // that cannot even be opened); set before it is opened. An
                // existing folder is used as it is.
                guard fchmodat(root, "host", 0o700, 0) == 0 else {
                    throw Refused("host was created but cannot be made 0700 (\(String(cString: strerror(errno))))")
                }
            } else if errno != EEXIST {
                throw Refused("host cannot be created (\(String(cString: strerror(errno))))")
            }
            fd = openat(root, "host", flags)
        }
        guard fd >= 0 else {
            throw Refused("host is not a plain folder, or cannot be opened (\(String(cString: strerror(errno)))); left alone")
        }
        if adaCLIVersion.hasSuffix("-dev") { afterOpenForTesting?() }
        return HostDir(descriptor: fd)
    }

    /// Opens `<data root>/host` when it is there. nil: it (or the data
    /// root) is absent. Refused: it cannot be opened safely (a link, another
    /// kind of entry, an error).
    static func openedIfPresent() throws -> HostDir? {
        let root = open(StoragePaths.dataRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if root < 0 {
            if errno == ENOENT { return nil }
            throw Refused("the data root cannot be opened (\(String(cString: strerror(errno))))")
        }
        defer { close(root) }
        let fd = openat(root, "host", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw Refused("host is not a plain folder, or cannot be opened (\(String(cString: strerror(errno)))); left alone")
        }
        if adaCLIVersion.hasSuffix("-dev") { afterOpenForTesting?() }
        return HostDir(descriptor: fd)
    }

    /// The file `name` inside: absent, its bytes, or not known (a link,
    /// another kind of entry, a read that failed).
    func read(_ name: String) -> HostStored<Data> { readIdentified(name).stored }

    /// As `read`, with the identity of the file whose bytes these are.
    func readIdentified(_ name: String) -> (stored: HostStored<Data>, identity: FileIdentity?) {
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 { return (errno == ENOENT ? .absent : .notKnown, nil) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, !requireSingleLink || info.st_nlink == 1, info.st_size <= 1 << 20 else { return (.notKnown, nil) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = hostDirRead(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return (.notKnown, nil) }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return (.value(data), FileIdentity(info))
    }

    /// Whether `name` is absent or a plain file (a link or another kind of
    /// entry refuses).
    private func requireAbsentOrPlain(_ name: String) throws {
        guard stillNamed() else { throw Refused("state directory changed") }
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw Refused("host/\(name) cannot be examined (\(String(cString: strerror(errno)))); left alone")
        }
        guard info.st_mode & S_IFMT == S_IFREG, !requireSingleLink || info.st_nlink == 1 else { throw Refused("host/\(name) is not a plain file (a link, or another kind of entry); left alone") }
    }

    /// Replaces `name` with `data`: a new owner-only file in this folder,
    /// written and flushed, renamed over the old entry, the folder flushed.
    /// A link or another kind of entry at `name` refuses before anything
    /// is created, and again right before the rename (the new file is then
    /// removed). `Refused.replacedButNotDurable`: the new file is in place,
    /// the folder's flush failed.
    func replace(_ name: String, with data: Data) throws {
        try replace(name, with: data, validate: {})
    }

    /// Validate a caller's live admission after flushing the staged file,
    /// immediately before the final name check and rename.
    func replace(_ name: String, with data: Data, validate: () throws -> Void) throws {
        try requireAbsentOrPlain(name)
        let temporary = ".\(name).tmp-\(UUID().uuidString)"
        let fd = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Refused("host/\(name) cannot be written (\(String(cString: strerror(errno))))") }
        var failure: String?
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count, let base = raw.baseAddress {
                let n = write(fd, base + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = "write failed (\(String(cString: strerror(errno))))"
                    return
                }
                offset += n
            }
        }
        if failure == nil, fchmod(fd, 0o600) != 0 { failure = "its mode cannot be set (\(String(cString: strerror(errno))))" }
        if failure == nil, fsync(fd) != 0 { failure = "fsync failed (\(String(cString: strerror(errno))))" }
        close(fd)
        if let failure {
            unlinkat(descriptor, temporary, 0)
            throw Refused("host/\(name) was not written: \(failure)")
        }
        // The last look, right before the rename: an entry that became a
        // link or another kind of entry while the new file was written is
        // left alone.
        if adaCLIVersion.hasSuffix("-dev") { Self.beforeFinalLookForTesting?(name) }
        do {
            try validate()
            try requireAbsentOrPlain(name)
        } catch {
            unlinkat(descriptor, temporary, 0)
            throw error
        }
        guard renameat(descriptor, temporary, descriptor, name) == 0 else {
            let code = errno
            unlinkat(descriptor, temporary, 0)
            throw Refused("host/\(name) was not replaced (\(String(cString: strerror(code))))")
        }
        guard flushReplacement(name) else { throw Refused("host was not flushed after host/\(name)", replacedButNotDurable: true) }
    }

    /// Flushes the folder (true: done).
    func flush() -> Bool { fsync(descriptor) == 0 }

    /// Removes `name` (a plain file only) and flushes the folder.
    func remove(_ name: String) throws {
        try requireAbsentOrPlain(name)
        guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
            throw Refused("host/\(name) cannot be removed (\(String(cString: strerror(errno))))")
        }
        guard fsync(descriptor) == 0 else { throw Refused("host was not flushed after removing host/\(name)") }
    }

    /// Removes `name` only while it is still the record that was read: the
    /// same file (`identity`) holding the same bytes (`contents`), read
    /// again, and then the entry itself looked at once more right before
    /// the removal (a newer record renamed over it while it was being read
    /// is another file). Another file in its place, or the same file
    /// rewritten in place, is left alone. The folder is flushed after a
    /// removal.
    func remove(_ name: String, ifStill identity: FileIdentity, contents: Data) throws {
        if adaCLIVersion.hasSuffix("-dev") { Self.beforeFinalLookForTesting?(name) }
        let now = readIdentified(name)
        switch now.stored {
        case .absent: return
        case .notKnown: throw Refused("host/\(name) cannot be examined again; left alone")
        case .value(let data):
            guard now.identity == identity, data == contents else {
                throw Refused("host/\(name) is no longer the record that was read; left alone")
            }
        }
        if adaCLIVersion.hasSuffix("-dev") { Self.afterFinalReadForTesting?(name) }
        guard stillNamed() else { throw Refused("state directory changed") }
        var entry = stat()
        guard fstatat(descriptor, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw Refused("host/\(name) cannot be examined again (\(String(cString: strerror(errno)))); left alone")
        }
        guard entry.st_mode & S_IFMT == S_IFREG, FileIdentity(entry) == identity else {
            throw Refused("host/\(name) is no longer the record that was read; left alone")
        }
        guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
            throw Refused("host/\(name) cannot be removed (\(String(cString: strerror(errno))))")
        }
        guard fsync(descriptor) == 0 else { throw Refused("host was not flushed after removing host/\(name)") }
    }

    /// Takes the flock of a single plain file, creating it privately if absent.
    func lock(_ name: String, waitSeconds: Double) -> ProfileFileLock? {
        guard case .acquired(let lock) = lockOutcome(name, waitSeconds: waitSeconds, create: true) else { return nil }
        return lock
    }

    private func createLock(_ name: String) -> Int32 {
        var fd = openat(descriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        if fd >= 0, fchmod(fd, 0o600) != 0 {
            let code = errno
            close(fd)
            fd = -1
            errno = code
        }
        return fd
    }

    /// Status reads only open an existing lock. A busy writer is distinct
    /// from a missing, linked or otherwise unusable file.
    func lockOutcome(_ name: String, waitSeconds: Double, create: Bool, shared: Bool = false,
                     verifyContention: Bool = false) -> ProfileFileLock.Outcome {
        var fd: Int32 = create ? createLock(name) : -1
        if !create || (fd < 0 && errno == EEXIST) {
            fd = openat(descriptor, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { return .failed("cannot open lock") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(fd)
            return .failed("invalid lock file")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + waitSeconds
        while true {
            if flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 {
                return .acquired(ProfileFileLock.adopting(fd, path: HostFiles.directory.appendingPathComponent(name).path))
            }
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else { close(fd); return .failed("cannot take lock") }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                defer { close(fd) }
                // A public contention signal needs a conflict on the still
                // named file. An interrupted attempt proves nothing.
                if verifyContention {
                    var named = stat()
                    guard code == EWOULDBLOCK, stillNamed(),
                          fstatat(descriptor, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                          named.st_nlink == 1, FileIdentity(named) == FileIdentity(info)
                    else { return .failed("cannot confirm lock contention") }
                }
                return .busy
            }
            usleep(50_000)
        }
    }
}

/// The system's `read` (a name the class above uses for its own method).
private func hostDirRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    read(fd, buffer, count)
}
