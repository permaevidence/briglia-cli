import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Test seams (development builds only; §11.2)

/// Every `BRIGLIA_PACK_TEST_*` variable is ignored unless the binary's
/// version ends in `-dev`. The release-configuration check (§11.2) calls
/// `honoured(version:)` with a release version.
enum PackSeams {
    static func honoured(version: String) -> Bool { version.hasSuffix("-dev") }
    static var isDev: Bool { honoured(version: adaCLIVersion) }

    static func env(_ key: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                    version: String = adaCLIVersion) -> String? {
        guard honoured(version: version), key.hasPrefix("BRIGLIA_PACK_TEST_") else { return nil }
        let v = environment[key]
        return (v?.isEmpty == false) ? v : nil
    }

    /// `BRIGLIA_PACK_TEST_CRASH=<point>` SIGKILLs this process at the named
    /// point (crash-recovery selftests).
    static func crash(_ point: String) {
        guard env("BRIGLIA_PACK_TEST_CRASH") == point else { return }
        kill(getpid(), SIGKILL)
        while true { sleep(10) }
    }

    /// `BRIGLIA_PACK_TEST_PAUSE=<point>:<file>` writes `<file>.reached` at
    /// the named point, then waits (at most 60 s) until `<file>` exists.
    static func pause(_ point: String) {
        guard let v = env("BRIGLIA_PACK_TEST_PAUSE"), let colon = v.firstIndex(of: ":"), v[..<colon] == point else { return }
        let file = String(v[v.index(after: colon)...])
        FileManager.default.createFile(atPath: file + ".reached", contents: Data())
        let end = Date().addingTimeInterval(60)
        while Date() < end && !FileManager.default.fileExists(atPath: file) { usleep(50_000) }
    }
}

struct PackStoreError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    var errorDescription: String? { description }
    init(_ d: String) { description = d }
}

// MARK: - Layout (§4.1)

/// `$XDG_DATA_HOME/briglia-packs/`, one root per OS user, outside every
/// profile root and shared by all assistants.
enum PackStorePaths {
    nonisolated(unsafe) static var rootOverride: URL?
    static var root: URL {
        rootOverride ?? StoragePaths.resolveDataRoot(productDirName: "briglia-packs")
    }

    static func packDir(_ pack: String) -> URL { root.appendingPathComponent(pack, isDirectory: true) }

    /// `<pack>/<version>-<pin32>-g<N>`: the payload, never moved or renamed.
    static func genName(_ ref: PackPinRef, _ n: Int) -> String { "\(ref.stem)-g\(n)" }
    static func genDir(_ ref: PackPinRef, _ n: Int) -> URL {
        packDir(ref.pack).appendingPathComponent(genName(ref, n), isDirectory: true)
    }
    /// `<pack>/<version>-<pin32>-g<N>.<suffix>`: complete, retired, removing,
    /// use, lsreg, lsreg-dirty, lsreg.d (beside the payload, never inside it).
    static func genSidecar(_ ref: PackPinRef, _ n: Int, _ suffix: String) -> URL {
        packDir(ref.pack).appendingPathComponent("\(genName(ref, n)).\(suffix)")
    }
    /// `<pack>/<version>-<pin32>.<suffix>`: generation, lock, attempt.json,
    /// cancel.lock, cancel.d, refused, progress.
    static func pinFile(_ ref: PackPinRef, _ suffix: String) -> URL {
        packDir(ref.pack).appendingPathComponent("\(ref.stem).\(suffix)")
    }

    static var pinnedDir: URL { root.appendingPathComponent("pinned", isDirectory: true) }
    static var derivedDir: URL { root.appendingPathComponent("derived", isDirectory: true) }
    static var reservationsDir: URL { root.appendingPathComponent("reservations", isDirectory: true) }
    static var reservationsLock: URL { root.appendingPathComponent("reservations.lock") }
    static var tmpDir: URL { root.appendingPathComponent("tmp", isDirectory: true) }

