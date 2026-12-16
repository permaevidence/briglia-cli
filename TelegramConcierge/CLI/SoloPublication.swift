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
        let base = live ? UpgradeIntentStore.live.root : root.deletingLastPathComponent()
        if create, !FileManager.default.fileExists(atPath: base.path) {
            try PrivateStorage.ensureDirectory(base, mode: 0o700)
        }
        let fd = open(base.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT && !create { throw Missing.directory }
            throw UpgradeRefusal.unreadable
        }
        let parent = HostDir(descriptor: fd) {
            var named = stat(), held = stat()
            return lstat(base.path, &named) == 0 && fstat(fd, &held) == 0
                && HostDir.FileIdentity(named) == HostDir.FileIdentity(held)
                && (!live || UpgradeIntentStore.live.sameDataRoot)
        }
        var dir = parent
        for name in (live ? ["machine", "upgrade"] : [root.lastPathComponent]) + (ack ? ["ack"] : []) {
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

    fileprivate static func take(_ url: URL, in dir: HostDir, waitSeconds: Double,
                                 create: Bool, shared: Bool) -> ProfileFileLock.Outcome {
        let result = dir.lockOutcome(url.lastPathComponent, waitSeconds: waitSeconds, create: create, shared: shared)
        if case .acquired(let lock) = result {
            lock.verifyName = { [fd = lock.fd] in
                var held = stat(), named = stat()
                return dir.stillNamed() && fstat(fd, &held) == 0 && held.st_nlink == 1
                    && fstatat(dir.descriptor, url.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0
                    && HostDir.FileIdentity(held) == HostDir.FileIdentity(named)
            }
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
        guard case .acquired(let exclusive) = UpgradeFiles.take(enrollmentPath) else { throw UpgradeRefusal.busy }
        switch UpgradeIntentStore.live.read(now: Int(Date().timeIntervalSince1970)) {
        case .absent: break
        case .value(let view):
            if let record = view.active, record.cliReady, !record.pending, record.steps.first?.state != .waiting { throw UpgradeRefusal.busy }
        default: throw UpgradeRefusal.unreadable
        }
        return exclusive
    }
}
