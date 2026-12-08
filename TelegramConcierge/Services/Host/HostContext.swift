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
    static let nonceKey = "BRIGLIA_HOST_NONCE"
    static let instanceKey = "BRIGLIA_INSTANCE_ID"
    static let imageKey = "BRIGLIA_IMAGE"
    static let inheritedKey = "BRIGLIA_HOST_INHERITED"

    /// Every variable an independent Briglia must not inherit.
    static let allKeys = [hostKey, nonceKey, instanceKey, imageKey, inheritedKey]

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
    }

    nonisolated(unsafe) private static var state = State()
    private static let lock = NSLock()

    /// Reads the environment once, at the entry of chat or daemon, before
    /// anything is started. Later calls change nothing (the menu's Start
    /// turns the same process into the chat).
    static func adopt(headless: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard !state.adopted else { return }
        state = read(environment: ProcessInfo.processInfo.environment, pid: getpid(), headless: headless)
        // The instance values are for this image only.
        unsetenv(instanceKey)
        unsetenv(imageKey)
        if hostedLocked { setenv(inheritedKey, "1", 1) }
    }

    /// Pure: what `adopt` makes of an environment (selftests).
    static func read(environment: [String: String], pid: Int32, headless: Bool) -> State {
        var s = State()
        s.adopted = true
        s.headless = headless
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

    private static var hostedLocked: Bool {
        state.adopted && state.headless && state.hostValue != nil && !state.inherited && !state.supervised
    }

    private static func current() -> State {
        lock.lock(); defer { lock.unlock() }
        if !state.adopted {
            // A front-end that never came through chat or daemon (selftests
            // over a bare manager): an instance of its own, never hosted.
            state.instanceID = state.instanceID.isEmpty ? newInstanceID() : state.instanceID
        }
        return state
    }

    /// The entry of chat or daemon has read the start environment.
    static var isAdopted: Bool { lock.lock(); defer { lock.unlock() }; return state.adopted }

    /// A `briglia daemon` launched by a host (and not by one of a hosted
    /// daemon's own children).
    static var isHosted: Bool { lock.lock(); defer { lock.unlock() }; return hostedLocked }

    /// `BRIGLIA_HOST` is in this process's start environment at all: such a
    /// start never records its `PATH` (`LastPath`).
    static var hostVariablePresent: Bool { current().hostValue != nil }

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
        lock.lock(); defer { lock.unlock() }
        state = new ?? State()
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

    /// `host/` (0700) inside a data root that already exists. The data root
    /// itself is never created for these files: a start that was refused
    /// before the roots existed leaves no trace. A `host` that is a link,
    /// or anything but a plain folder, is left alone: nothing is created,
    /// written or tightened through it.
    static func ensureDirectory() throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: StoragePaths.dataRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileNoSuchFile)
        }
        try requirePlain(directory, folder: true)
        try PrivateStorage.ensureDirectory(directory, mode: 0o700)
    }

    /// Where a folder or a file of the host contract belongs there is that,
    /// a plain one, or nothing yet. A link (to anywhere) or another kind of
    /// entry refuses: these files are this program's own, and a write
    /// through a link would change something else.
    static func requirePlain(_ url: URL, folder: Bool) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            let code = errno
            if code == ENOENT { return }
            throw PrivateStorage.StorageError(description: "\(url.path) cannot be examined (\(String(cString: strerror(code)))); left alone")
        }
        guard info.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG) else {
            throw PrivateStorage.StorageError(description: "\(url.path) is not a plain \(folder ? "folder" : "file") (a link, or another kind of entry); left alone")
        }
    }

    /// One of the host contract's files, written atomically and owner-only
    /// inside a plain `host/`, never through a link (`requirePlain`). Both
    /// are looked at before anything is created or tightened: a record that
    /// is refused changes nothing.
    static func write(_ data: Data, to url: URL) throws {
        try requirePlain(directory, folder: true)
        try requirePlain(url, folder: false)
        try ensureDirectory()
        try PrivateStorage.writeAtomically(data, to: url, mode: 0o600)
    }

    /// Reads a file: only a confirmed "no such file" is absence.
    static func read(_ url: URL) -> HostStored<Data> {
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno == ENOENT ? .absent : .notKnown }
        guard info.st_mode & S_IFMT == S_IFREG, let data = try? Data(contentsOf: url) else { return .notKnown }
        return .value(data)
    }
}
