import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Only fixed children of the installation roots. Nothing in an association,
/// a registry record or an IPC request selects a path.
enum PhonePrivateFile {
    struct Unknown: Error {
        /// Somebody else held the lock just now. Not a fault of the file.
        var busy = false
    }
    static let limit = 1_048_576

    /// A folder that Briglia has among the person's own: its settings, its
    /// data, or what the assistants share. It may be a link, for example to
    /// another disk, and so may every folder above: the one at its end counts.
    @discardableResult
    static func directory(_ root: URL) throws -> HostDir.FileIdentity {
        var info = stat()
        guard stat(root.path, &info) == 0 else { throw Unknown() }
        return try owned(info)
    }

    /// A folder inside one of those. Nobody puts a link there.
    @discardableResult
    static func inner(_ folder: URL) throws -> HostDir.FileIdentity {
        var info = stat()
        guard lstat(folder.path, &info) == 0 else { throw Unknown() }
        return try owned(info)
    }

    private static func owned(_ info: stat) throws -> HostDir.FileIdentity {
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw Unknown() }
        return HostDir.FileIdentity(info)
    }

    static func profileParent(_ root: URL) throws {
        var info = stat()
        guard stat(root.deletingLastPathComponent().path, &info) == 0,
              info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o022 == 0 else { throw Unknown() }
    }

    static func check(_ info: stat) throws {
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw Unknown() }
    }

    static func info(_ url: URL) throws -> stat? {
        var value = stat()
        if lstat(url.path, &value) != 0 {
            if errno == ENOENT { return nil }
            throw Unknown()
        }
        // On Linux a look can meet a file that a save replaces right then.
        if value.st_nlink == 0 { throw Unknown(busy: true) }
        try check(value)
        return value
    }

    static func read(_ url: URL, limit: Int = PhonePrivateFile.limit) throws -> Data? {
        guard let value = try info(url) else { return nil }
        if let data = try? AssistantRegistry.readFile(url, limit: limit), data.count == value.st_size { return data }
        // Saved while it was read: that says nothing about the file.
        let now = try info(url)
        throw Unknown(busy: now.map { PhonePublicIdentity.fileStamp($0) } != PhonePublicIdentity.fileStamp(value))
    }

    static func write(_ data: Data, _ url: URL) throws {
        guard data.count <= limit else { throw Unknown() }
        _ = try info(url)
        try PrivateStorage.writeAtomicallyPhased(data, to: url, mode: 0o600)
    }

    static func lock(_ url: URL, exclusive: Bool = false, create: Bool = false) throws -> ProfileFileLock {
        let flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (exclusive ? O_RDWR : O_RDONLY) | (create ? O_CREAT : 0)
        let fd = open(url.path, flags, 0o600)
        guard fd >= 0 else { throw Unknown() }
        let held = ProfileFileLock.adopting(fd, path: url.path)
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw Unknown() }
        try check(st)
        // A main save can overlap the last few instructions of a worker's
        // handoff. Give only writers a short, bounded grace period.
        var retries = exclusive && !create ? 12 : 0
        while flock(fd, LOCK_NB | (exclusive ? LOCK_EX : LOCK_SH)) != 0 {
            let busy = errno == EWOULDBLOCK
            guard retries > 0, busy else { throw Unknown(busy: busy) }
            retries -= 1
            usleep(1_000)
        }
        guard let named = try info(url), named.st_dev == st.st_dev, named.st_ino == st.st_ino else { throw Unknown() }
        return held
    }

    static func epoch(_ root: URL) throws -> String {
        guard let data = try read(PhoneLinkEpoch.url(root), limit: 256) else { return PhoneLinkEpoch.none }
        let json = try LinkJSON.parse(bytes: Array(data), maximumBytes: 256)
        guard json.members?.count == 2, json.member("v") == .integer(1),
              case .string(let value)? = json.member("epoch"), PhoneLinkEpoch.valid(value) else { throw Unknown() }
        return value
    }
}

/// The public phone key of one settings store, and a fingerprint of the
/// file. The main process publishes both. Every save replaces the file, so
/// a new fingerprint alone says nothing about the key in it.
struct PhonePublicIdentity: Sendable {
    let stamp: @Sendable () throws -> String
    let readOwn: @Sendable () throws -> LinkPublicKey

