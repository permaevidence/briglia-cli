import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// What the assistant's host read from one of its stores. "Cannot be read"
/// is never the same as "nothing there" (phone plan §4.7, "One owner").
enum PhoneLinkStored<Value> {
    case absent
    case value(Value)
    case unreadable
}

/// The assistant's phone-link files, in the profile's data folder
/// (experimental phone channel, stage S5a): the three files of
/// `AssistantLink` and the list of relay addresses. Every write is atomic
/// and durable (`PrivateStorage`, mode 0600) or throws.
///
/// The disk counts every save that reported a failure. Such a save may
/// have replaced the file, and `AssistantLink` keeps what it had in memory
/// when one fails: only the owner of the files can see that, and
/// `PhoneLinkService` reads this count at every entry (plan §26 row 18).
final class PhoneLinkDisk: @unchecked Sendable {
    /// Selftests only: how the next save of a file fails.
    enum Fault: Sendable {
        /// The save fails and the file is unchanged.
        case before
        /// The save fails after it replaced the file.
        case after
    }

    struct Injected: Error {}

    static let relaysFileName = "phone-relays.json"

    let directory: URL
    private let lock = NSLock()
    private var failed = 0
    private var saves = 0
    private var reads = 0
    /// Selftests only (empty in production): faults for coming saves, by
    /// file name, and files that read as unreadable.
    private var faults: [(name: String, fault: Fault, skipping: Int, thenUnreadable: Bool)] = []
    private var unreadable: Set<String> = []

    init(directory: URL) {
        self.directory = directory
    }

    private func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// Saves that reported a failure, ever.
    var failedSaves: Int {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    /// Saves asked for and reads made, ever (the switch-off and lazy-start
    /// checks read these).
    var activity: (saves: Int, reads: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (saves, reads)
    }

    func failedCoordination() {
        lock.withLock { failed += 1 }
    }

    func read(_ name: String) -> PhoneLinkStored<[UInt8]> {
        lock.lock()
        reads += 1
        let hidden = unreadable.contains(name)
        lock.unlock()
        if hidden { return .unreadable }
        if name == LinkFile.pairings.rawValue {
            do {
                guard let data = try AssistantRegistry.readFile(url(name), limit: PhonePrivateFile.limit) else { return .absent }
                return .value(Array(data))
            } catch { return .unreadable }
        }
        var information = stat()
        if lstat(url(name).path, &information) != 0 { return errno == ENOENT ? .absent : .unreadable }
        guard let data = try? Data(contentsOf: url(name)) else { return .unreadable }
        return .value(Array(data))
    }

    func write(_ name: String, _ bytes: [UInt8], validate: () throws -> Void = {}) throws {
        lock.lock()
        saves += 1
        var injected: (fault: Fault, thenUnreadable: Bool)?
        if let index = faults.firstIndex(where: { $0.name == name }) {
            if faults[index].skipping > 0 {
                faults[index].skipping -= 1
            } else {
                injected = (faults[index].fault, faults[index].thenUnreadable)
                faults.remove(at: index)
            }
        }
        lock.unlock()
        do {
            if let injected {
                if injected.fault == .after {
                    try PrivateStorage.writeAtomicallyPhased(Data(bytes), to: url(name), mode: 0o600, validate: validate)
                }
                if injected.thenUnreadable {
                    lock.lock()
                    unreadable.insert(name)
                    lock.unlock()
                }
                throw Injected()
            }
            try PrivateStorage.writeAtomicallyPhased(Data(bytes), to: url(name), mode: 0o600, validate: validate)
        } catch {
            lock.lock()
            failed += 1
            lock.unlock()
            throw error
        }
    }

    /// Removes a file, durably (stage S6, "reset phone link"). A file that
    /// is not there is removed. A failure is counted like a failed save:
    /// the owner then reads the files again before it trusts its memory.
    func remove(_ name: String) throws {
        lock.lock()
        saves += 1
        var injected = false
        if let index = faults.firstIndex(where: { $0.name == name }) {
            if faults[index].skipping > 0 {
                faults[index].skipping -= 1
            } else {
                injected = true
                faults.remove(at: index)
            }
        }
        lock.unlock()
        do {
            if injected { throw Injected() }
            if unlink(url(name).path) != 0, errno != ENOENT { throw Injected() }
            try PrivateStorage.fsyncDirectory(directory.path)
        } catch {
            lock.lock()
            failed += 1
            lock.unlock()
            throw error
        }
    }

    // MARK: The relay addresses

    /// The addresses this assistant's phones were told to use. Host-owned:
    /// the link's own files do not hold them.
    func loadRelays() -> PhoneLinkStored<[String]> {
        switch read(Self.relaysFileName) {
        case .absent:
            return .absent
        case .unreadable:
            return .unreadable
        case .value(let bytes):
            guard let list = try? JSONDecoder().decode([String].self, from: Data(bytes)) else { return .unreadable }
            return .value(list)
        }
    }

    func saveRelays(_ relays: [String]) throws {
        let data = try JSONEncoder().encode(relays)
        try write(Self.relaysFileName, Array(data))
    }

    // MARK: Selftest seams

    func failNextSaveForTesting(of name: String, _ fault: Fault, skipping: Int = 0, thenUnreadable: Bool = false) {
        lock.lock()
        faults.append((name, fault, skipping, thenUnreadable))
        lock.unlock()
    }

    func setUnreadableForTesting(_ name: String, _ on: Bool) {
        lock.lock()
        if on { unreadable.insert(name) } else { unreadable.remove(name) }
        lock.unlock()
    }
}

/// `AssistantLink`'s storage over the disk.
struct PhoneLinkStorage: LinkStorage {
    let disk: PhoneLinkDisk
    var publisher: PhoneMainMembership? = nil
    var publicKey: LinkPublicKey? = nil
    var observer: PhoneAuthorityScope? = nil

