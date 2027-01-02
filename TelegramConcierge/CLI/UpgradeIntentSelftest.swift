import ArgumentParser
import BrigliaLink
import Foundation

struct UpgradeIntentSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "__upgrade-intent-selftest", shouldDisplay: false)
    @Flag(help: .hidden) var child = false
    /// One part alone. That never counts as the whole group.
    @Option(help: .hidden) var part: Part?

    /// Each part runs in a process and folders of its own: one that ends early, or leaves something behind, takes no other
    /// with it, and one run tells about all of them.
    enum Part: String, CaseIterable, ExpressibleByArgument {
        case storage, wait, automatic
        case engineLooks = "engine-looks", engineClock = "engine-clock", enginePutBack = "engine-put-back"
        case engineOthers = "engine-others", engineWithdrawn = "engine-withdrawn"
        case worker, execution, commands
        case hostIdentities = "host-identities", host, adoption, receiver
        case hostRecovery = "host-recovery", ordinaryResults = "ordinary-results", handover, adoptionDependencies = "adoption-dependencies"
        case crashes, shutdowns

        /// Only the Mac app starts an update by itself, and only a Mac app has a signature to check.
        var onlyOnMac: Bool {
            switch self {
            case .engineLooks, .engineClock, .enginePutBack, .engineOthers, .engineWithdrawn, .hostIdentities: true
            default: false
            }
        }
        /// The last line of a part. Without it the part didn't get to its end, whatever its exit code says.
        var ending: String { "Part \(rawValue) ran to its end:" }
    }

    static let prefix = "briglia-mw-upgrade-"
    static let instant = 1_800_000_000
    static let testAdoptionID = String(repeating: "a", count: 32)

    /// Also used by the paired XE/XR fixtures. Prime the actual observation
    /// so their immediate phone reply is independent of task scheduling.
    final class Clock {
        private let lock = NSLock()
        private var value = UpgradeIntentSelftest.instant
        var now: Int {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
        @MainActor func prepare(_ manager: ConversationManager) {
            manager.upgradeClock = { self.now }
            ConversationManager.upgradeFetchForTesting = { UpgradeIntentSelftest.manifest() }
            let check = UpgradeObservation.verified(UpgradeIntentSelftest.manifest(), now: now, floor: nil)
            try? UpgradeIntentStore.live.transaction(now: now, startup: true) { files, _ in try files.write(check, "check.json") }
        }
    }

    static func manifest(version: String = "9.9.21", sequence: Int = 999, artifact: String = "a",
                         url: String = "https://invalid.example/test", size: Int64 = 1,
                         renewal: Int = 0, channel: String = "test", wait: Any? = nil, minimum: Int? = nil) -> ReleaseSigning.Manifest {
        let d = Date(timeIntervalSince1970: Double(instant + renewal))
        let expires = d.addingTimeInterval(86400)
        let build = ReleaseSigning.Manifest.Platform(url: url, sha256: String(repeating: artifact, count: 64), size: size)
        let platform = UpgradeService.platformKey ?? "test"
        let dates = ISO8601DateFormatter()
        let fields: [String: Any] = ["url": url, "sha256": build.sha256, "size": size]
        var payload: [String: Any] = [
            "schema": 1, "channel": channel, "sequence": sequence, "version": version,
            "published": dates.string(from: d), "expires": dates.string(from: expires), "platforms": [platform: fields]
        ]
        payload["autoWaitHours"] = wait
        payload["min_host_api"] = minimum
        return ReleaseSigning.Manifest(schema: 1, channel: channel, sequence: sequence, version: version,
                                       published: d, expires: expires, platforms: [platform: build],
                                       payload: try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
    }

    @MainActor func run() async throws {
        guard adaCLIVersion.hasSuffix("-dev") else { throw ExitCode(1) }
        if !child {
            #if os(macOS)
            let here = Part.allCases
            #else
            let here = Part.allCases.filter { !$0.onlyOnMac }
            print("Not on this system: \(Part.allCases.filter(\.onlyOnMac).map(\.rawValue).joined(separator: ", "))")
            #endif
            var passed = 0, problems: [String] = []
            for one in part.map({ [$0] }) ?? here {
                do {
                    let result = try runPart(one)
                    passed += result.passed
                    if let problem = result.problem { problems.append("✖ part \(one.rawValue) \(problem)") }
                } catch { problems.append("✖ part \(one.rawValue) couldn't be started: \(error)") }
            }
            TestPrefsDomains.finalSweep()
            guard problems.isEmpty else {
                print(problems.joined(separator: "\n"))
                throw ExitCode(1)
            }
            print(part.map { "Only part \($0.rawValue) passed" } ?? "All \(passed) upgrade intent checks passed")
            return
        }
        let domain = ProcessInfo.processInfo.processName
        if AssistantProfile.isExtra, domain.hasPrefix(Self.prefix),
           MachinePaths.defaultDataRoot().path.hasSuffix("/\(domain)/d/briglia"),
           MachinePaths.defaultConfigRoot().path.hasSuffix("/\(domain)/c/briglia"),
           AssistantProfile.selectedName == "work" {
            try StoragePaths.ensureRootsChecked()
            try await extraChild()
            return
        }
        guard domain.hasPrefix(Self.prefix), AssistantProfile.isDefault,
              StoragePaths.dataRoot.path.hasSuffix("/\(domain)/d/briglia"),
              StoragePaths.configRoot.path.hasSuffix("/\(domain)/c/briglia") else { throw ExitCode(1) }
        try StoragePaths.ensureRootsChecked()
        if let scenario = ProcessInfo.processInfo.environment["BRIGLIA_INTENT_8B_FIXTURE"] {
            try await roundEightBChild(scenario)
            return
        }
        if let point = ProcessInfo.processInfo.environment["BRIGLIA_INTENT_CRASH_FIXTURE"] {
            try await crashChild(point)
            return
        }
        guard let part else { throw ExitCode(1) }
        let log = HostCheckLog()
        switch part {
        case .storage:
            try storeChecks(log)
            try wipeChecks(log)
            try directoryChecks(log)
            try selectionChecks(log)
            try durabilityChecks(log)
            try publicationChecks(log)
        case .wait: try await Self.waitServiceChecks(log, root: MachinePaths.defaultDataRoot())
        case .automatic: try automaticChecks(log)
        case .engineLooks, .engineClock, .enginePutBack, .engineOthers, .engineWithdrawn:
            #if os(macOS)
            try await automaticExecutionChecks(log, part)
            #else
            throw ExitCode(1)
            #endif
        case .worker: try await workerChecks(log)
        case .execution: try await executionChecks(log)
        case .commands: try await commandChecks(log)
        case .hostIdentities:
            #if os(macOS)
            try MacAppsFixture.checkHostIdentities(development: true)
            log.check("only the signatures of the Mac app's own hosts are accepted", true)
            #else
            throw ExitCode(1)
            #endif
        case .host: try await hostUpdateChecks(log)
        case .adoption: try adoptionChecks(log)
        case .receiver: try receiverContractChecks(log)
        case .hostRecovery: try await roundFiveHostChecks(log)
        case .ordinaryResults: try ordinaryResultChecks(log)
        case .handover: try await handoverBatchCheck(log)
        case .adoptionDependencies: try await adoptionDependencyChecks(log)
        case .crashes, .shutdowns: throw ExitCode(1)  // these start processes of their own
        }
        print("\(part.ending) \(log.passed) passed, \(log.failures) failed")
        guard log.failures == 0 else { throw ExitCode(1) }
    }

    /// Runs one part. `problem`: why it doesn't count as passed.
    private func runPart(_ part: Part) throws -> (passed: Int, problem: String?) {
        let fm = FileManager.default
        let domain = Self.prefix + UUID().uuidString.lowercased()
        let root = fm.temporaryDirectory.appendingPathComponent(domain)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root); TestPrefsDomains.purge(domain) }
        let source = UpgradeService.executableURL
        let binary = root.appendingPathComponent(domain)
        if link(source.path, binary.path) != 0 { try fm.copyItem(at: source, to: binary) }
        SelftestBundle.linkBeside(binary, source: source)
        print("— part \(part.rawValue)")
        fflush(stdout)
        if part == .crashes || part == .shutdowns {
            do {
                if part == .crashes { try crashMatrix(binary: binary) } else { try roundEightBMatrix(binary: binary) }
                return (0, nil)
            } catch { return (0, "failed, see above: \(error)") }
        }
        var env = HostContractLab.cleanEnvironment(root: root.path)
        env["CFFIXED_USER_HOME"] = root.path
        env[PhoneExperiment.key] = "0"
        env.removeValue(forKey: AssistantProfile.experimentalKey)
        env.removeValue(forKey: "BRIGLIA_RELEASE_TRUST_FILE")
        let result = HostContractLab.run([binary.path, "__upgrade-intent-selftest", "--child", "--part", part.rawValue],
                                         environment: env, timeout: 100, passThrough: true)
        let lines = result.output.split(separator: "\n")
        guard let last = lines.last(where: { $0.hasPrefix(part.ending) }) else {
            // -2: it took too long and was stopped. Otherwise the last line is where it ended.
            return (0, "didn't run to its end: it ended with \(result.status), after \(lines.last ?? "nothing")")
        }
        let counts = last.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard counts.count == 2, counts[0] > 0 else { return (0, "checked nothing: \(last)") }
        guard counts[1] == 0, result.status == 0 else { return (counts[0], "ran to its end, \(counts[1]) failed, and ended with \(result.status)") }
        return (counts[0], nil)
    }

    func refuses(_ expected: UpgradeRefusal, _ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch { return (error as? UpgradeRefusal) == expected }
    }

    func storeChecks(_ log: HostCheckLog) throws {
        let store = UpgradeIntentStore.live
        let now = Self.instant
        let fm = FileManager.default
        let folder = store.root.appendingPathComponent("upgrade")
        let intents = folder.appendingPathComponent("intents")
        guard case .absent = store.read(now: now) else { throw ExitCode(1) }
        try store.startup(now: now)
        guard let epoch = store.read(now: now).value?.epoch else { throw ExitCode(1) }
        let id = epoch.issue(now: now)
        log.check("harness state classification", PrivateStorage.classify(intents.appendingPathComponent(id + ".json").path) == .harnessState)
        let telegram = UpgradeAuthority.telegram([KeychainHelper.telegramBotTokenKey: "123:test",
                                                  KeychainHelper.telegramChatIdKey: "456"])
        log.check("Telegram records bot and chat ids only", telegram == .telegram(bot: 123, chat: 456))
        func submit(_ name: String, _ at: Int) throws -> UpgradeIntentStore.Admission? {
            try store.admit(now: at, generation: epoch.generation, id: name, authority: .terminal, token: nil)
        }
        let pending = try submit(id, now)
        log.check("no observation creates a durable pending_check", pending?.intent.pending == true)
        let alias = epoch.issue(now: now + 1)
        let joined = try submit(alias, now + 1)
        let replay = try submit(alias, now + 1)
        let url = intents.appendingPathComponent(id + ".json")
        let saved = try JSONDecoder().decode(UpgradeIntent.self, from: Data(contentsOf: url))
        log.check("single-use id and alias share one atomic record, replay returns it unchanged",
                  saved.aliases == [alias] && joined?.joined == true && replay?.intent.id == id
                    && replay?.intent.aliases == [alias] && !fm.fileExists(atPath: folder.appendingPathComponent("aliases.json").path))
        log.check("unknown, expired and expired replay refused",
                  refuses(.token) { _ = try submit(String(repeating: "a", count: 32), now) }
                  && refuses(.token) { _ = try submit(epoch.issue(now: now), now + 86400) }
                  && refuses(.token) { _ = try submit(alias, now + 86401) })
        let offered = UpgradeObservation.verified(Self.manifest(), now: now, floor: nil)
        var record = saved
        record.checked(offered, now: now)
        var renewed = Self.manifest()
        renewed.payload = Data("{\"renewal\":true}".utf8)
        record.revalidate(UpgradeObservation.verified(renewed, now: now, floor: nil).selection, now: now)
        log.check("same artifact metadata renewal keeps the original selection",
                  record.steps.first?.state == .waiting && record.selection == offered.selection)
        var other = offered.selection
        other.offerID = "another-offer"
        let extra = UpgradeAuthority.telegram(bot: 123, chat: 456)
        let missing = record.join(id: epoch.issue(now: now), authority: extra, wanted: other, now: now)
        log.check("join authorizes only existing selected steps, app not_included",
                  missing == [.app] && record.steps.count == 1 && record.grants.last?.steps == [.cli]
                    && record.validity(for: .app, read: { _ in .valid }) == .revoked
                    && record.validity(for: .cli, read: { $0 == extra ? .unknown : .revoked }) == .unknown)
        let changed = UpgradeObservation.verified(Self.manifest(artifact: "b"), now: now, floor: nil)
        var bound = saved
        bound.displayed = offered.selection
        bound.checked(changed, now: now)
        log.check("stale displayed choice cannot silently select another release", bound.steps.first?.state == .superseded)
        var offline = saved
        let outage = UpgradeObservation(checkedAt: now, check: "failed", failure: "offline")
        for seconds in [900, 3600, 14400] {
            let at = offline.retryAt ?? now
            offline.checked(outage, now: at)
            log.check("pending retry in \(seconds) seconds", offline.retryAt == at + seconds)
        }
        // A check that got no answer doesn't take back what an earlier one found.
        func after(_ seconds: Int, _ failure: String?) -> UpgradeObservation {
            UpgradeObservation(checkedAt: now + seconds, check: "failed", failure: failure)
        }
        let kept = UpgradeObservation.last(of: [offered, after(60, "offline")], now: now + 60)
        log.check("an offer survives a check without an answer",
                  kept?.selection.token == offered.selection.token && kept?.checkedAt == now && kept?.failedAt == now + 60)
        log.check("an offer kept that way is checked again before anything is installed",
                  offered.fresh(now: now + 60) && kept?.fresh(now: now + 60) == false)
        log.check("a second failure and a stored one count alike",
                  UpgradeObservation.last(of: [kept!, after(90, "offline")], now: now + 90)?.failedAt == now + 90
                    && UpgradeObservation.last(of: [kept!], now: now + 90) == kept)
        log.check("an offer is kept for a day",
                  UpgradeObservation.last(of: [offered, after(86400, "offline")], now: now + 86400)?.check == "ok"
                    && UpgradeObservation.last(of: [offered, after(86401, "offline")], now: now + 86401)?.check == "failed"
                    && UpgradeObservation.last(of: [kept!], now: now + 86401)?.check == "failed")
        log.check("a refused answer takes the offer back",
                  UpgradeObservation.last(of: [offered, after(60, "manifest_invalid")], now: now + 60)?.check == "failed"
                    && UpgradeObservation.last(of: [offered, after(60, nil)], now: now + 60)?.check == "failed")
        let refused = [offered, after(60, "manifest_invalid"), after(90, "offline")]
        log.check("a refused answer counts until a good one comes",
                  UpgradeObservation.last(of: refused, now: now + 90)?.check == "failed"
                    && UpgradeObservation.last(of: refused + [.verified(Self.manifest(), now: now + 120, floor: nil)], now: now + 120)?.check == "ok")
        let nothingNew = UpgradeObservation(checkedAt: now + 30, check: "ok")
        log.check("after a check that found nothing new, a failed one is a failed check",
                  UpgradeObservation.last(of: [kept!, nothingNew], now: now + 60)?.check == "failed"
                    && UpgradeObservation.last(of: [offered, nothingNew, after(60, "offline")], now: now + 60)?.check == "failed")
        let again = UpgradeObservation.last(of: [kept!, .verified(Self.manifest(), now: now + 120, floor: nil)], now: now + 120)
        log.check("a later check that works clears the failure", again?.checkedAt == now + 120 && again?.failedAt == nil)
        Self.waitChecks(log)
        offline.checked(outage, now: offline.retryAt ?? now)
        log.check("last offline attempt settles", !offline.active && offline.steps.first?.outcome == "offline")
        record.revalidate(changed.selection, now: now)
        log.check("different artifact or app offer supersedes",
                  record.steps.first?.state == .superseded && !offered.selection.revalidated(by: other))
        let later = now + 31 * 86400
        try store.startup(now: later)
        log.check("active steps survive retention", store.read(now: later).value?.active?.id == id)
        _ = try store.cancel(now: later, generation: epoch.generation, id: alias)
        let expiry = later + 30 * 86400
        log.check("cancel by alias retained through day 30", store.read(now: expiry - 1).value?.find(id)?.outcome == "cancelled")
        try store.startup(now: expiry)
        log.check("expired record and alias removed, old mutation cannot recreate it",
                  !fm.fileExists(atPath: url.path) && store.read(now: expiry).value?.find(alias) == nil
                    && refuses(.token) { _ = try submit(alias, expiry) })
        log.check("clock correction cannot resurrect either discarded id",
                  store.read(now: now + 2).value?.epoch.expiredThrough == now + 1
                    && refuses(.token) { _ = try submit(id, now + 2) }
                    && refuses(.token) { _ = try submit(alias, now + 2) })
        try fm.createSymbolicLink(at: url, withDestinationURL: folder.appendingPathComponent("generation"))
        log.check("linked intent refused", store.read(now: now).value == nil)
        try fm.removeItem(at: url)
        try Data("damaged".utf8).write(to: url)
        if case .notKnown = store.read(now: now) { log.check("unreadable record is not empty", true) }
        else { log.check("unreadable record is not empty", false) }
        try fm.removeItem(at: url)
        let moved = folder.appendingPathComponent("moved")
        let replaced = try store.withFiles { files -> Bool in
            try fm.moveItem(at: intents, to: moved)
            try fm.createDirectory(at: intents, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: intents); try? fm.moveItem(at: moved, to: intents) }
            return refuses(.unreadable) { try files.save(saved) }
        }
        log.check("substituted plain directory refused", replaced)
        try fm.moveItem(at: intents, to: moved)
        try fm.createSymbolicLink(at: intents, withDestinationURL: moved)
        log.check("linked nested directory refused", store.read(now: now).value == nil)
        try fm.removeItem(at: intents)
        try fm.moveItem(at: moved, to: intents)
        let aside = store.root.appendingPathComponent("aside")
        try fm.moveItem(at: folder, to: aside)
        try fm.createSymbolicLink(at: folder, withDestinationURL: aside)
        log.check("linked upgrade refused", store.read(now: now).value == nil)
        try fm.removeItem(at: folder)
        try fm.moveItem(at: aside, to: folder)
    }

    func wipeChecks(_ log: HostCheckLog) throws {
        let store = UpgradeIntentStore.live
        let now = Self.instant + 2
        func view() -> UpgradeIntentStore.Snapshot? { store.read(now: now).value }
        guard let epoch = view()?.epoch else { throw ExitCode(1) }
        let id = epoch.issue(now: now)
        _ = try store.admit(now: now, generation: epoch.generation, id: id, authority: .terminal, token: nil)
        let pairing = store.root.appendingPathComponent(LinkFile.pairings.rawValue)
        try Data("original".utf8).write(to: pairing)
        defer { try? FileManager.default.removeItem(at: pairing) }
        _ = store.wipe(isDefault: false) { .done(note: nil) }
        log.check("another assistant leaves default intact", view()?.active?.id == id)
        _ = store.wipe(isDefault: true) { .refused("abort") }
        log.check("refusal preserves old generation and intent", view()?.active?.id == id && view()?.epoch.generation == epoch.generation)
        func interrupt(_ advance: Bool) throws {
            guard let old = view()?.epoch.generation else { throw ExitCode(1) }
            try store.withFiles { files in
                let pending = try PendingUpgradeWipe(root: store.root, old: old)
                try files.write(pending, "pending-wipe")
                if advance { try files.write(UpgradeGeneration(generation: old + 1), "generation") }
            }
        }
        try interrupt(false)
        log.check("unresolved wipe blocks admission", view() == nil)
        try store.startup(now: now)
        log.check("unchanged phone proves abort", view()?.active?.id == id)
        try interrupt(false)
        try Data("changed".utf8).write(to: pairing)
        try store.startup(now: now)
        log.check("committed or indeterminate crash expires all grants", view()?.records.isEmpty == true && view()?.epoch.generation == 1)
        log.check("stale generation on request and cancellation",
                  refuses(.stale) { _ = try store.admit(now: now, generation: 0, id: id, authority: .terminal, token: nil) }
                    && refuses(.stale) { _ = try store.cancel(now: now, generation: 0, id: id) })
        _ = store.wipe(isDefault: true) { .notKnown("indeterminate") }
        log.check("indeterminate phone result invalidates even on an aborted memory wipe", view()?.epoch.generation == 2)
        try FileManager.default.removeItem(at: pairing)
        try interrupt(false)
        try store.startup(now: now)
        log.check("no phone files, before commit", view()?.epoch.generation == 2)
        guard let fresh = view()?.epoch else { throw ExitCode(1) }
        _ = try store.admit(now: now, generation: fresh.generation, id: fresh.issue(now: now), authority: .terminal, token: nil)
        try interrupt(true)
        try store.startup(now: now)
        log.check("generation survived, removal resumed", view()?.epoch.generation == 3 && view()?.records.isEmpty == true)
        _ = store.wipe(isDefault: true) { .done(note: nil) }
        log.check("no phone files, committed", view()?.epoch.generation == 4)
    }
}