    static func fileStamp(_ s: stat) -> String {
        #if canImport(Glibc)
        let changed = s.st_ctim
        #else
        let changed = s.st_ctimespec
        #endif
        return SettingsDigest.of("\(s.st_dev):\(s.st_ino):\(s.st_size):\(changed.tv_sec):\(changed.tv_nsec)")
    }

    static func stored(in root: URL) -> Self {
        let url = root.appendingPathComponent("secrets.json")
        return Self(stamp: {
            try PhonePrivateFile.directory(root)
            guard let s = try PhonePrivateFile.info(url), s.st_size > 0,
                  s.st_size <= PhonePrivateFile.limit else { throw PhonePrivateFile.Unknown() }
            return fileStamp(s)
        }, readOwn: {
            // Its own store, or the first assistant's, which every other
            // assistant reads for the shared accounts anyway.
            guard [StoragePaths.configRoot.path, MachinePaths.defaultConfigRoot().path].contains(root.path),
                  let data = try PhonePrivateFile.read(url),
                  let json = try? LinkJSON.parse(bytes: Array(data), maximumBytes: PhonePrivateFile.limit),
                  case .string(let hex)? = json.member(KeychainHelper.phoneLinkKeyKey),
                  (try? JSONDecoder().decode([String: String].self, from: data)) != nil
            else { throw PhonePrivateFile.Unknown() }
            return try LinkSecretKey(hex: hex).publicKey
        })
    }

    func verified(_ key: LinkPublicKey) throws -> String {
        let before = try stamp()
        let own = try readOwn()
        // Saved while it was read: that says nothing about the key.
        guard try stamp() == before else { throw PhonePrivateFile.Unknown(busy: true) }
        guard own == key else { throw PhonePrivateFile.Unknown() }
        return before
    }
}

/// Membership is always read from the committed Link document. This
/// companion is a fence against reset, replacement and rollback, and a
/// journal of observed active -> retired transitions. It cannot grant a
/// right by itself. A lost fence gets a new identity, never an old pin.
struct PhoneMainMembership: Sendable {
    typealias File = PhonePrivateFile
    let root: URL
    let identity: PhonePublicIdentity
    let registry: URL
    let storeLock: URL?
    static let lockName = "phone-membership.lock"
    var lockURL: URL { root.appendingPathComponent(Self.lockName) }
    static let documentName = "phone-membership.json"
    var document: URL { root.appendingPathComponent(Self.documentName) }
    var pairings: URL { root.appendingPathComponent(LinkFile.pairings.rawValue) }

    static var live: Self {
        let config = MachinePaths.defaultConfigRoot()
        return Self(root: MachinePaths.defaultDataRoot(), identity: .stored(in: config),
                    registry: MachinePaths.sharedRoot(), storeLock: config.appendingPathComponent("secrets.lock"))
    }

    struct Exit: Codable, Equatable {
        let pairing: Int64
        let at: Int64
        let erase: Bool
    }

    struct Record: Codable, Equatable {
        let version: Int
        let identity: String
        let computer: String
        let epoch: String
        var stamp: String
        var active: [String: Int64]
        var exits: [String: Exit]

        /// Recovery if main stopped between the pairing commit and the
        /// journal write. Only a positive retirement can close that gap.
        mutating func reconcile(_ main: MainMembership, adding: Bool) throws {
            let current = PhoneMainMembership.active(main)
            for (hex, pairing) in active where current[hex] != pairing {
                let phone = try LinkPublicKey(hex: hex)
                guard main.retired.contains(phone), current[hex] == nil else { throw PhonePrivateFile.Unknown() }
                let removal = main.removed[phone]
                exits["\(hex).\(pairing)"] = Exit(pairing: pairing, at: removal?.at ?? 0, erase: removal?.erase == true)
            }
            for (hex, pairing) in current where active[hex] != pairing {
                guard adding, exits["\(hex).\(pairing)"] == nil else { throw PhonePrivateFile.Unknown() }
            }
            active = current
        }
    }

