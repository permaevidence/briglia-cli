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

    func directoryChecks(_ log: HostCheckLog) throws {
        let fm = FileManager.default
        let now = Self.instant
        for mask: mode_t in [0o277, 0o777] {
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
        try fm.createSymbolicLink(at: link, withDestinationURL: other.root)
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
                    && !fm.fileExists(atPath: other.root.appendingPathComponent("upgrade").path))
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
            log.check("uncertain \(operation == id ? "admission" : "join") is visible by operation id",
                      ambiguous && store.read(now: now).value?.find(operation)?.id == id)
        }
        let cancelled = uncertain(alias) { _ = try store.cancel(now: now, generation: epoch.generation, id: alias) }
        log.check("uncertain cancellation by alias", cancelled && store.read(now: now).value?.find(alias)?.outcome == "cancelled")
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