    func load(_ file: LinkFile) -> LinkStored {
        switch disk.read(file.rawValue) {
        case .absent:
            if file == .pairings { observer?.observed(nil) }
            return .absent
        case .value(let bytes):
            if file == .pairings { observer?.observed(bytes) }
            return .bytes(bytes)
        case .unreadable: return .unreadable
        }
    }

    /// A failed save ends the whole link, and with it every open question of
    /// a phone. Another thread or another assistant that holds one of the
    /// locks for an instant is not a failure, so the save waits for it.
    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        let deadline = Date(timeIntervalSinceNow: PhoneMainMembership.patience)
        if file == .pairings {
            if observer != nil {
                guard UpgradeAuthority.publication.lock(before: deadline) else {
                    disk.failedCoordination()
                    throw PhoneLinkDisk.Injected()
                }
            } else {
                UpgradeAuthority.publication.lock()
            }
        }
        defer { if file == .pairings { UpgradeAuthority.publication.unlock() } }
        let held: ProfileFileLock?
        do {
            held = file == .pairings && concernsOthers(bytes)
                ? try PhoneMainMembership.writer(disk.directory, until: deadline) : nil
        } catch {
            disk.failedCoordination()
            throw PhoneLinkDisk.Injected()
        }
        defer {
            if let held {
                if let publisher, let publicKey {
                    try? publisher.publish(key: publicKey)
                }
                held.release()
            }
        }
        if file == .pairings, let grant = PhoneGrantWrite.active, grant.scope === observer {
            try disk.write(file.rawValue, bytes, validate: grant.validate)
            grant.saved = Data(bytes)
        } else {
            try disk.write(file.rawValue, bytes)
            if file == .pairings { observer?.observed(bytes) }
        }
    }

    /// What `MainMembership` tells another assistant changes only while none
    /// of them is looking, and so does a new pairing code. Message numbers
    /// and a code that ends concern none of them: such a save never waits,
    /// or an assistant that hangs in the middle of a look would cut the
    /// first one off from its phones.
    private func concernsOthers(_ bytes: [UInt8]) -> Bool {
        func document(_ bytes: [UInt8]) -> LinkJSON? { try? LinkJSON.parse(bytes: bytes, maximumBytes: PhonePrivateFile.limit) }
        func phones(_ list: LinkJSON) -> [LinkJSON?] {
            (list.member("devices")?.arrayValue ?? []).flatMap { [$0.member("key"), $0.member("pairing")] }
        }
        func code(_ list: LinkJSON) -> LinkJSON? { list.member("pending")?.member("digest") }
        guard case .value(let stored) = disk.read(LinkFile.pairings.rawValue),
              let old = document(stored), let new = document(bytes) else { return true }
        return phones(old) != phones(new) || ["wipe", "retired", "removed"].contains { old.member($0) != new.member($0) }
            || (code(new) != nil && code(new) != code(old))
    }
}

/// Where the assistant's private key of the phone link lives. Production:
/// the harness secret store, key `phone_link_key`.
struct PhoneLinkKeyStore: Sendable {
    var load: @Sendable () -> PhoneLinkStored<LinkSecretKey>
    var save: @Sendable (LinkSecretKey) throws -> Void
    /// Removes the key (stage S6, "reset phone link"). Removing a key
    /// that is not there succeeds.
    var remove: @Sendable () throws -> Void = {}

    /// The persisted identity is available even while the service is off.
    /// A diagnostic or roster read must never start the service or mint a key.
    func publicIdentity() -> PhoneLinkStored<LinkPublicKey> {
        switch load() {
        case .absent: return .absent
        case .unreadable: return .unreadable
        case .value(let key): return .value(key.publicKey)
        }
    }

    static func mainPublicIdentity() -> PhoneLinkStored<LinkPublicKey> {
        guard AssistantProfile.isDefault else { return .unreadable }
        return secretStore.publicIdentity()
    }

    static let secretStore = PhoneLinkKeyStore(
        load: {
            // A secret store that cannot be read is not "no key".
            guard let snapshot = try? KeychainHelper.strictSnapshot() else { return .unreadable }
            guard let hex = snapshot[KeychainHelper.phoneLinkKeyKey], !hex.isEmpty else { return .absent }
            guard let key = try? LinkSecretKey(hex: hex) else { return .unreadable }
            return .value(key)
        },
        save: { key in
            let hex = LinkHex.encode(key.secretBytes())
            guard AssistantProfile.isDefault else {
                return try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: hex)
            }
            // Repeat QR's own absent test under the writer lock. If a
            // competing creator won, the next offer reloads its key.
            try KeychainHelper.transaction { store in
                guard (store[KeychainHelper.phoneLinkKeyKey] ?? "").isEmpty else { throw PhonePrivateFile.Unknown() }
                store[KeychainHelper.phoneLinkKeyKey] = hex
            }
        },
        remove: {
            try KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey)
        })
}