    private struct Checked: Codable {
        let record: Record
        let checksum: String
    }

    private func checksum(_ record: Record) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SettingsDigest.of(String(decoding: try encoder.encode(record), as: UTF8.self))
    }

    func record() throws -> Record? {
        guard let data = try File.read(document) else { return nil }
        _ = try LinkJSON.parse(bytes: Array(data), maximumBytes: File.limit)
        let saved = try JSONDecoder().decode(Checked.self, from: data)
        guard saved.record.version == 1, try checksum(saved.record) == saved.checksum else { throw File.Unknown() }
        return saved.record
    }

    func committed(_ key: LinkPublicKey) throws -> MainMembership {
        guard let bytes = try File.read(pairings) else { throw File.Unknown() }
        return try MainMembership(computer: key, pairings: Array(bytes))
    }

    /// Whether the list still belongs to the phone key in the settings. Only
    /// a running first assistant renews the stamp, but its settings can also
    /// be saved while it is off. Then the key itself decides, so a list from
    /// before a reset stays refused.
    func belongs(_ record: Record) throws -> Bool {
        let now = try identity.stamp()
        if record.stamp == now { return true }
        let key = try identity.readOwn()
        guard try identity.stamp() == now else { throw File.Unknown(busy: true) }
        return key.hex == record.computer
    }

    /// What every other assistant needs from this list before it answers a
    /// phone. Takes no lock, so a busy file is never "can't be read".
    func current() throws -> (record: Record, main: MainMembership) {
        guard var record = try self.record(), try belongs(record),
              record.epoch == (try File.epoch(root)) else { throw File.Unknown() }
        let main = try committed(LinkPublicKey(hex: record.computer))
        try record.reconcile(main, adding: false)
        return (record, main)
    }

    /// After a reset of the phone link (new key, new epoch) nothing of the
    /// old journal counts. A readable one is replaced by the next
    /// publication; one that can't be read would block it for ever.
    func forgetUnreadable() {
        do { _ = try record() } catch {
            guard let held = try? File.lock(lockURL, exclusive: true) else { return }
            defer { held.release() }
            try? FileManager.default.removeItem(at: document)
        }
    }

    /// A reset of the phone link writes the new epoch first and removes the
    /// phone key last. A new epoch next to the old key: it was cut off in
    /// between, and since then no other assistant lets a phone in.
    func resetWasCutOff(_ key: LinkPublicKey) -> Bool {
        guard let saved = try? record(), saved.computer == key.hex, let epoch = try? File.epoch(root) else { return false }
        return epoch != PhoneLinkEpoch.none && epoch != saved.epoch
    }

    /// Just before a reset. An assistant that was off since an older version
    /// has no mark yet and would take this reset for one from before its
    /// phones. With the mark of today it does this one at its next start.
    func remindOthers(dataRoot: (String) -> URL = { AssistantProfile.extraDataRoot($0) }) {
        guard let doc = try? AssistantRegistry.read(.init(root: registry)) else { return }
        let last = (try? File.epoch(root)) ?? PhoneLinkEpoch.none
        for extra in doc.records where extra.state == "active" && AssistantProfile.isUsableExtraName(extra.name) {
            let mark = dataRoot(extra.name).appendingPathComponent(PhoneExtraMembership.resetName)
            do { if try File.info(mark) == nil { try File.write(Data(last.utf8), mark) } } catch {}
        }
    }

    static func active(_ main: MainMembership) -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: main.active.map { ($0.key.hex, $0.value) })
    }

    // Only the main owner creates the lock. A solo service never takes a
    // new lock or reads a key to support delegation.
    func refresh(key: LinkPublicKey) {
        let paths = AssistantRegistry.Paths(root: registry)
        guard AssistantRegistry.presence(paths) == .present else { return }
        do {
            try File.directory(root)
            try File.directory(registry)
            let hasLock = try File.info(lockURL) != nil
            if !hasLock {
                guard try File.info(paths.registry) != nil, let doc = try AssistantRegistry.read(paths),
                      doc.records.contains(where: { $0.state == "active" && AssistantProfile.isUsableExtraName($0.name) }) else { return }
            } else if let saved = try record(), saved.computer == key.hex,
                      saved.stamp == (try identity.stamp()), saved.active == Self.active(try committed(key)) {
                // An unchanged tick need not exclude workers. This look
                // can only skip a refresh, never grant or revoke access.
                return
            }
            let held = try File.lock(lockURL, exclusive: true, create: true)
            defer { held.release() }
            // Retry an interrupted publication from the committed file.
            // Only the owning main can admit additions. An earlier exit
            // still fences a replay of the same pairing.
            try publish(key: key)
        } catch { /* An incomplete publication never authorizes a reader. Retry on tick. */ }
    }

    /// The pairing save, even one reporting failure after replacement,
    /// decides the outcome. Never publish from the proposed bytes.
    func publish(key: LinkPublicKey) throws {
        if let storeLock { try File.directory(storeLock.deletingLastPathComponent()) }
        let store = try storeLock.map { try File.lock($0) }
        defer { store?.release() }
        let epoch = try File.epoch(root)
        let previous = try record()
        // A retained lock alone cannot recreate the main journal after
        // the last deletion. Refresh and pairing saves both come here.
        if previous == nil, let doc = try AssistantRegistry.read(.init(root: registry)),
           doc.records.count == 1, doc.lifecycle?.phase == .applied { throw File.Unknown() }
        let main = try committed(key)
        let current = Self.active(main)
        var next: Record
        if let old = previous, old.computer == key.hex {
            guard old.epoch == epoch else { throw File.Unknown() }
            next = old
            if try identity.stamp() != old.stamp { next.stamp = try identity.verified(key) }
            try next.reconcile(main, adding: true)
        } else {
            guard previous == nil || previous?.epoch != epoch else { throw File.Unknown() }
            next = Record(version: 1, identity: UUID().uuidString, computer: key.hex, epoch: epoch,
                          stamp: try identity.verified(key), active: current, exits: [:])
        }
        guard next != previous else { return }
        try File.write(try JSONEncoder().encode(Checked(record: next, checksum: checksum(next))), document)
    }

    /// How long a writer waits for readers, in seconds.
    static let patience = 0.25

    static func writer(_ directory: URL, until deadline: Date = Date(timeIntervalSinceNow: patience)) throws -> ProfileFileLock? {
        let url = directory.appendingPathComponent(lockName)
        guard try File.info(url) != nil else { return nil }
        try File.directory(directory)
        while true {
            do { return try File.lock(url, exclusive: true) }
            catch let unknown as File.Unknown where unknown.busy && Date() < deadline { usleep(1_000) }
        }
    }
}

