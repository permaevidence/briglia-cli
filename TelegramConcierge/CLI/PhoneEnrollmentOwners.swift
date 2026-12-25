import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Both processes construct this independently. The wire carries a fingerprint,
/// never a directory, executable, PID to look up, or socket address.
struct PhoneEnrollmentOwners: Sendable {
    typealias File = PhonePrivateFile
    typealias Denied = PhonePrivateFile.Unknown

    struct Home: Sendable {
        let data: URL
        let config: URL
        let members: URL
        var socket: URL { data.appendingPathComponent("app-chat.sock") }
    }

    struct Pair: Equatable, Sendable {
        let main: Int32
        let extra: Int32
        let seal: String
        let name: String
        let revision: Int64
    }

    let main: Home
    let extra: Home
    let registry: URL
    let profile: String
    let generation: String
    let localMain: Bool
    let image: HostDir.FileIdentity
    // A scratch installation can place both real socket endpoints in one
    // test process. Production also checks the actual local descriptors.
    var testLease: String? = nil

    static func live(profile: String, generation: String, main: Bool) throws -> Self {
        guard AssistantProfile.isUsableExtraName(profile), MachineDirectory.validGeneration(generation),
              AssistantProfile.selectedName == (main ? AssistantProfile.defaultName : profile),
              let image = AppChatSocketServer.enrollmentImage else { throw Denied() }
        return Self(main: Home(data: MachinePaths.defaultDataRoot(), config: MachinePaths.defaultConfigRoot(),
                               members: MemberLeases.defaultDirectory()),
                    extra: Home(data: AssistantProfile.extraDataRoot(profile), config: AssistantProfile.extraConfigRoot(profile),
                                members: MemberLeases.extraDirectory(profile, generation: generation)),
                    registry: MachinePaths.sharedRoot(), profile: profile, generation: generation,
                    localMain: main, image: image)
    }

    private static func inode(_ info: stat) -> String { "\(info.st_dev).\(info.st_ino)" }

    func directory(_ root: URL) throws -> String {
        let found = try File.directory(root)
        return "\(root.path):\(found.device).\(found.inode)"
    }

    /// Below such a folder there is no link on the way.
    func inner(_ folder: URL) throws -> String {
        guard let root = [registry, main.data, extra.data].first(where: { folder.path.hasPrefix($0.path + "/") }),
              folder.resolvingSymlinksInPath().path.utf8.elementsEqual(
                (root.resolvingSymlinksInPath().path + String(folder.path.dropFirst(root.path.count))).utf8) else { throw Denied() }
        let found = try File.inner(folder)
        return "\(folder.path):\(found.device).\(found.inode)"
    }

