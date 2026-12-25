import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Anchor both the barrier and its locks at the same default data root
/// as the intents. The acknowledged member names are single components.
enum UpgradeFiles {
    enum Missing: Error { case directory }
    static func folder(_ url: URL, create: Bool) throws -> HostDir {
        let ack = url.lastPathComponent == "ack"
        let root = ack ? url.deletingLastPathComponent() : url
        let live = root.path == UpgradeBarrier.Paths.live.root.path
        let own = [MachinePaths.sharedRoot(), MachinePaths.defaultDataRoot()].contains { $0.path == root.path }
        let base = live ? UpgradeIntentStore.live.root : own ? root : root.deletingLastPathComponent()
        if create, !FileManager.default.fileExists(atPath: base.path) {
            try PrivateStorage.ensureDirectory(base, mode: 0o700)
        }
        guard let parent = HostDir.root(base, while: { !live || UpgradeIntentStore.live.sameDataRoot }) else {
            if errno == ENOENT && !create { throw Missing.directory }
            throw UpgradeRefusal.unreadable
        }
        var dir = parent
        for name in (live ? ["machine", "upgrade"] : own ? [] : [root.lastPathComponent]) + (ack ? ["ack"] : []) {
            if !create {
                var info = stat()
                if fstatat(dir.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                    throw Missing.directory
                }
            }
            dir = try UpgradeIntentStore.live.child(dir, name, create: create)
        }
        guard dir.stillNamed() else { throw UpgradeRefusal.unreadable }
        dir.requireSingleLink = true
        return dir
    }

    static func take(_ url: URL, shared: Bool = false, waitSeconds: Double = 0) -> ProfileFileLock.Outcome {
        do {
            let dir = try folder(url.deletingLastPathComponent(), create: true)
            return take(url, in: dir, waitSeconds: waitSeconds, create: true, shared: shared)
        } catch { return .failed("Cannot open the update folder safely.") }
    }

    /// Readers of the installed pair exclude installer and host placement
    /// on the very same inode, including while launching the init child.
    static func holdInstallation(in folder: URL = UpgradeService.installDir) -> ProfileFileLock.Outcome {
        guard let dir = installation(folder) else { return .failed("cannot open the installation folder") }
        if let name = foreignPlacement(in: dir) { return lock(name, LOCK_SH, in: dir) }
        return take(folder.appendingPathComponent(InstallPlacementLock.fileName), in: dir,
                    waitSeconds: 0, create: true, shared: true)
    }

