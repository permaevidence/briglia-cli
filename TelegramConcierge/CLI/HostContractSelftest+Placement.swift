import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The lock beside the installed program, for those who only need the
/// program to stay: in a folder of the user's own, and in one where the user
/// may not write, as after an installation with `sudo`.
enum HostContractPlacement {
    private static let name = InstallPlacementLock.fileName

    static func run(_ log: HostCheckLog) {
        let base = URL(fileURLWithPath: HostContractRoles.labTemporary).resolvingSymlinksInPath()
            .appendingPathComponent("placement-\(UUID().uuidString.prefix(8))")
        var folders: [URL] = []
        defer {
            for folder in folders { chmod(folder.path, 0o755) }
            try? FileManager.default.removeItem(at: base)
        }
        /// A program's folder. `make` puts something at the lock file's name.
        func folder(writable: Bool, _ make: (String) -> Void = { _ in }) -> URL {
            let folder = base.appendingPathComponent("f\(folders.count)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            make(folder.appendingPathComponent(name).path)
            chmod(folder.path, writable ? 0o755 : 0o555)
            folders.append(folder)
            return folder
        }
        func file(_ mode: mode_t) -> (String) -> Void {
            { path in
                close(open(path, O_WRONLY | O_CREAT, 0o600))
                chmod(path, mode)
            }
        }
        func inode(_ url: URL) -> String {
            var info = stat()
            return lstat(url.path, &info) == 0 ? "\(info.st_dev).\(info.st_ino)" : "missing"
        }
        /// Whether an installer that holds the lock file keeps readers away,
        /// and the other way round.
        func excludes(_ folder: URL) -> Bool {
            let fd = open(folder.appendingPathComponent(name).path, O_RDONLY)
            defer { close(fd) }
            guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0,
                  case .busy = UpgradeFiles.holdInstallation(in: folder), flock(fd, LOCK_UN) == 0,
                  case .acquired(let reader) = UpgradeFiles.holdInstallation(in: folder) else { return false }
            defer { reader.release() }
            return flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
        }
        /// Two readers at once, on this inode. Nobody holds it afterwards.
        func holds(_ expected: URL, in folder: URL) -> Bool {
            guard case .acquired(let one) = UpgradeFiles.holdInstallation(in: folder),
                  case .acquired(let two) = UpgradeFiles.holdInstallation(in: folder) else { return false }
            let held = try? UpgradeFiles.heldInstallation(in: folder)
            let good = one.verifyName() && two.verifyName() && held == inode(expected)
            one.release()
            two.release()
            do { return try good && UpgradeFiles.heldInstallation(in: folder) == nil } catch { return false }
        }
        func refuses(_ folder: URL) -> Bool {
            guard case .failed = UpgradeFiles.holdInstallation(in: folder) else { return false }
            do { _ = try UpgradeFiles.heldInstallation(in: folder) } catch { return true }
            return false
        }
        /// Everything at the lock file's name that is no lock file.
        func wrong(writable: Bool) -> [Bool] {
            let other = base.appendingPathComponent("other")
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            file(0o644)(other.path)
            let things: [(String) -> Void] = [{ _ = symlink(other.path, $0) }, { _ = link(other.path, $0) },
                                              { _ = mkfifo($0, 0o644) }, { _ = mkfifo($0, 0) }, { _ = mkdir($0, 0o755) }]
            return things.map { refuses(folder(writable: writable, $0)) }
        }
        func replaced(writable: Bool) -> [Bool] {
            let place = folder(writable: writable)
            guard case .acquired(let reader) = UpgradeFiles.holdInstallation(in: place) else { return [false] }
            defer { reader.release() }
            let before = reader.verifyName(), aside = base.appendingPathComponent("aside-\(writable)")
            guard rename(place.path, aside.path) == 0 else { return [before, false] }
            defer {
                chmod(place.path, 0o755)
                try? FileManager.default.removeItem(at: place)
                _ = rename(aside.path, place.path)
            }
            guard mkdir(place.path, 0o755) == 0 else { return [before, false] }
            return [before, !reader.verifyName()]
        }

        let own = folder(writable: true)
        let made = holds(own.appendingPathComponent(name), in: own)
        var info = stat()
        let mode = stat(own.appendingPathComponent(name).path, &info) == 0 ? info.st_mode & 0o777 : 0
        log.check("PL1 in a folder of the user's own the lock file is made, private, and held", made && mode == 0o600 && excludes(own), "\(made) \(mode)")
        let installed = folder(writable: true, file(0o644))
        log.check("PL2 the installer's lock file, which others may read, is held and seen as held",
                  holds(installed.appendingPathComponent(name), in: installed) && excludes(installed))
        let refused = wrong(writable: true)
        log.check("PL3 a link, a file with two names, a pipe or a folder at that name is refused", !refused.contains(false), "\(refused)")
        log.check("PL4 a reader notices that the program's folder was replaced", replaced(writable: true) == [true, true])

        guard geteuid() != 0 else {
            print("– PL5 to PL9 (a folder where the user may not write): NOT CHECKED AS ROOT, who may write everywhere")
            return
        }
        let bare = folder(writable: false)
        let held = holds(bare, in: bare)
        log.check("PL5 where the user may not write and there is no lock file, the folder itself is held, and nothing is made",
                  held && (try? FileManager.default.contentsOfDirectory(atPath: bare.path)) == [], "\(held)")
        let readable = folder(writable: false, file(0o444))
        log.check("PL6 there, a lock file that can be read is held itself, and its holder keeps readers away",
                  holds(readable.appendingPathComponent(name), in: readable) && excludes(readable))
        let hidden = folder(writable: false, file(0o000))
        log.check("PL7 there, the folder is held instead of a lock file that cannot be read", holds(hidden, in: hidden))
        let faults = wrong(writable: false)
        log.check("PL8 there too, a link, a file with two names, a pipe or a folder at that name is refused", !faults.contains(false), "\(faults)")
        let away = replaced(writable: false)
        log.check("PL9 there too, a reader notices that the program's folder was replaced", away == [true, true], "\(away)")
    }
}
