import BrigliaLink
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

extension PhoneChannelSelftest {
    enum ComputerPeer: String, CaseIterable {
        case control = "host-computer-control"
        case loopback = "host-computer-loopback"
        case decline = "host-computer-decline"
        case declineControl = "host-computer-decline-control"

        typealias Failure = PhonePrivateFile.Unknown
        typealias Store = PhoneOperationStore
        static let guardKey = "BRIGLIA_COMPUTER_LOOPBACK"

        static func selected(_ only: String?) -> Bool {
            // Only these four. Other groups may begin with the same words.
            only?.split(separator: ",").contains { Self(rawValue: String($0)) != nil } == true
        }

        func exact(_ argv: [String], image: String) -> Bool {
            argv.elementsEqual([image, "__phone-channel-selftest", "--only", rawValue], by: LinkText.same)
        }

        static func imageName(_ name: String) -> Bool {
            let prefix = "briglia-mw-p"
            return name.utf8.count == prefix.utf8.count + 14 && name.utf8.starts(with: prefix.utf8) &&
                LinkHex.decode(String(name.dropFirst(prefix.count)))?.count == 7
        }

        static func randomLeaf(_ name: String, prefix: String) -> Bool {
            let tail = name.utf8.dropFirst(prefix.utf8.count)
            return name.utf8.starts(with: prefix.utf8) && tail.count == 8 &&
                tail.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
        }

        // Two independent temporary roots, outer harness and inner invocation.
        // Never derive a destination from an offer, an option or a general home.
        static func scratch(_ temporary: String) -> String? {
            guard temporary.hasSuffix("/"), temporary.hasPrefix("/"), !temporary.utf8.contains(0) else { return nil }
            let root = String(temporary.dropLast())
            let parts = root.split(separator: "/").map(String.init)
            guard parts.count >= 3, LinkText.same(root, "/" + parts.joined(separator: "/")),
                  parts.suffix(2).allSatisfy({ randomLeaf($0, prefix: "briglia-iso4.") }),
                  !parts.contains("."), !parts.contains("..") else { return nil }
            let base = Array(parts.dropLast(2))
            #if os(macOS)
            guard base == ["private", "tmp"] ||
                (base.count == 6 && base.starts(with: ["private", "var", "folders"]) && base.last == "T")
            else { return nil }
            #else
            guard base == ["tmp"] else { return nil }
            #endif
            return root
        }

        static func matches(_ environment: [String: String], root: String, name: String) -> Bool {
            let home = root + "/home"
            var expected = [
                "HOME": home, "CFFIXED_USER_HOME": home, "PWD": home, "TMPDIR": root + "/",
                "BRIGLIA_RELEASE_TRUST_FILE": root + "/trust.json", Prefs.testSuitePrefixKey: name + "-",
                "BRIGLIA_BLOB_GUARD": "1", guardKey: "1"
            ]
            for leaf in ["config", "data", "state", "cache"] {
                expected["XDG_" + leaf.uppercased() + "_HOME"] = root + "/" + leaf
            }
            #if os(macOS)
            if environment["__CF_USER_TEXT_ENCODING"] != nil {
                expected["__CF_USER_TEXT_ENCODING"] = "0x\(String(getuid(), radix: 16, uppercase: true)):0:0"
            }
            #endif
            return environment.count == expected.count && environment.allSatisfy { key, value in
                key.utf8.allSatisfy { $0 < 128 } && expected[key]?.utf8.elementsEqual(value.utf8) == true
            }
        }

        static func regular(_ info: stat, mode: mode_t) -> Bool {
            info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 &&
                info.st_uid == geteuid() && info.st_mode & 0o7777 == mode
        }

        static func unchanged(_ entry: stat, stamp: String, size: Int) -> Bool {
            regular(entry, mode: 0o600) && entry.st_size == size && PhonePublicIdentity.fileStamp(entry) == stamp
        }

        static func physical(_ path: String) -> Bool {
            guard let resolved = realpath(path, nil) else { return false }
            defer { free(resolved) }
            return String(cString: resolved).utf8.elementsEqual(path.utf8)
        }

        static func named(_ fd: Int32, _ path: String) -> Bool {
            #if os(macOS)
            // A case-insensitive lookup is insufficient, even with no symlinks.
            var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
            let result = bytes.withUnsafeMutableBytes { fcntl(fd, F_GETPATH, $0.baseAddress!) }
            return result == 0 && String(cString: bytes).utf8.elementsEqual(path.utf8)
            #else
            var held = stat(), entry = stat()
            return fstat(fd, &held) == 0 && lstat(path, &entry) == 0 &&
                HostDir.FileIdentity(held) == HostDir.FileIdentity(entry)
            #endif
        }

