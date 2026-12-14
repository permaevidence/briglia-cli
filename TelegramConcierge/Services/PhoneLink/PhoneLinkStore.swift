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

    func read(_ name: String) -> PhoneLinkStored<[UInt8]> {
        lock.lock()
        reads += 1
        let hidden = unreadable.contains(name)
        lock.unlock()
        if hidden { return .unreadable }
        var information = stat()
        if lstat(url(name).path, &information) != 0 { return errno == ENOENT ? .absent : .unreadable }
        guard let data = try? Data(contentsOf: url(name)) else { return .unreadable }
        return .value(Array(data))
    }

    func write(_ name: String, _ bytes: [UInt8]) throws {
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
                    try PrivateStorage.writeAtomicallyPhased(Data(bytes), to: url(name), mode: 0o600)
                }
                if injected.thenUnreadable {
                    lock.lock()
                    unreadable.insert(name)
                    lock.unlock()
                }
                throw Injected()
            }
            try PrivateStorage.writeAtomicallyPhased(Data(bytes), to: url(name), mode: 0o600)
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

    func load(_ file: LinkFile) -> LinkStored {
        switch disk.read(file.rawValue) {
        case .absent: return .absent
        case .value(let bytes): return .bytes(bytes)
        case .unreadable: return .unreadable
        }
    }

    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        if file == .pairings { UpgradeAuthority.publication.lock() }
        defer { if file == .pairings { UpgradeAuthority.publication.unlock() } }
        try disk.write(file.rawValue, bytes)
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

    static let secretStore = PhoneLinkKeyStore(
        load: {
            // A secret store that cannot be read is not "no key".
            guard let snapshot = try? KeychainHelper.strictSnapshot() else { return .unreadable }
            guard let hex = snapshot[KeychainHelper.phoneLinkKeyKey], !hex.isEmpty else { return .absent }
            guard let key = try? LinkSecretKey(hex: hex) else { return .unreadable }
            return .value(key)
        },
        save: { key in
            try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: LinkHex.encode(key.secretBytes()))
        },
        remove: {
            try KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey)
        })
}