struct PhoneExtraMembership: Sendable {
    typealias File = PhonePrivateFile
    let main: PhoneMainMembership
    let root: URL
    let profile: String
    let identity: PhonePublicIdentity
    let config: URL?

    static func live(directory: URL) -> Self? {
        guard AssistantProfile.isExtra, directory.path == StoragePaths.dataRoot.path else { return nil }
        return Self(main: .live, root: directory, profile: AssistantProfile.selectedName,
                    identity: .stored(in: StoragePaths.configRoot), config: StoragePaths.configRoot)
    }

    /// The extra's durable pin binds pending AND completed links. Never
    /// replace it under an existing inherited pairing.
    static let pinName = "phone-membership-pin"
    var pin: URL { root.appendingPathComponent(Self.pinName) }

    /// The last reset of the first assistant's phone link that this
    /// assistant has carried out too.
    static let resetName = "phone-reset-applied"
    private var resetMark: URL { root.appendingPathComponent(Self.resetName) }

    /// "Reset phone link" on the first assistant is for the whole computer:
    /// this assistant does the same reset, also when it was off at that
    /// moment. Returns the one it still has to do. Throws when that can't
    /// be told now, and then nothing is removed.
    func pendingReset() throws -> String? {
        let last = try File.epoch(main.root)
        guard let applied = try File.read(resetMark, limit: 64) else {
            // The first look: a new assistant, or one of an older version.
            // An earlier reset says nothing about the phones it has now.
            try noteReset(last)
            return nil
        }
        guard last != PhoneLinkEpoch.none, applied != Data(last.utf8) else { return nil }
        // An unfinished reset still has the old list of phones. It removes
        // nothing here: `view` already refuses every phone.
        if try File.info(main.pairings) != nil { _ = try main.current() }
        return last
    }