        // Walk from / without initializing a store or resolving a profile
        // path to open a child. Each descriptor retains its parent.
        private static func child(_ parent: HostDir, _ leaf: String) throws -> HostDir {
            guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("/"), !leaf.utf8.contains(0),
                  let entry = try Store.info(leaf, in: parent), entry.st_mode & S_IFMT == S_IFDIR else { throw Failure() }
            let fd = openat(parent.descriptor, leaf, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { throw Failure() }
            let id = HostDir.FileIdentity(entry)
            let dir = HostDir(descriptor: fd) {
                var named = stat()
                return parent.stillNamed() && fstatat(parent.descriptor, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
                    HostDir.FileIdentity(named) == id
            }
            var held = stat()
            guard fstat(fd, &held) == 0, HostDir.FileIdentity(held) == id, dir.stillNamed() else { throw Failure() }
            return dir
        }

        private static func pinned(_ url: URL) throws -> HostDir {
            let fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw Failure() }
            var dir = HostDir(descriptor: fd)
            for leaf in url.path.split(separator: "/") { dir = try child(dir, String(leaf)) }
            try Store.privateDirectory(dir)
            guard named(dir.descriptor, url.path) else { throw Failure() }
            return dir
        }

        // One process. Keep the kernel image, its directory, the original
        // working directory and every component of each root pinned across waits.
        @MainActor final class Home {
            private let mode: ComputerPeer
            private let pid: pid_t
            private let start: String
            private let image: String
            private let name: String
            private let parent: HostDir
            private let executable: HostDir
            private let stamp: String
            private let roots: [String: HostDir]
            let root: String
            let stage: HostDir

            init(_ mode: ComputerPeer) throws {
                let env = ProcessInfo.processInfo.environment
                let pid = getpid()
                guard adaCLIVersion.hasSuffix("-dev"), getuid() != 0, getuid() == geteuid(), getgid() == getegid(),
                      env[guardKey] == "1", let temporary = env["TMPDIR"], let root = scratch(temporary),
                      let image = ProcessIdentity.executable(pid), let start = ProcessIdentity.startTime(pid),
                      mode.exact(CommandLine.arguments, image: image),
                      let name = image.split(separator: "/").last.map(String.init), imageName(name),
                      matches(env, root: root, name: name), AssistantProfile.isDefault,
                      AssistantControl.executableOverride == nil, BlobHTTP.networkGuard,
                      BlobHTTP.guardRefusals == 0, PhoneLinkService.productionLinksMade == 0 else { throw Failure() }

                let folder = URL(fileURLWithPath: image).deletingLastPathComponent()
                let base = URL(fileURLWithPath: root, isDirectory: true)
                guard LinkText.same(folder.path + "/" + name, image),
                      !image.hasPrefix(root + "/") else { throw Failure() }
                let parent = try pinned(folder)
                guard let info = try Store.info(name, in: parent), regular(info, mode: 0o700),
                      info.st_size > 0, physical(image) else { throw Failure() }
                let fd = openat(parent.descriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw Failure() }
                self.executable = HostDir(descriptor: fd)
                self.stamp = PhonePublicIdentity.fileStamp(info)
                self.mode = mode
                self.pid = pid
                self.start = start
                self.image = image
                self.name = name
                self.parent = parent
                self.root = root
                let outer = base.deletingLastPathComponent()
                let outerDirectory = try pinned(outer)
                self.stage = try child(outerDirectory, base.lastPathComponent)
                try Store.privateDirectory(stage)
                guard physical(root) else { throw Failure() }
                var roots = [outer.path: outerDirectory]
                for leaf in ["home", "config", "data", "state", "cache"] {
                    roots[root + "/" + leaf] = try child(stage, leaf)
                }
                self.roots = roots
                try verify()
                guard try Store.info("ComputerLoopback", in: stage) == nil else { throw Failure() }
            }

            func verify() throws {
                var info = stat()
                guard getpid() == pid, ProcessIdentity.startTime(pid) == start,
                      ProcessIdentity.executable(pid)?.utf8.elementsEqual(image.utf8) == true,
                      mode.exact(CommandLine.arguments, image: image),
                      LinkText.same(ProcessInfo.processInfo.processName, name),
                      LinkText.same(UpgradeService.executableURL.path, image),
                      matches(ProcessInfo.processInfo.environment, root: root, name: name),
                      LinkText.same(FileManager.default.currentDirectoryPath, root + "/home"),
                      fstat(executable.descriptor, &info) == 0, regular(info, mode: 0o700),
                      PhonePublicIdentity.fileStamp(info) == stamp,
                      named(executable.descriptor, image), named(stage.descriptor, root),
                      let entry = try Store.info(name, in: parent), regular(entry, mode: 0o700),
                      PhonePublicIdentity.fileStamp(entry) == stamp,
                      FirstAddAdmission.executableIdentity == HostDir.FileIdentity(info),
                      try Store.info("trust.json", in: stage) == nil,
                      LinkText.same(StoragePaths.configRoot.path, root + "/config/briglia"),
                      LinkText.same(StoragePaths.dataRoot.path, root + "/data/briglia") else { throw Failure() }
                try Store.privateDirectory(parent)
                try Store.privateDirectory(stage)
                for (path, dir) in roots {
                    try Store.privateDirectory(dir)
                    guard named(dir.descriptor, path) else { throw Failure() }
                    // The service checks a switch epoch under the default config root.
                    if path == root + "/config" || path == root + "/data" {
                        guard try Store.info("briglia", in: dir) == nil else { throw Failure() }
                    }
                }
            }
        }

        // mkdirat exclusively establishes the run's tree. Never adopt a
        // previous run. The coordinator owns disposal of the scratch disk.
        @MainActor final class Scratch {
            static let leaf = "ComputerLoopback.fixture"
            let home: Home
            let folder: HostDir
            let disk: HostDir
            let url: URL

            init(_ home: Home) throws {
                try home.verify()
                self.home = home
                let path = home.root + "/ComputerLoopback"
                guard mkdirat(home.stage.descriptor, "ComputerLoopback", 0o700) == 0 else { throw Failure() }
                folder = try child(home.stage, "ComputerLoopback")
                try Store.privateDirectory(folder)
                guard mkdirat(folder.descriptor, "link", 0o700) == 0 else { throw Failure() }
                disk = try child(folder, "link")
                url = URL(fileURLWithPath: path + "/link", isDirectory: true)
                guard physical(url.path), try Store.info(Self.leaf, in: folder) == nil else { throw Failure() }
                try verify()
            }

            func verify() throws {
                try home.verify()
                try Store.privateDirectory(folder)
                try Store.privateDirectory(disk)
                guard named(folder.descriptor, home.root + "/ComputerLoopback"), named(disk.descriptor, url.path)
                else { throw Failure() }
            }
        }

        @MainActor final class Fixture {
            private let scratch: Scratch
            private let file: HostDir
            private let bytes: Data
            private let stamp: String

            init(_ bytes: Data, in scratch: Scratch) throws {
                try scratch.verify()
                guard !bytes.isEmpty, bytes.count <= PairingOffer.maximumPayloadBytes else { throw Failure() }
                let fd = openat(scratch.folder.descriptor, Scratch.leaf,
                                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw Failure() }
                file = HostDir(descriptor: fd)
                self.scratch = scratch
                var info = stat()
                guard fstat(fd, &info) == 0, regular(info, mode: 0o600), info.st_size == 0,
                      let named = try Store.info(Scratch.leaf, in: scratch.folder),
                      HostDir.FileIdentity(named) == HostDir.FileIdentity(info) else { throw Failure() }
                let count = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in write(fd, raw.baseAddress!, raw.count) }
                guard fstat(fd, &info) == 0 else { throw Failure() }
                self.bytes = Data(bytes.prefix(max(0, count)))
                stamp = PhonePublicIdentity.fileStamp(info)
                do {
                    guard count == bytes.count, fsync(fd) == 0 else { throw Failure() }
                    try verify()
                } catch {
                    try? remove()
                    throw Failure()
                }
            }

            func verify() throws {
                try scratch.verify()
                var held = stat()
                var readback = Data(count: bytes.count + 1)
                let count = readback.withUnsafeMutableBytes { raw in
                    pread(file.descriptor, raw.baseAddress!, raw.count, 0)
                }
                // Only ever read our already-open descriptor. A replacement at
                // the same name is neither read nor removed.
                guard fstat(file.descriptor, &held) == 0, unchanged(held, stamp: stamp, size: bytes.count),
                      count == bytes.count, readback.prefix(count) == bytes,
                      named(file.descriptor, scratch.home.root + "/ComputerLoopback/" + Scratch.leaf),
                      let entry = try Store.info(Scratch.leaf, in: scratch.folder),
                      unchanged(entry, stamp: stamp, size: bytes.count) else { throw Failure() }
            }

            func remove() throws {
                try verify()
                guard unlinkat(scratch.folder.descriptor, Scratch.leaf, 0) == 0,
                      try Store.info(Scratch.leaf, in: scratch.folder) == nil else { throw Failure() }
            }
        }
    }
}