    /// Generation folder names parse back to (version, pin32, N); anything
    /// else in a pack folder is not a generation.
    struct ParsedGen: Equatable { var version: String; var pin32: String; var generation: Int }
    static func parseGeneration(_ name: String) -> ParsedGen? {
        guard let gRange = name.range(of: "-g", options: .backwards) else { return nil }
        let nText = name[gRange.upperBound...]
        guard !nText.isEmpty, nText.count <= 9, nText.allSatisfy({ $0.isASCII && $0.isNumber }),
              nText.first != "0", let n = Int(nText) else { return nil }
        let head = name[..<gRange.lowerBound]
        guard let dash = head.range(of: "-", options: .backwards) else { return nil }
        let pin32 = String(head[dash.upperBound...])
        let version = String(head[..<dash.lowerBound])
        guard pin32.count == 32, pin32.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
              PackPin.validVersion(version) else { return nil }
        return ParsedGen(version: version, pin32: pin32, generation: n)
    }
}

// MARK: - File helpers (contained in the store root)

enum PackFS {
    /// Lexical containment under the store root; every existing entry
    /// between the root and `url` must be a real directory. The final entry
    /// may be a directory, a regular file or absent (never a link, a device,
    /// a FIFO or a socket). The root itself may be a symlink (a relocated
    /// store).
    static func contain(_ url: URL) throws {
        var root = PackStorePaths.root.path
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        let path = url.path
        guard path.hasPrefix(root + "/") else { throw PackStoreError("\(path) is outside the pack store") }
        let parts = path.dropFirst(root.count + 1).split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { throw PackStoreError("\(path): unexpected path form") }
        var cur = root
        for (i, part) in parts.enumerated() {
            cur += "/" + part
            let k = RuntimeFS.kind(cur)
            if k == .absent { return }
            if i == parts.count - 1 {
                guard k == .directory || k == .regular else {
                    throw PackStoreError("\(cur) is a \(k) where the pack store expects its own file (refusing to follow it)")
                }
                return
            }
            guard k == .directory else { throw PackStoreError("\(cur) is a \(k), not a directory: refusing a redirect out of the pack store") }
        }
    }

    /// Creates the root (0700) the first time, with the Spotlight and Time
    /// Machine exclusions of §4.6 (everything in it can be downloaded again).
    static func ensureRoot() throws {
        let root = PackStorePaths.root
        try PrivateStorage.ensureDirectory(root)
        let marker = root.appendingPathComponent(".metadata_never_index")
        if RuntimeFS.kind(marker.path) == .absent {
            try PrivateStorage.writeAtomically(Data(), to: marker, mode: 0o600)
            #if os(macOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true      // sticky xattr, no admin rights
            var r = root
            try? r.setResourceValues(values)
            #endif
        }
    }

    static func ensureDir(_ url: URL) throws {
        try ensureRoot()
        try contain(url)
        try PrivateStorage.ensureDirectory(url)
        try contain(url)
        guard RuntimeFS.kind(url.path) == .directory else { throw PackStoreError("\(url.path) is not a directory") }
    }

    /// Durable write: temp file, fsync, rename, directory fsync.
    static func write(_ data: Data, to url: URL) throws {
        try ensureDir(url.deletingLastPathComponent())
        try contain(url)
        try PrivateStorage.writeAtomically(data, to: url, mode: 0o600)
    }

    static func writeJSON<T: Encodable>(_ value: T, _ url: URL) throws {
        try write(try RuntimeFS.encoder.encode(value), to: url)
    }

    static func readJSON<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T? {
        try contain(url)
        return try RuntimeFS.readJSON(type, url)
    }

