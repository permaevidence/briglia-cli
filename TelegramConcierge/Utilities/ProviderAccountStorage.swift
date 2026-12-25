import BrigliaLink
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension ProviderAccounts {
    static var enabled: Bool { AssistantProfile.isExtra || CoordinationMode.multi }
    static var mainRoot: URL { MachinePaths.defaultConfigRoot() }

    private static func bytes(_ root: URL) throws -> Data {
        guard case .value(let data) = HostFiles.read(root.appendingPathComponent("secrets.json")) else { throw Failure() }
        return data
    }

    static func read(_ root: URL) throws -> Store { try decode(bytes(root)) }

    // Older builds stored the backend only in the profile's own preference
    // domain. Read exactly that domain, even for an offline peer. A suite's
    // search list could otherwise return the first assistant's preference.
    static func legacyBackend(_ profile: String) throws -> String? {
        let key = WebSearchBackend.selectionKey
        let value: Any?
        if let domain = Prefs.suiteName(profile: profile) {
            value = Prefs.domains.persistentDomain(forName: domain)?[key]
        } else {
            value = Prefs.domains.object(forKey: key)
        }
        guard let value else { return nil }
        guard let raw = value as? String, WebSearchBackend.parseSelectable(raw) != nil else { throw Failure() }
        return raw
    }

    static func mainSettings(_ raw: Store) throws -> Store {
        var store = try normalized(raw)
        if store[backendMigrated] == nil, store[WebSearchBackend.secretsSelectionKey] == nil {
            store[WebSearchBackend.secretsSelectionKey] = try legacyBackend(AssistantProfile.defaultName)
        }
        store[backendMigrated] = nil
        return store
    }

    private static func peer(_ raw: Store, profile: String, main: Store) throws -> View {
        try extra(raw, main: main) { try legacyBackend(profile) }
    }

    /// The settings of these assistants, each as that assistant itself sees
    /// them. For display only: nothing is migrated, locked or written, and
    /// one that cannot be read now is left out.
    static func stores(_ profiles: [String]) -> [String: Store] {
        guard let main = try? mainSettings(read(mainRoot)) else { return [:] }
        var result: [String: Store] = [:]
        for name in profiles {
            if name == AssistantProfile.defaultName {
                result[name] = main
            } else if let view = try? peer(read(AssistantProfile.extraConfigRoot(name)), profile: name, main: main) {
                result[name] = view.store
            }
        }
        return result
    }

    static func decode(_ data: Data) throws -> Store {
        guard case .object(let members)? = try? LinkJSON.parse(bytes: Array(data), maximumBytes: data.count) else { throw Failure() }
        var store: Store = [:]
        for member in members {
            guard case .string(let value) = member.value, store[member.name] == nil else { throw Failure() }
            store[member.name] = value
        }
        return store
    }

    static func distinctFromMain(_ root: URL) -> Bool {
        let local = root.standardizedFileURL.resolvingSymlinksInPath().path
        let main = mainRoot.standardizedFileURL.resolvingSymlinksInPath().path
        return local != main && !main.hasPrefix(local + "/") && !local.hasPrefix(main + "/")
    }

    /// Main secrets.lock before the extra's secrets.lock. Never acquire
    /// registry.lock from here. Writers already holding it follow the same
    /// order. Shared readers of the main file can edit different extras.
    static func lockMainForExtra(nonblocking: Bool = false) throws -> ProfileFileLock? {
        guard AssistantProfile.isExtra else { return nil }
        guard distinctFromMain(StoragePaths.configRoot) else { throw Failure() }
        switch ProfileFileLock.take(mainRoot.appendingPathComponent("secrets.lock"),
                                    waitSeconds: nonblocking ? 0 : AssistantChanges.lockSeconds, shared: true) {
        case .acquired(let lock): return lock
        case .busy: throw Busy()
        case .failed: throw Failure()
        }
    }

    struct Busy: LocalizedError {
        var errorDescription: String? { "Another assistant is saving its settings. Try again in a moment." }
    }

    /// Reuse parsing only. Every lookup must successfully read both
    /// files first. An extra never caches the main file or its identity.
    struct ReadCache {
        fileprivate var main: SHA256.Digest
        fileprivate var local: SHA256.Digest?
        fileprivate var view: View
    }

    static func view(locked: Bool = false) throws -> View {
        var cache: ReadCache?
        return try view(locked: locked, cache: &cache)
    }

    /// Reads never create files, even for host discovery. A second local
    /// read brackets the main read, including the case where a migration
    /// and a rotation both finish between the two reads.
    static func view(locked: Bool = false, cache: inout ReadCache?) throws -> View {
        let root = StoragePaths.configRoot
        if AssistantProfile.isExtra, !distinctFromMain(root) { throw Failure() }
        for _ in 0..<3 {
            let local = AssistantProfile.isExtra ? try bytes(root) : nil
            let data = try bytes(mainRoot)
            if let local, !locked, local != (try bytes(root)) { continue }
            let mainHash = SHA256.hash(data: data)
            let localHash = local.map { SHA256.hash(data: $0) }
            if let cached = cache, cached.main == mainHash, cached.local == localHash { return cached.view }
            let rawMain = try decode(data)
            let main = try mainSettings(rawMain)
            let resolved: View
            if let local { resolved = try peer(decode(local), profile: AssistantProfile.selectedName, main: main) }
            else { resolved = View(store: main, storedMainProfile: rawMain[ProviderProfiles.activeProfileKey]) }
            // A legacy profile can still depend on a preference outside
            // the two files. Start caching only once it has been bound.
            if !resolved.needsMigration,
               rawMain[backendMigrated] != nil || rawMain[WebSearchBackend.secretsSelectionKey] != nil {
                cache = ReadCache(main: mainHash, local: localHash, view: resolved)
            } else {
                cache = nil
            }
            return resolved
        }
        throw Failure()
    }

    /// Keep the local identity available to the poller and redactor when
    /// the provider view cannot be read. Never return local account copies,
    /// inference defaults, or cached credentials as a recovery path.
    static func failedRead() -> Store {
        if AssistantProfile.isExtra, !distinctFromMain(StoragePaths.configRoot) { return [bindingKey: unavailable] }
        let local = (try? read(StoragePaths.configRoot)) ?? [:]
        var result = local.filter { !serviceKeys.contains($0.key) && (SettingsKeyRoles.role($0.key) == .other ||
            SettingsKeyRoles.emailKeys.contains($0.key) || $0.key == KeychainHelper.telegramBotTokenKey ||
            $0.key == KeychainHelper.telegramChatIdKey || $0.key.hasPrefix(KeychainHelper.serviceKeyPrefix)) }
        result[bindingKey] = unavailable
        return result
    }

    // Dictionary lookup alone accepts canonically equivalent spellings.
    // Compare the actual stored key as well as its value.
    static func samePhysicalStore(_ raw: Store, _ candidate: Store) -> Bool {
        guard raw.count == candidate.count else { return false }
        return raw.allSatisfy { key, value in
            guard let index = candidate.index(forKey: key) else { return false }
            let entry = candidate[index]
            return same(key, entry.key) && same(value, entry.value)
        }
    }

    /// For all the other assistants together. Less than a save waits for
    /// main's lock: one that hangs must not keep the others from saving.
    static let peerSeconds = AssistantChanges.lockSeconds - 1

    /// Called only under main's exclusive secrets.lock. Convert *before*
    /// replacing any account. A failed conversion or interrupted main write
    /// leaves an arbitrary prefix converted against the still-current main
    /// store. Retrying never classifies an already converted key again.
    static func migratePeers(main: Store, next: Store? = nil, onStartup: Bool = false) throws {
        guard let registry = try AssistantRegistry.read(.live) else { throw Failure() }
        // Validate every peer before replacing even the first file. Hold
        // the locks through replacement so preflight cannot become stale.
        var locks: [ProfileFileLock] = []
        defer { for lock in locks.reversed() { lock.release() } }
        var replacements: [(URL, Data)] = []
        let deadline = Date().addingTimeInterval(peerSeconds)
        for record in registry.records where record.name != AssistantProfile.defaultName {
            guard AssistantProfile.isUsableExtraName(record.name) else { throw Failure() }
            // A new child initializes directly with bindings under the
            // main lock. A removal can still roll back, so retry afterwards.
            if record.state == "adding" { continue }
            guard record.state == "active" else { throw Failure() }
            let root = AssistantProfile.extraConfigRoot(record.name)
            var info = stat()
            guard distinctFromMain(root), stat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR
            else { throw Failure() }
            // An assistant that is on takes its own file for an instant to
            // look something up, and doesn't wait for main's lock with it.
            switch ProfileFileLock.take(root.appendingPathComponent("secrets.lock"),
                                        waitSeconds: max(0, deadline.timeIntervalSinceNow)) {
            case .acquired(let lock): locks.append(lock)
            case .busy: throw Busy()
            case .failed: throw Failure()
            }
            guard let current = try AssistantRegistry.read(.live)?.record(record.name),
                  current.state == "active", current.generation == record.generation else { throw Failure() }
            let data = try bytes(root)
            // A file that can't be understood stays exactly as it is, and
            // only its own assistant waits for it. Everybody else can still
            // save. (A file that couldn't be read just now ended above.)
            guard let raw = try? decode(data), let view = try? peer(raw, profile: record.name, main: main) else { continue }
            let loses = try next.map { try view.losesServer(in: $0) } ?? false
            guard view.needsMigration || loses else {
                // A previous attempt may have renamed the converted file
                // but failed its directory sync. Confirm before rotation.
                try PrivateStorage.fsyncDirectory(root.path)
                continue
            }
            let converted = try compact(view.store, main: main, previous: view.bindings, priorStore: view.store)
            let target = try extra(converted, main: main)
            // A reference-only copy can already be compact. Preserve its
            // physical identity until first use, but never across rotation.
            if onStartup, view.bindings?.bootstrap == true,
               var bindings = target.bindings, bindings.services != nil, !bindings.bootstrap {
                bindings.bootstrap = true
                var candidate = converted
                candidate[bindingKey] = try encoded(bindings)
                if samePhysicalStore(raw, candidate) {
                    try PrivateStorage.fsyncDirectory(root.path)
                    continue
                }
            }
            replacements.append((root, Data(try encoded(converted).utf8)))
        }
        for (root, data) in replacements {
            do {
                try PrivateStorage.writeAtomicallyPhased(data,
                    to: root.appendingPathComponent("secrets.json"), mode: 0o600)
            } catch {
                // A peer replacement is never evidence that the caller's
                // own write landed, even on a directory sync failure.
                throw Failure()
            }
        }
    }

    /// Account fields affecting offline peers. A local effort, model, pin
    /// or persona edit need not inspect or rewrite another profile.
    static func accountsChanged(_ before: Store, _ next: Store) throws -> Bool {
        if serviceKeys.contains(where: { !same(before[$0], next[$0]) }) { return true }
        if fixed.contains(where: { !same(before[$0], next[$0]) }) { return true }
        let old = try servers(before)
        let new = try servers(next)
        return old.count != new.count || old.contains { a in
            !new.contains { $0.id == a.id && sameAccount($0, a) }
        }
    }

    static func physical(_ next: Store, view: View) throws -> Store {
        if let main = view.main {
            return try compact(next, main: main, previous: view.bindings, priorStore: view.store)
        }
        if try accountsChanged(view.store, next) { try migratePeers(main: view.store, next: next) }
        var raw = next
        // A later explicit deletion must not resurrect the downgrade mirror.
        raw[backendMigrated] = "1"
        return raw
    }
}