    /// Probe the checked inode, including on a failed lock attempt.
    /// `alone`: the owner of this file never shares its lock, so probes may
    /// share it and never take each other for the owner.
    static func held(_ url: URL, alone: Bool = false) throws -> String? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Denied() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Denied() }
        try File.check(info)
        let free = flock(fd, (alone ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0
        guard free || errno == EWOULDBLOCK, let named = try File.info(url), inode(info) == inode(named) else { throw Denied() }
        return free ? nil : inode(info)
    }

    func owner(_ home: Home, id: String, local: Bool, evidence: inout [String]) throws -> Int32 {
        evidence += try [directory(home.data), directory(home.config), inner(home.members)]
        var leases: [(String, MemberLease.Sidecar)] = []
        let names = try FileManager.default.contentsOfDirectory(atPath: home.members.path)
        guard names.count <= 1024 else { throw Denied() }
        for name in names.sorted() where name.hasSuffix(".lock") {
            let uuid = String(name.dropLast(5))
            guard MachineDirectory.validGeneration(uuid) else { throw Denied() }
            let file = home.members.appendingPathComponent(name)
            guard let stamp = try Self.held(file, alone: true) else { continue }
            let side = home.members.appendingPathComponent(uuid + ".json")
            guard let bytes = try File.read(side, limit: 65536),
                  try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 65536).members?.count == 10,
                  let record = try? JSONDecoder().decode(MemberLease.Sidecar.self, from: bytes),
                  record.profile == id, record.role == "assistant" || record.role == "session",
                  try Self.held(file, alone: true) == stamp else { throw Denied() }
            if record.role == "assistant" {
                leases.append((uuid, record))
                evidence += [uuid, stamp, SettingsDigest.of(String(decoding: bytes, as: UTF8.self))]
            }
        }
        let instance = home.data.appendingPathComponent("instance.lock")
        guard leases.count == 1, let (uuid, member) = leases.first,
              !member.recovery, ["daemon", "chat"].contains(member.sessionKind),
              MachineDirectory.validGeneration(member.incarnation),
              member.pid > 1, member.processStartTime == ProcessIdentity.startTime(member.pid),
              member.releaseSequence == ReleaseSequence.compiled,
              member.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8),
              let actual = ProcessIdentity.executable(member.pid), actual.utf8.elementsEqual(member.executable.utf8),
              let stamp = try Self.held(instance, alone: true), let bytes = try File.read(instance, limit: 128),
              bytes.elementsEqual("\(member.pid) \(member.sessionKind)\n".utf8),
              try Self.held(instance, alone: true) == stamp else { throw Denied() }
        #if os(Linux)
        var running = stat()
        guard stat("/proc/\(member.pid)/exe", &running) == 0, HostDir.FileIdentity(running) == image else { throw Denied() }
        #endif
        if local {
            guard member.pid == getpid() else { throw Denied() }
            if let testLease {
                guard testLease == uuid else { throw Denied() }
            } else {
                guard StoragePaths.dataRoot.path == home.data.path, StoragePaths.configRoot.path == home.config.path,
                      InstanceLease.verifiedLocalOwner, let mine = MemberEntry.current,
                      mine.directory.path == home.members.path, mine.uuid == uuid, mine.verifiesCurrentProcess(),
                      localMain || MemberEntry.generation == generation else { throw Denied() }
            }
        } else if testLease == nil && member.pid == getpid() { throw Denied() }
        evidence.append(stamp)
        return member.pid
    }

    func inspect() throws -> Pair {
        let paths = AssistantRegistry.Paths(root: registry)
        _ = try directory(registry)
        let lock = try File.lock(paths.lock)
        defer { lock.release() }
        return try inspect(holding: lock)
    }

    func inspect(holding lock: ProfileFileLock) throws -> Pair {
        let paths = AssistantRegistry.Paths(root: registry)
        var held = stat()
        guard lock.path == paths.lock.path, fstat(lock.fd, &held) == 0,
              let named = try File.info(paths.lock), HostDir.FileIdentity(held) == HostDir.FileIdentity(named)
        else { throw Denied() }
        var evidence = [try directory(registry), "\(image.device):\(image.inode)"]
        guard FirstAddAdmission.executableIdentity == image, try File.info(paths.registry) != nil,
              var doc = try AssistantRegistry.read(paths) else { throw Denied() }
        try MachineDirectory.assign(&doc)
        let roster = try MachineDirectory.roster(doc)
        guard let first = roster.members.first, let row = roster.members.first(where: { $0.id == profile }),
              row.generation == generation, doc.record(profile)?.autostart == true else { throw Denied() }
        evidence += [first.generation, row.id, row.generation, row.name, String(roster.revision), doc.directory?.digest ?? ""]
        if testLease == nil {
            try File.profileParent(extra.data)
            try File.profileParent(extra.config)
            let metadata = extra.config.appendingPathComponent(AssistantProfile.metadataFileName)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let bytes = try File.read(metadata, limit: 65536),
                  let fields = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 65536).members,
                  fields.allSatisfy({ ["version", "name", "displayName", "createdAt", "homeFolder", "template"].contains($0.name) }),
                  let meta = try? decoder.decode(AssistantProfile.Metadata.self, from: bytes),
                  meta.version == 1, meta.name == profile else { throw Denied() }
            evidence.append(SettingsDigest.of(String(decoding: bytes, as: UTF8.self)))
        }
        let a = try owner(main, id: AssistantProfile.defaultName, local: localMain, evidence: &evidence)
        let b = try owner(extra, id: profile, local: !localMain, evidence: &evidence)
        for home in [main, extra] {
            var info = stat()
            guard lstat(home.socket.path, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & S_IFMT == S_IFSOCK, info.st_mode & 0o777 == 0o600 else { throw Denied() }
            evidence.append(Self.inode(info))
        }
        return Pair(main: a, extra: b, seal: SettingsDigest.of(evidence.joined(separator: "\u{0}")),
                    name: row.name, revision: roster.revision)
    }

    func check(_ pair: Pair, socket: Int32? = nil) throws {
        guard try inspect() == pair else { throw Denied() }
        if let socket {
            guard Self.peer(socket) == (localMain ? pair.extra : pair.main) else { throw Denied() }
        }
    }

    static func peer(_ fd: Int32) -> Int32? {
        guard getuid() == geteuid(), AppChatSocketServer.peerUID(of: fd) == geteuid() else { return nil }
        #if os(Linux)
        var cred: (Int32, UInt32, UInt32) = (0, 0, 0)
        var count = socklen_t(MemoryLayout.size(ofValue: cred))
        guard getsockopt(fd, SOL_SOCKET, 17, &cred, &count) == 0,
              count == MemoryLayout.size(ofValue: cred), cred.1 == geteuid() else { return nil }
        return cred.0
        #else
        var token = audit_token_t()
        var count = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &count) == 0,
              count == MemoryLayout<audit_token_t>.size else { return nil }
        return Int32(bitPattern: token.val.5)
        #endif
    }
}