    func noteReset(_ mark: String) throws { try File.write(Data(mark.utf8), resetMark) }

    struct View {
        let locks: [ProfileFileLock]
        let authority: DelegationAuthority
        let record: PhoneMainMembership.Record
        let binding: Data

        func removal(_ association: LinkAssociation, now: LinkTime) -> Bool? {
            guard association.computer == authority.main.computer, association.target == authority.target,
                  authority.main.active[association.mainPhone] == nil,
                  let exit = record.exits["\(association.mainPhone.hex).\(association.mainPairing)"],
                  exit.pairing == association.mainPairing, exit.at >= 0, exit.at <= now.seconds else { return nil }
            // The journal can outlive Link's bounded retired-key window.
            // Expired evidence never becomes a new erase instruction.
            return exit.erase && now.seconds - exit.at < AssistantLink.retentionSeconds
        }
    }

    /// Nonblocking throughout, including when a settings decision runs
    /// inside another lock.
    func view(key: LinkPublicKey, issuing: LinkAssociation? = nil, canBind: Bool = false,
              lockOwnStore: Bool = true) throws -> View {
        if let config {
            try File.profileParent(config)
            try File.profileParent(root)
        }
        try File.directory(root)
        try File.directory(main.root)
        try File.directory(main.registry)
        guard AssistantProfile.isUsableExtraName(profile) else { throw File.Unknown() }
        let paths = AssistantRegistry.Paths(root: main.registry)
        var locks = [try File.lock(paths.lock)]
        guard try File.info(paths.registry) != nil, var doc = try AssistantRegistry.read(paths) else { throw File.Unknown() }
        try MachineDirectory.assign(&doc)
        guard let first = doc.record(AssistantProfile.defaultName), let extra = doc.record(profile),
              [first, extra].allSatisfy({ $0.state == "active" && $0.addingOp == nil && $0.removingOp == nil })
        else { throw File.Unknown() }
        if let config {
            guard profile == AssistantProfile.selectedName, root.path == AssistantProfile.selectedDataRoot().path,
                  config.path == AssistantProfile.selectedConfigRoot().path else { throw File.Unknown() }
            try File.directory(config)
            let url = config.appendingPathComponent(AssistantProfile.metadataFileName)
            guard let data = try File.read(url, limit: 65536) else { throw File.Unknown() }
            _ = try LinkJSON.parse(bytes: Array(data), maximumBytes: 65536)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let metadata = try decoder.decode(AssistantProfile.Metadata.self, from: data)
            guard metadata.version == 1, metadata.name == profile else { throw File.Unknown() }
        }
        locks.append(try File.lock(main.lockURL))
        if lockOwnStore, let config { locks.append(try File.lock(config.appendingPathComponent("secrets.lock"))) }
        // Not the first one's settings lock: `belongs` tells when they were
        // saved meanwhile, and an assistant that hangs must not block them.
        let (record, membership) = try main.current()
        let computer = membership.computer
        guard computer != key else { throw File.Unknown() }
        _ = try identity.verified(key)
        let target = try AssistantIdentity(id: profile, generation: extra.generation, key: key)
        let authority = DelegationAuthority(main: membership, target: target)
        let fields = [record.identity, record.epoch, computer.hex, first.generation, profile,
                      extra.generation, key.hex, try File.epoch(root)]
        let binding = Data(SettingsDigest.of(fields.joined(separator: "/")).utf8)
        if let issuing, !authority.allows(issuing) { throw File.Unknown() }
        if try File.read(pin, limit: 32) != binding {
            guard issuing != nil, canBind, try pendingReset() == nil else { throw File.Unknown() }
            try File.write(binding, pin)
        }
        return View(locks: locks, authority: authority, record: record, binding: binding)
    }

