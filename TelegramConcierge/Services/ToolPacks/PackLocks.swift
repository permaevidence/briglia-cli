import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Store locks (§4.1)
//
// Fixed order everywhere: install lock → `<gen>.use` → `<gen>.lsreg`.
// A holder of `.use` never takes an install lock.

/// An flock held on one open file description. Closing the descriptor
/// releases it (`release()` or deinit).
final class PackFlock {
    private(set) var fd: Int32
    let path: String
    fileprivate init(fd: Int32, path: String) { self.fd = fd; self.path = path }
    func release() { if fd >= 0 { close(fd); fd = -1 } }
    deinit { release() }

    enum Mode { case shared, exclusive }
    enum Outcome { case locked(PackFlock), busy, absent, failed(String) }

    /// Opens a lock file (creating it 0600 when `create`) and takes the lock,
    /// waiting at most `timeout` (0 = one non-blocking try). A symlink or a
    /// non-regular file is refused. `inheritable` leaves the descriptor open
    /// across exec (the `__pack-run` path of M1c); everything else is
    /// close-on-exec, so workers never hold an install lock.
    static func take(_ url: URL, mode: Mode, create: Bool, timeout: TimeInterval = 0,
                     inheritable: Bool = false) -> Outcome {
        do { try PackFS.contain(url) } catch { return .failed("\(error)") }
        var flags = (create ? (O_CREAT | O_RDWR) : O_RDONLY) | O_NOFOLLOW
        if !inheritable { flags |= O_CLOEXEC }
        let fd = open(url.path, flags, 0o600)
        guard fd >= 0 else {
            if errno == ENOENT { return .absent }
            return .failed("cannot open \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd); return .failed("\(url.lastPathComponent) is not a regular file")
        }
        let op = (mode == .shared ? LOCK_SH : LOCK_EX) | LOCK_NB
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, op) != 0 {
            let e = errno
            guard e == EWOULDBLOCK || e == EINTR else {
                close(fd); return .failed("flock \(url.lastPathComponent): \(String(cString: strerror(e)))")
            }
            if Date() >= deadline { close(fd); return .busy }
            usleep(20_000)
        }
        return .locked(PackFlock(fd: fd, path: url.path))
    }
}

/// The per-pin install lock (`<version>-<pin32>.lock`). Functions that change
/// a pin's generations take this token, so they cannot run without it.
final class PackInstallLock {
    let ref: PackPinRef
    private let lock: PackFlock
    private init(ref: PackPinRef, lock: PackFlock) { self.ref = ref; self.lock = lock }

    var isHeld: Bool { lock.fd >= 0 }
    /// For the close-on-exec check of the selftest.
    var descriptor: Int32 { lock.fd }
    func release() { lock.release() }

    enum Outcome { case acquired(PackInstallLock), busy, failed(String) }

    static func acquire(_ ref: PackPinRef, timeout: TimeInterval = 0) -> Outcome {
        do { try PackFS.ensureDir(PackStorePaths.packDir(ref.pack)) } catch { return .failed("\(error)") }
        switch PackFlock.take(PackStorePaths.pinFile(ref, "lock"), mode: .exclusive, create: true, timeout: timeout) {
        case .locked(let f): return .acquired(PackInstallLock(ref: ref, lock: f))
        case .busy: return .busy
        case .absent: return .failed("the install lock could not be created")
        case .failed(let why): return .failed(why)
        }
    }

    /// Guards every lock-requiring operation: the token must be live and
    /// belong to the pin the operation names.
    func require(_ other: PackPinRef) throws {
        guard isHeld else { throw PackStoreError("the install lock of \(ref.stem) is no longer held") }
        guard other == ref else { throw PackStoreError("install lock \(ref.stem) does not cover \(other.pack)/\(other.stem)") }
    }
}
