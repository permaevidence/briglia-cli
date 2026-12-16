import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension UpgradeIntentSelftest {
    private func isolatedStore() throws -> UpgradeIntentStore {
        let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return UpgradeIntentStore(root: root)
    }

    private func replacementLockChecks(_ log: HostCheckLog, mask: mode_t) throws {
        // The isolated stores still share the child's real replacement lock.
        // No transaction is open here. Exercise first creation in both modes.
        let url = MemoryReplacementLock.url
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        let before = umask(mask)
        defer { umask(before) }
        func take(shared: Bool) throws -> stat {
            let lock: ProfileFileLock
            if shared {
                guard case .admitted(let held) = MemoryReplacementLock.shared(waitSeconds: 0) else { throw ExitCode(1) }
                lock = held
            } else {
                guard case .acquired(let held) = MemoryReplacementLock.tryExclusive() else { throw ExitCode(1) }
                lock = held
            }
            defer { lock.release() }
            var info = stat()
            guard fstat(lock.fd, &info) == 0 else { throw ExitCode(1) }
            return info
        }
        let first = try take(shared: mask == 0o277)
        let second = try take(shared: mask != 0o277)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
        let existing = try take(shared: true)
        let exclusive = try take(shared: false)
        log.check("replacement lock creation and reopening under \(String(mask, radix: 8))",
                  first.st_mode & 0o777 == 0o600 && second.st_mode & 0o777 == 0o600
                    && existing.st_mode & 0o777 == 0o640 && exclusive.st_mode & 0o777 == 0o640
                    && [second, existing, exclusive].allSatisfy { HostDir.FileIdentity($0) == HostDir.FileIdentity(first) })
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func directoryChecks(_ log: HostCheckLog) throws {
        let fm = FileManager.default
        let now = Self.instant
        for mask: mode_t in [0o277, 0o777] {
            try replacementLockChecks(log, mask: mask)
            let store = try isolatedStore()
            let folder = store.root.appendingPathComponent("upgrade")
            let intents = folder.appendingPathComponent("intents")
            let before = umask(mask)
            let made = try? store.startup(now: now)
            umask(before)
            var outer = stat(), inner = stat()
            log.check("both new folders are 0700 under umask \(String(mask, radix: 8))",
                      made != nil && stat(folder.path, &outer) == 0 && stat(intents.path, &inner) == 0
                        && outer.st_mode & 0o777 == 0o700 && inner.st_mode & 0o777 == 0o700
                        && store.read(now: now).value != nil)
        }
        let target = try isolatedStore()
        let link = StoragePaths.dataRoot.appendingPathComponent("moved-root")
        try fm.createSymbolicLink(at: link, withDestinationURL: target.root)
        let store = UpgradeIntentStore(root: link)
        let epoch = try store.startup(now: now).epoch
        let folder = target.root.appendingPathComponent("upgrade")
        let intents = folder.appendingPathComponent("intents")
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: intents.path)
        let id = epoch.issue(now: now)
        _ = try store.admit(now: now, generation: epoch.generation, id: id, authority: .terminal, token: nil)
        var existing = stat()
        log.check("linked root works and existing child mode is unchanged",
                  target.read(now: now).value?.active?.id == id && stat(intents.path, &existing) == 0
                    && existing.st_mode & 0o777 == 0o750)
        try fm.removeItem(at: link)
        let other = try isolatedStore()
        let otherEpoch = try other.startup(now: now).epoch
        let otherID = otherEpoch.issue(now: now)
        _ = try other.admit(now: now, generation: otherEpoch.generation, id: otherID, authority: .terminal, token: nil)
        try fm.createSymbolicLink(at: link, withDestinationURL: other.root)
        var committed = false
        let changed = store.wipe(isDefault: true) { committed = true; return .done(note: nil) }
        log.check("retargeted data root refuses the combined wipe before either commit",
                  changed == .refused("Briglia's data folder changed while it was running. Restart Briglia, then try again.")
                    && !committed && store.read(now: now).value?.active?.id == id
                    && other.read(now: now).value?.active?.id == otherID)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: target.root)
        let unknown = intents.appendingPathComponent(".DS_Store")
        let unrelated = intents.appendingPathComponent("unrelated.json")
        let sentinel = Data("leave me alone".utf8)
        try sentinel.write(to: unknown)
        try fm.createSymbolicLink(at: unrelated, withDestinationURL: other.root)
        log.check("unknown entries still close ordinary admission", store.read(now: now).value == nil)
        let decision = store.wipe(isDefault: true) { .done(note: nil) }
        log.check("wipe uses pinned root, ignores unrelated files and links and removes known grants",
                  decision == .done(note: nil) && (try? Data(contentsOf: unknown)) == sentinel
                    && (try? fm.destinationOfSymbolicLink(atPath: unrelated.path)) != nil
                    && !fm.fileExists(atPath: intents.appendingPathComponent(id + ".json").path)
                    && other.read(now: now).value?.active?.id == otherID)
        try fm.removeItem(at: unrelated)
        try fm.removeItem(at: unknown)
        let advanced = try store.startup(now: now).epoch
        try fm.removeItem(at: intents)
        let recreated = store.wipe(isDefault: true) { .done(note: nil) }
        log.check("wipe recreates missing intents", recreated == .done(note: nil)
                  && store.read(now: now).value?.epoch.generation == advanced.generation + 1)
        let previous = try store.startup(now: now).epoch
        let oldID = previous.issue(now: now)
        _ = try store.admit(now: now, generation: previous.generation, id: oldID, authority: .terminal, token: nil)
        let generation = folder.appendingPathComponent("generation")
        try Data("damaged".utf8).write(to: generation)
        let reset = store.wipe(isDefault: true) { .done(note: nil) }
        let fresh = try store.startup(now: now)
        log.check("invalid generation invalidates all records and rotates the signing seed",
                  reset == .done(note: nil) && fresh.records.isEmpty && fresh.epoch.seed != previous.seed
                    && !fresh.epoch.accepts(oldID, now: now))
        try fm.removeItem(at: generation)
        try fm.createSymbolicLink(at: generation, withDestinationURL: other.root)
        var called = false
        let refused = store.wipe(isDefault: true) { called = true; return .done(note: nil) }
        guard case .refused(let repair) = refused else { throw ExitCode(1) }
        log.check("failed invalidation identifies the store needing repair before phone commit",
                  !called && repair.contains(generation.path))
    }

    func selectionChecks(_ log: HostCheckLog) throws {
        let store = try isolatedStore()
        let now = Self.instant
        let epoch = try store.startup(now: now).epoch
        func publish(_ manifest: ReleaseSigning.Manifest) throws -> UpgradeSelection {
            let observation = UpgradeObservation.verified(manifest, now: now, floor: nil)
            try store.transaction(now: now) { files, _ in try files.write(observation, "check.json") }
            return observation.selection
        }
        func request(_ id: String, _ token: String) throws -> UpgradeIntentStore.Admission {
            guard let reply = try store.admit(now: now, generation: epoch.generation, id: id, authority: .terminal, token: token)
            else { throw ExitCode(1) }
            return reply
        }
        let original = try publish(Self.manifest(renewal: -60))
        let first = try request(epoch.issue(now: now), original.token)
        var included = "", excluded = ""
        let cases: [(String, ReleaseSigning.Manifest, Bool)] = [
            ("date-only renewal", Self.manifest(), true),
            ("other signed metadata", Self.manifest(channel: "test-other"), true),
            ("version", Self.manifest(version: "9.9.22"), false),
            ("sequence", Self.manifest(sequence: 1000), false),
            ("url", Self.manifest(url: "https://invalid.example/other"), false),
            ("size", Self.manifest(size: 2), false),
            ("sha256", Self.manifest(artifact: "b"), false)
        ]
        for (label, manifest, same) in cases {
            let current = try publish(manifest)
            var copy = first.intent
            copy.revalidate(current, now: now)
            let id = epoch.issue(now: now)
            if same {
                included = id
                log.check("\(label) content digest", (current.cli?.contentDigest == original.cli?.contentDigest) == (label == "date-only renewal"))
            } else {
                excluded = id
                log.check("\(label) rejects old token", refuses(.superseded) { _ = try request(id, original.token) })
            }
            let joined = try request(id, same ? original.token : current.token)
            let excludedSteps: [UpgradeIntent.Kind] = same ? [] : [.cli]
            let state: UpgradeIntent.State = same ? .waiting : .superseded
            log.check("\(label) agrees across display, admission, join and revalidation",
                      (current == original) == same && (current.token == original.token) == same && joined.joined
                        && joined.excluded == excludedSteps && copy.steps.first?.state == state)
        }
        let a = try request(included, original.token)
        let b = try request(excluded, original.token)
        log.check("lost join replies preserve per-alias exclusions for the same authority",
                  a.joined && b.joined && a.excluded.isEmpty && b.excluded == [.cli]
                    && a.intent.grants.count == 1 && b.intent.aliases.count == cases.count)
    }

    func publicationChecks(_ log: HostCheckLog) throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let now = Self.instant
        let epoch = try store.startup(now: now).epoch
        let id = epoch.issue(now: now)
        let manifest = Self.manifest()
        let selection = UpgradeObservation.verified(manifest, now: now, floor: nil).selection
        guard let target = selection.cli else { throw ExitCode(1) }
        let pair = UpgradeBarrier.Identity(binarySHA256: String(repeating: "a", count: 64),
                                           bundleHash: String(repeating: "b", count: 64))
        let evidence = UpgradeIntent.Evidence(target: target, pair: pair, executable: store.root.appendingPathComponent("cli").path)
        var attempts = 0
        let publication = IntentPublication(id: id, generation: epoch.generation, work: 0, evidence: evidence,
                                             manifest: manifest, cancellation: UpgradeCancelFlag(),
                                             clock: { attempts += 1; return now + attempts })
        var installing = UpgradeIntent(id: id, generation: epoch.generation, now: now, selection: selection, authority: .terminal)
        installing.evidence = evidence
        installing.barrierID = publication.barrierID
        installing.steps[0].state = .installing
        try store.transaction(now: now) { files, _ in try files.save(installing) }

        let url = store.root.appendingPathComponent("upgrade/intents/\(id).json")
        func hold() throws -> ProfileFileLock {
            let lock = store.root.appendingPathComponent("upgrade/intents.lock")
            guard case .acquired(let held) = ProfileFileLock.take(lock) else { throw ExitCode(1) }
            return held
        }
        var waits: [useconds_t] = []
        let before = try Data(contentsOf: url)
        let persistent = try hold()
        defer { persistent.release() }
        let busy = refuses(.busy) { try publication.placed(in: store) { waits.append($0) } }
        persistent.release()
        let after = try Data(contentsOf: url)
        log.check("persistent intents.lock contention leaves installing unchanged after five waits",
                  busy && attempts == 6 && waits == Array(repeating: 10_000, count: 5)
                    && before == after && store.read(now: now).value?.active?.cli?.state == .installing)

        attempts = 0
        waits.removeAll()
        let reader = try hold()
        defer { reader.release() }
        try publication.placed(in: store) { delay in
            waits.append(delay)
            reader.release()
            guard case .acquired(let replacement) = MemoryReplacementLock.tryExclusive() else { throw ExitCode(1) }
            replacement.release()
        }
        let saved = try store.lookup(now: now, id: id)?.intent
        log.check("brief intents.lock contention publishes restart_pending for the matching intent",
                  attempts == 2 && waits == [10_000] && saved?.id == id && saved?.generation == epoch.generation
                    && saved?.barrierID == publication.barrierID && saved?.evidence == evidence
                    && saved?.cli?.state == .restartPending && saved?.updated == now + 2)

        attempts = 0
        waits.removeAll()
        let duplicate = refuses(.stale) { try publication.placed(in: store) { waits.append($0) } }
        log.check("restart_pending is never published twice",
                  duplicate && attempts == 1 && waits.isEmpty && store.read(now: now).value?.active?.updated == now + 2)

        try store.transaction(now: now) { files, _ in try files.save(installing) }
        attempts = 0
        waits.removeAll()
        let held = try hold()
        defer { held.release() }
        let stale = refuses(.stale) {
            try publication.placed(in: store) { delay in
                waits.append(delay)
                held.release()
                var superseded = installing
                superseded.finish(.superseded, code: "superseded", now: now + 1)
                try store.transaction(now: now + 1) { files, _ in try files.save(superseded) }
            }
        }
        log.check("publication retry leaves a superseded intent untouched",
                  stale && attempts == 2 && waits == [10_000] && store.read(now: now).value?.find(id)?.cli?.state == .superseded)

        attempts = 0
        waits.removeAll()
        let missing = UpgradeIntentStore(root: store.root.appendingPathComponent("missing"))
        let unreadable = refuses(.unreadable) { try publication.placed(in: missing) { waits.append($0) } }
        log.check("unreadable intent store fails publication without retry", unreadable && attempts == 1 && waits.isEmpty)
    }

    func durabilityChecks(_ log: HostCheckLog) throws {
        let store = try isolatedStore()
        let now = Self.instant
        var flushes = 0
        HostDir.failReplaceFlushForTesting = { name in
            guard name == "generation" else { return false }
            flushes += 1
            return flushes == 1
        }
        defer { HostDir.failReplaceFlushForTesting = nil }
        let epoch = try store.startup(now: now).epoch
        log.check("post-rename generation retry confirms durability", flushes == 2)
        let id = epoch.issue(now: now), alias = epoch.issue(now: now)
        func uncertain(_ expected: String, _ body: () throws -> Void) -> Bool {
            do { try body(); return false }
            catch let result as UpgradeIntentStore.Uncertain { return result.operationID == expected }
            catch { return false }
        }
        HostDir.failReplaceFlushForTesting = { $0 == id + ".json" }
        for operation in [id, alias] {
            let ambiguous = uncertain(operation) {
                _ = try store.admit(now: now, generation: epoch.generation, id: operation, authority: .terminal, token: nil)
            }
            let replay = uncertain(operation) {
                _ = try store.admit(now: now, generation: epoch.generation, id: operation, authority: .terminal, token: nil)
            }
            let lookup = uncertain(operation) { _ = try store.lookup(now: now, id: operation) }
            log.check("uncertain \(operation == id ? "admission" : "join") remains uncertain on replay and lookup",
                      ambiguous && replay && lookup && store.read(now: now).value?.find(operation)?.id == id)
        }
        let cancelled = uncertain(alias) { _ = try store.cancel(now: now, generation: epoch.generation, id: alias) }
        let repeated = uncertain(alias) { _ = try store.cancel(now: now, generation: epoch.generation, id: alias) }
        let lookup = uncertain(id) { _ = try store.lookup(now: now, id: id) }
        log.check("uncertain cancellation by alias stays unconfirmed by either id",
                  cancelled && repeated && lookup && store.read(now: now).value?.find(alias)?.outcome == "cancelled")
        var confirmations = 0
        HostDir.failReplaceFlushForTesting = { name in
            if name == id + ".json" { confirmations += 1 }
            return false
        }
        let confirmed = try store.lookup(now: now, id: alias)
        let final = try store.cancel(now: now, generation: epoch.generation, id: id)
        let replay = try store.admit(now: now, generation: epoch.generation, id: alias, authority: .terminal, token: nil)
        log.check("lookup, cancel and replay confirm the same mutation once flushing recovers",
                  confirmations == 3 && confirmed?.intent.outcome == "cancelled" && final.outcome == "cancelled"
                    && replay?.intent.outcome == "cancelled" && replay?.intent.aliases == [alias])
        HostDir.failReplaceFlushForTesting = { $0 == "generation" }
        let decision = store.wipe(isDefault: true) { .done(note: nil) }
        guard case .notKnown(let why, false) = decision else { throw ExitCode(1) }
        log.check("uncertain generation retains the wipe witness and names the repair",
                  why.contains(store.root.path) && store.read(now: now).value == nil)
        HostDir.failReplaceFlushForTesting = nil
        let recovered = try store.startup(now: now)
        log.check("generation recovery flushes before removing grants", recovered.epoch.generation == epoch.generation + 1
                  && recovered.records.isEmpty)
    }
}
