import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Exclusive per-user lease for conversation-owning modes (`briglia` chat,
/// `briglia daemon`) and for `briglia quicksetup` while it writes
/// configuration. Two conversation owners would long-poll the same Telegram
/// bot (Telegram splits updates randomly between competing pollers) and race
/// on the same conversation, archive and reminder files — so the second one
/// must refuse to start instead of silently corrupting shared state.
///
/// Uses flock(2): advisory, and released automatically when the process dies
/// for any reason, so a crash can never leave a stale lock behind. `briglia
/// setup` / `briglia doctor` deliberately do NOT take the lease — they must
/// work while a daemon is running.
///
/// The lease is an OBJECT with explicit ownership (Codex, quick-setup plan
/// round 2): a second `flock` on a fresh descriptor blocks even inside the
/// same process, so "the chat re-acquires what quick setup already holds"
/// cannot work — quick setup hands its lease object to `TerminalSession`
/// instead (`adopting:`), and every owner releases explicitly. Dropping a
/// held lease is a bug; the `deinit` fallback releases FIRST (so a debug trap
/// can never strand the lock), then logs, then asserts.
final class InstanceLease {
    struct LeaseError: Error, CustomStringConvertible, LocalizedError {
        let description: String
        /// The lock file could not be opened: no other instance is shown
        /// to hold the lease (host contract: not "lease held").
        var storage = false
        /// The lock file was opened and another process holds its `flock`
        /// (the descriptor said so; host contract: "lease held").
        var contended = false
        var errorDescription: String? { description }
        init(_ description: String) { self.description = description }
    }

    private static let lock = HostContext.LaunchLock()
    /// Whether some lease object in this process currently holds the flock.
    /// A second `acquire()` while one is held fails without touching the
    /// file: relying on the kernel to serialize two descriptors of the same
    /// process is exactly the trap the object exists to avoid.
    private static var heldInProcess = false
    private static weak var current: InstanceLease?
    static var verifiedLocalOwner: Bool {
        lock.read()
        let owner = current
        lock.unlock()
        return owner?.verifiesOwner() == true
    }
    /// Read-only: does this process hold the instance lease (private-runtime
    /// staging cleanup, security plan §7.8.1 step 3)?
    static var isHeldInThisProcess: Bool { lock.read(); defer { lock.unlock() }; return heldInProcess }

    /// Selftest seam: observe the unexpected-drop fallback without scraping
    /// stderr. Called after the release, in the order the plan pins.
    nonisolated(unsafe) static var onUnexpectedDrop: ((String) -> Void)?
    /// Selftest seam: the debug assertion would trap the test process.
    nonisolated(unsafe) static var assertOnUnexpectedDrop = true

    private var fd: Int32
    private(set) var held: Bool
    /// Where the lease came from, for the drop log line.
    let label: String

    static var lockURL: URL { StoragePaths.dataRoot.appendingPathComponent("instance.lock") }

    private init(fd: Int32, label: String) {
        self.fd = fd
        self.held = true
        self.label = label
    }

    /// Only the conversation owner's actual descriptor can authorize a
    /// live enrollment. A pid in a replacement file is not that descriptor.
    func verifiesOwner(nonblocking: Bool = false) -> Bool {
        // Pin both the owner and its descriptor through the final flock probe.
        if nonblocking {
            guard Self.lock.tryRead() else { return false }
        } else { Self.lock.read() }
        defer { Self.lock.unlock() }
        var heldFile = stat(), named = stat()
        let expected = Self.holderLine(label)
        var bytes = [UInt8](repeating: 0, count: expected.utf8.count)
        guard held, Self.current === self, fd >= 0,
              fstat(fd, &heldFile) == 0, heldFile.st_mode & S_IFMT == S_IFREG,
              heldFile.st_nlink == 1, heldFile.st_size == expected.utf8.count,
              lstat(Self.lockURL.path, &named) == 0, HostDir.FileIdentity(heldFile) == HostDir.FileIdentity(named),
              pread(fd, &bytes, bytes.count, 0) == bytes.count, bytes.elementsEqual(expected.utf8) else { return false }
        if nonblocking { return (try? PhoneEnrollmentOwners.held(Self.lockURL, alone: true)) != nil }
        return UnleasedInstances.probe(StoragePaths.dataRoot) == .held
    }

    private static func holderLine(_ label: String) -> String {
        "\(getpid()) \(label.replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "\n", with: ""))\n"
    }

    /// Try to take the exclusive lease. `.failure` carries a human-readable
    /// reason when another instance (or another lease object in this
    /// process) already holds it.
    ///
    /// `plainFileOnly` (the Telegram pairing session of the host contract):
    /// the lock file is opened without following a link and without waiting
    /// (a FIFO), and one with another name (a hard link) or of another kind
    /// is refused before anything is written to it.
    static func acquire(label: String = "instance", plainFileOnly: Bool = false) -> Result<InstanceLease, LeaseError> {
        lock.write()
        defer { lock.unlock() }
        if heldInProcess {
            return .failure(LeaseError("this process already holds the Briglia instance lease (\(label)) — release it before acquiring again"))
        }
        let url = lockURL
        let fd = plainFileOnly ? openPlain(url) : open(url.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            var failure = LeaseError("cannot open \(url.path): \(String(cString: strerror(errno)))")
            failure.storage = true
            return .failure(failure)
        }
        if plainFileOnly {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                close(fd)
                var failure = LeaseError("\(url.path) is not a plain file of its own (a link, or a file with another name); it is left alone")
                failure.storage = true
                return .failure(failure)
            }
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let held = errno == EWOULDBLOCK
            // Best-effort: report the holder's pid recorded at acquire time.
            var holder = ""
            var buf = [UInt8](repeating: 0, count: 32)
            let n = pread(fd, &buf, buf.count, 0)
            if n > 0, let text = String(bytes: buf[0..<n], encoding: .utf8),
               let pid = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).first, !pid.isEmpty {
                holder = " (pid \(pid))"
            }
            close(fd)
            var failure = LeaseError("another Briglia instance\(holder) is already running — `briglia` chat and "
                + "`briglia daemon` share one conversation and one Telegram poller, so only "
                + "one can be active. Quit the other instance first.")
            failure.contended = held
            return .failure(failure)
        }
        // `<pid> <label>` (KEYLESS_WEB_AND_LIVE_MENU plan B.9): readers parse
        // the first token, so the old pid-only format still parses.
        let pid = holderLine(label)
        _ = ftruncate(fd, 0)
        _ = pid.withCString { write(fd, $0, strlen($0)) }
        // Close-on-exec, for two reasons: child processes (background bash,
        // language servers) must not inherit the fd — a lingering child would
        // keep the lock held after we exit and block the next `briglia` — and the
        // /upgrade self-restart re-execs in place, where the inherited lock
        // would deadlock the new image against its own predecessor.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        heldInProcess = true
        let lease = InstanceLease(fd: fd, label: label)
        current = lease
        return .success(lease)
    }

    /// The pairing session's open of the lock file: never through a link,
    /// never waiting (a FIFO). A file it makes (exclusively, so that it is
    /// known to be new) is set to 0600 whatever the umask, so that every
    /// later start can open it; an existing file is opened as it is. -1 with
    /// `errno` set when it cannot be opened.
    private static func openPlain(_ url: URL) -> Int32 {
        let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        if fd >= 0 {
            guard fchmod(fd, 0o600) == 0 else {
                let code = errno
                close(fd)
                errno = code
                return -1
            }
            return fd
        }
        guard errno == EEXIST else { return -1 }
        return open(url.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
    }

    /// The label the current holder wrote (`menu-pairing`, `daemon`, …), nil
    /// when absent or unreadable (pid-only files have no label).
    static func holderLabel(_ url: URL = InstanceLease.lockURL) -> String? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: 128)
        let n = pread(fd, &buf, buf.count, 0)
        guard n > 0, let text = String(bytes: buf[0..<n], encoding: .utf8) else { return nil }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
        return parts.count >= 2 ? String(parts[1]) : nil
    }

    /// Acquire with a bounded asynchronous wait (100 ms retries): startup
    /// grace and short commits (plan B.6). `.failure` after the wait.
    static func acquire(label: String, waitSeconds: Double,
                        plainFileOnly: Bool = false) async -> Result<InstanceLease, LeaseError> {
        let deadline = ProcessInfo.processInfo.systemUptime + waitSeconds
        while true {
            let result = acquire(label: label, plainFileOnly: plainFileOnly)
            if case .success = result { return result }
            if isHeldInThisProcess { return result }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return result }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Release the lease. Idempotent: a second call logs and does nothing.
    func release() {
        Self.lock.write()
        defer { Self.lock.unlock() }
        guard held else {
            FileHandle.standardError.write(Data("[InstanceLease] release() called twice (\(label))\n".utf8))
            return
        }
        held = false
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
        Self.heldInProcess = false
        Self.current = nil
    }

    deinit {
        // Order is the contract: release, THEN log, THEN assert. A debug
        // trap before the release would strand the lock until exit.
        if held {
            release()
            let line = "[InstanceLease] lease dropped without release (\(label)) — released by the fallback; this is a bug"
            FileHandle.standardError.write(Data((line + "\n").utf8))
            Self.onUnexpectedDrop?(label)
            if Self.assertOnUnexpectedDrop { assertionFailure(line) }
        }
    }
}