    /// The inode that `holdInstallation` locks, or nil while nobody holds
    /// it. The lock file is not private: the installer makes it readable.
    static func heldInstallation(in folder: URL = UpgradeService.installDir) throws -> String? {
        guard let dir = installation(folder) else { throw UpgradeRefusal.unreadable }
        let name = foreignPlacement(in: dir) ?? InstallPlacementLock.fileName
        var info = stat()
        switch lock(name, LOCK_EX, in: dir) {
        case .acquired: return nil
        case .busy where fstatat(dir.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0: return "\(info.st_dev).\(info.st_ino)"
        default: throw UpgradeRefusal.unreadable
        }
    }

    private static func installation(_ folder: URL) -> HostDir? {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        return HostDir(descriptor: fd) {
            var held = stat(), named = stat()
            return fstat(fd, &held) == 0 && lstat(folder.path, &named) == 0
                && HostDir.FileIdentity(held) == HostDir.FileIdentity(named)
        }
    }

    /// Whoever may not write in the folder (a `sudo` installation) cannot
    /// make or open the lock file as usual. The installer places there
    /// without the lock. So the file is locked if it can be read, for
    /// whoever does hold it, and otherwise the folder itself. Nil: the usual
    /// way, which also refuses every other fault.
    private static func foreignPlacement(in dir: HostDir) -> String? {
        let rights = [EACCES, EPERM, EROFS], file = InstallPlacementLock.fileName
        guard faccessat(dir.descriptor, ".", W_OK, 0) != 0, rights.contains(errno) else { return nil }
        for access in [O_RDWR, O_RDONLY] {
            let fd = openat(dir.descriptor, file, access | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd >= 0 { close(fd); return access == O_RDWR ? nil : file }
            if errno == ENOENT { return "." }
            guard rights.contains(errno) else { return nil }
        }
        var info = stat()
        return fstatat(dir.descriptor, file, &info, AT_SYMLINK_NOFOLLOW) == 0
            && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 ? "." : nil
    }

    private static func lock(_ name: String, _ kind: Int32, in dir: HostDir) -> ProfileFileLock.Outcome {
        let fd = openat(dir.descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .failed("cannot open lock") }
        let lock = ProfileFileLock.adopting(fd, path: name)
        lock.verifyName = { still(fd, name, in: dir) }
        let taken = flock(fd, kind | LOCK_NB) == 0, busy = !taken && errno == EWOULDBLOCK
        guard lock.verifyName() else { return .failed("update lock changed") }
        return taken ? .acquired(lock) : busy ? .busy : .failed("cannot take lock")
    }

    /// The open file still has this name in the folder, and the folder its
    /// own. `.` is the folder itself.
    private static func still(_ fd: Int32, _ name: String, in dir: HostDir) -> Bool {
        var held = stat(), named = stat()
        return dir.stillNamed() && fstat(fd, &held) == 0
            && (name == "." || (held.st_mode & S_IFMT == S_IFREG && held.st_nlink == 1))
            && fstatat(dir.descriptor, name, &named, AT_SYMLINK_NOFOLLOW) == 0
            && HostDir.FileIdentity(held) == HostDir.FileIdentity(named)
    }

    static func take(_ url: URL, in dir: HostDir, waitSeconds: Double,
                                 create: Bool, shared: Bool) -> ProfileFileLock.Outcome {
        let result = dir.lockOutcome(url.lastPathComponent, waitSeconds: waitSeconds, create: create, shared: shared)
        if case .acquired(let lock) = result {
            lock.verifyName = { [fd = lock.fd] in still(fd, url.lastPathComponent, in: dir) }
            guard lock.verifyName() else { lock.release(); return .failed("update lock changed") }
        }
        return result
    }

    static func remove(_ url: URL) throws {
        let dir = try folder(url.deletingLastPathComponent(), create: false)
        try dir.remove(url.lastPathComponent)
    }
}

enum SoloPublication {
    static var path: URL { UpgradeBarrier.Paths.live.root.appendingPathComponent("publication.lock") }
    // Both first enrollment and publication need exclusive access here.
    // Only publication also excludes sessions using the installed pair.
    private static var enrollmentPath: URL { UpgradeBarrier.Paths.live.root.appendingPathComponent("enrollment.lock") }
    nonisolated(unsafe) private static var session: ProfileFileLock?

    static func enter() -> Bool {
        if let session { return session.verifyName() }
        guard case .acquired(let lock) = UpgradeFiles.take(path, shared: true) else { return false }
        session = lock
        return true
    }

    /// Only confirmed absence permits a solo diagnostic without a lock.
    /// An existing lock must pass normal shared admission in the same
    /// directory, without recreating anything that disappears.
    static func enterDiagnostic() -> Bool {
        if let session { return session.verifyName() }
        let dir: HostDir
        do {
            dir = try UpgradeFiles.folder(path.deletingLastPathComponent(), create: false)
        } catch UpgradeFiles.Missing.directory { return true }
        catch { return false }
        var info = stat()
        if fstatat(dir.descriptor, path.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT && dir.stillNamed()
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              case .acquired(let lock) = UpgradeFiles.take(path, in: dir, waitSeconds: 0, create: false, shared: true)
        else { return false }
        session = lock
        return true
    }

    /// Convert our own shared admission, never drop the instance lease.
    /// flock conversion can relinquish SH even on EWOULDBLOCK. Restore
    /// it before allowing this session to resume.
    final class Exclusive {
        private let enrollmentLock: ProfileFileLock
        private let held: ProfileFileLock
        private let convert: Bool
        convenience init?() {
            try? self.init(session: SoloPublication.session)
        }

        private static func acquire(_ url: URL) throws -> ProfileFileLock {
            switch UpgradeFiles.take(url) {
            case .acquired(let lock): return lock
            case .busy: throw UpgradeCoordinator.Reason.busy
            case .failed: throw UpgradeCoordinator.Reason.unwritable
            }
        }

        static func acquire() throws -> Exclusive {
            try Exclusive(session: SoloPublication.session)
        }

        private init(session: ProfileFileLock?) throws {
            enrollmentLock = try Self.acquire(enrollmentPath)
            if let session {
                guard session.verifyName() else { throw UpgradeCoordinator.Reason.trust }
                guard flock(session.fd, LOCK_EX | LOCK_NB) == 0 else {
                    let busy = errno == EWOULDBLOCK || errno == EINTR
                    Self.restore(session)
                    throw busy ? UpgradeCoordinator.Reason.busy : UpgradeCoordinator.Reason.unwritable
                }
                held = session
                convert = true
            } else {
                held = try Self.acquire(path)
                convert = false
            }
        }
        func verifyName() -> Bool { enrollmentLock.verifyName() && held.verifyName() }
        static func restore(_ lock: ProfileFileLock) {
            while flock(lock.fd, LOCK_SH) != 0 {
                if errno != EINTR { MemberEntry.fail(UpgradeBarrier.updatingMessage, code: 75) }
            }
            if !lock.verifyName() { MemberEntry.fail(UpgradeBarrier.updatingMessage, code: 75) }
        }
        deinit {
            if convert { Self.restore(held) } else { held.release() }
        }
    }

    static func enrollment() throws -> ProfileFileLock {
        let exclusive: ProfileFileLock
        switch UpgradeFiles.take(enrollmentPath) {
        case .acquired(let lock): exclusive = lock
        case .busy: throw UpgradeRefusal.busy
        case .failed: throw UpgradeRefusal.unreadable
        }
        try checkEnrollment()
        return exclusive
    }

    static var admitted: Bool { session?.verifyName() == true }

    static func checkEnrollment() throws {
        switch UpgradeIntentStore.live.read(now: Int(Date().timeIntervalSince1970)) {
        case .absent: break
        case .value(let view):
            if let record = view.active, record.decided || (record.cliReady && !record.pending && record.steps.first?.state != .waiting) {
                throw UpgradeRefusal.busy
            }
        case .busy: throw UpgradeRefusal.busy
        default: throw UpgradeRefusal.unreadable
        }
    }
}