    /// Checked unlink + directory fsync; an absent file is fine.
    static func unlinkFile(_ url: URL) throws {
        try contain(url)
        if unlink(url.path) != 0 {
            guard errno == ENOENT else {
                throw PackStoreError("could not remove \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            return
        }
        try PrivateStorage.fsyncDirectory(url.deletingLastPathComponent().path)
    }

    static func names(in dir: URL) -> [String] {
        switch RuntimeFS.kind(dir.path) {
        case .directory: break
        case .symlink:
            // Only the store root itself may be a link (a relocated store);
            // every entry below it must be a real directory.
            var isDir: ObjCBool = false
            guard dir.standardizedFileURL.path == PackStorePaths.root.standardizedFileURL.path,
                  FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return [] }
        default: return []
        }
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    /// Walks a tree without following links: `visit(path, lstat)` for the
    /// root and every entry below it (directories before their contents).
    static func walk(_ root: String, _ visit: (String, stat) throws -> Void) throws {
        var st = stat()
        guard lstat(root, &st) == 0 else {
            if errno == ENOENT { return }
            throw PackStoreError("could not inspect \(root): \(String(cString: strerror(errno)))")
        }
        try visit(root, st)
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return }
        let entries: [String]
        do { entries = try FileManager.default.contentsOfDirectory(atPath: root) } catch {
            throw PackStoreError("could not list \(root): \(error.localizedDescription)")
        }
        for name in entries.sorted() { try walk(root + "/" + name, visit) }
    }

    /// `chmod -R a-w` on a payload (§4.2 step 5); links carry no mode.
    static func makeReadOnly(_ url: URL) throws {
        try contain(url)
        var paths: [(String, mode_t)] = []
        try walk(url.path) { p, st in
            if (st.st_mode & S_IFMT) != S_IFLNK { paths.append((p, st.st_mode)) }
        }
        // Children first, so a directory loses its write bit last.
        for (p, mode) in paths.reversed() where mode & 0o222 != 0 {
            guard chmod(p, mode & 0o7555) == 0 else { throw PackStoreError("could not make \(p) read-only: \(String(cString: strerror(errno)))") }
        }
    }

    /// Restores `u+w` (and `u+x` on directories) top-down, then deletes the
    /// tree without following links; then fsyncs the parent.
    static func removeTree(_ url: URL, contained: Bool = true) throws {
        guard RuntimeFS.kind(url.path) != .absent else { return }
        // `contained: false` only for the official-app staging folder
        // outside the store (§26.3), whose caller checks its own root.
        if contained { try contain(url) }
        // Top-down: a directory must be writable before its entries can be
        // listed safely and deleted.
        func restore(_ path: String) throws {
            var st = stat()
            guard lstat(path, &st) == 0 else { return }
            let t = st.st_mode & S_IFMT
            if t == S_IFLNK { return }
            let want: mode_t = t == S_IFDIR ? (st.st_mode | 0o700) : (st.st_mode | 0o200)
            if want != st.st_mode, chmod(path, want & 0o7777) != 0 {
                throw PackStoreError("could not restore write access to \(path): \(String(cString: strerror(errno)))")
            }
            guard t == S_IFDIR else { return }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                try restore(path + "/" + name)
            }
        }
        try restore(url.path)
        // Post-order: entries first (links are unlinked, never followed),
        // then each directory.
        var deleted = 0
        func delete(_ path: String) throws {
            var st = stat()
            guard lstat(path, &st) == 0 else { return }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                for name in ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted() {
                    try delete(path + "/" + name)
                }
                guard rmdir(path) == 0 || errno == ENOENT else {
                    throw PackStoreError("could not delete \(path): \(String(cString: strerror(errno)))")
                }
            } else {
                guard unlink(path) == 0 || errno == ENOENT else {
                    throw PackStoreError("could not delete \(path): \(String(cString: strerror(errno)))")
                }
            }
            deleted += 1
            if deleted == 1 { PackSeams.crash("mid-payload-delete") }
        }
        try delete(url.path)
        try PrivateStorage.fsyncDirectory(url.deletingLastPathComponent().path)
    }

    /// Bytes a tree occupies on disk (allocated blocks, links not followed).
    static func diskBytes(_ url: URL) -> Int64 {
        var total: Int64 = 0
        try? walk(url.path) { _, st in total += Int64(st.st_blocks) * 512 }
        return total
    }

    /// Free bytes for an unprivileged writer on the store's volume.
    static func freeBytes() -> Int64? {
        if let forced = PackSeams.env("BRIGLIA_PACK_TEST_FREE_BYTES"), let v = Int64(forced) { return v }
        var probe = PackStorePaths.root.path
        while RuntimeFS.kind(probe) == .absent {
            let parent = (probe as NSString).deletingLastPathComponent
            if parent == probe || parent.isEmpty { break }
            probe = parent
        }
        var s = statvfs()
        guard statvfs(probe, &s) == 0 else { return nil }
        return Int64(s.f_bavail) * Int64(s.f_frsize)
    }
}