    /// A retained request or relay ticket carries its original binding,
    /// never a later occupant of the same key. Resolve again on its executor.
    func permission(for device: LinkDevice, key: LinkPublicKey, wipe: Int64, binding: Data, request: Bool) -> PhonePermission {
        let decide: @Sendable (() -> Void) throws -> Bool = { [self] commit in
            guard let association = device.association else { return false }
            let held: View, pairings: Data?
            // The settings writer checks validity while holding its own
            // exclusive secrets lock. Never try to reacquire that lock.
            do {
                held = try view(key: key, lockOwnStore: !request)
                pairings = try File.read(root.appendingPathComponent(LinkFile.pairings.rawValue))
            }
            catch let unknown as File.Unknown where unknown.busy { throw unknown }
            catch { return false }
            return withExtendedLifetime(held) {
                guard held.binding == binding, held.authority.allows(association), let pairings,
                      AssistantLink.matchesDelegatedPairing(
                        Array(pairings), authority: held.authority, assistant: key, association: association,
                        device: device.key, pairing: device.pairingGeneration, wipe: wipe
                      ) else { return false }
                commit()
                return true
            }
        }
        return PhonePermission(handoff: { commit in (try? decide(commit)) ?? false }, look: { try decide({}) })
    }
}

struct PhonePermission: Sendable {
    let handoff: @Sendable (() -> Void) -> Bool
    /// As `allows`, but a lock that is only busy throws. It is not a no.
    let look: @Sendable () throws -> Bool

    init(handoff: @escaping @Sendable (() -> Void) -> Bool, look: (@Sendable () throws -> Bool)? = nil) {
        self.handoff = handoff
        self.look = look ?? { handoff({}) }
    }

    init(check: @escaping @Sendable () -> Bool) {
        self.init(handoff: { commit in
            guard check() else { return false }
            commit()
            return true
        })
    }

    func allows() -> Bool { handoff({}) }
}

/// One main-actor operation. Acquire lazily on the first delegated check
/// (ordinary pairings never consult another profile). Nested synchronous
/// calls see exactly the same decision. Never span a suspension point.
final class PhoneAuthorityScope {
    let source: PhoneExtraMembership?
    let key: LinkPublicKey
    private var depth = 0
    private var attempted = false
    private var held: PhoneExtraMembership.View?
    /// The last look met a file that was only busy.
    private(set) var busy = false
    // The local Link owner is serialized on the main actor. A pending
    // offer must still be the one on disk at publication and redemption.
    private(set) var pairings: Data?
    func resolve() -> DelegationAuthority? {
        if let grant = PhoneGrantWrite.active, grant.scope === self { return grant.authority }
        return view()?.authority
    }
    func observed(_ bytes: [UInt8]?) { pairings = bytes.map { Data($0) } }

    private func localMatches(_ source: PhoneExtraMembership) -> Bool {
        do {
            if source.config != nil { try PhonePrivateFile.profileParent(source.root) }
            try PhonePrivateFile.directory(source.root)
            let file = source.root.appendingPathComponent(LinkFile.pairings.rawValue)
            return try PhonePrivateFile.read(file) == pairings
        } catch { return false }
    }

    init(source: PhoneExtraMembership?, key: LinkPublicKey) {
        self.source = source
        self.key = key
    }

    func begin() { depth += 1 }
    func end() {
        depth -= 1
        if depth == 0 { held = nil; attempted = false }
    }

    func view(issuing: LinkAssociation? = nil, canBind: Bool = false) -> PhoneExtraMembership.View? {
        guard let source else { return nil }
        if depth == 0 {
            guard localMatches(source) else { return nil }
            return try? source.view(key: key)
        }
        if !attempted {
            attempted = true
            busy = false
            if localMatches(source) {
                do { held = try source.view(key: key, issuing: issuing, canBind: canBind) }
                catch { busy = (error as? PhonePrivateFile.Unknown)?.busy == true }
            }
        }
        return held
    }

    func permission(_ device: LinkDevice, wipe: Int64, request: Bool = false) -> PhonePermission? {
        guard device.association != nil else { return nil }
        guard let source, let view = view() else { return PhonePermission(check: { false }) }
        return source.permission(for: device, key: key, wipe: wipe, binding: view.binding, request: request)
    }
}
