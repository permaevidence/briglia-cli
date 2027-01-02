import ArgumentParser
import BrigliaLink
import Foundation

extension UpgradeIntentSelftest {
    /// Each scenario owns its private command name, roots, trust file and
    /// process lifetime. In particular, a parked restart never needs a reset.
    func roundEightBMatrix(binary: URL) throws {
        var scenarios = ["ordinary", "coordinated"]
        for exit in ["signal", "host"] {
            scenarios += ["report", "check", "explicit-check", "before", "after", "ordinary-before", "ordinary-after"].map { exit + "-" + $0 }
        }
        for scenario in scenarios {
            let home = binary.deletingLastPathComponent().appendingPathComponent(scenario).appendingPathComponent(binary.lastPathComponent)
            var env = HostContractLab.cleanEnvironment(root: home.path)
            env["CFFIXED_USER_HOME"] = home.path
            env["BRIGLIA_RELEASE_TRUST_FILE"] = home.appendingPathComponent("d/briglia/test-trust.json").path
            env["BRIGLIA_INTENT_8B_FIXTURE"] = scenario
            env["BRIGLIA_TEST_UPGRADE_WAIT_SECONDS"] = "0.01"
            env[PhoneExperiment.key] = "0"
            let result = HostContractLab.run([binary.path, "__upgrade-intent-selftest", "--child"],
                                             environment: env, timeout: 35)
            guard result.status == 0, result.output.contains("passed " + scenario) else {
                print("Failed \(scenario) (\(result.status)): \(result.output)")
                throw ExitCode(1)
            }
            print("✔ \(scenario)")
        }
    }

    @MainActor func roundEightBChild(_ scenario: String) async throws {
        guard !CoordinationMode.active, ReleaseTrustStore.fileURL.standardizedFileURL.resolvingSymlinksInPath().path
                == StoragePaths.dataRoot.appendingPathComponent("test-trust.json").standardizedFileURL.resolvingSymlinksInPath().path
        else { throw ExitCode(1) }
        UpgradeService.restartInterceptForTesting = { Foundation.exit(1) }
        if scenario == "ordinary" || scenario == "coordinated" {
            if scenario == "coordinated" { try registerExtra() }
            let log = HostCheckLog()
            try await ordinaryCommands(log, coordinated: scenario == "coordinated")
            guard log.failures == 0 else { throw ExitCode(1) }
            print("passed " + scenario)
        } else {
            try await gracefulShutdown(scenario)
        }
    }

    @MainActor private func ordinaryCommands(_ log: HostCheckLog, coordinated: Bool) async throws {
        let fm = FileManager.default
        let manager = ConversationManager()
        let clock = Clock()
        manager.upgradeClock = { clock.now }
        let telegram = SVRecordingChannel(kind: .telegram)
        manager.pairedChatId = 456
        manager._svRegisterChannel(telegram)
        let incoming = try JSONDecoder().decode(TelegramUpdate.self, from: Data(#"""
        {"update_id":1,"message":{"message_id":1,"date":123,"chat":{"id":456,"type":"private"},
         "from":{"id":456,"first_name":"Fixture","is_bot":false},"text":"/upgrade"}}
        """#.utf8))
        let store = UpgradeIntentStore.live
        _ = try store.startup(now: clock.now)
        guard let platform = UpgradeService.platformKey, CoordinationMode.active == coordinated else { throw ExitCode(1) }
        let checking = coordinated ? ["🔎 Checking for an update… (/status shows progress; /upgrade cancel stops it before anything is installed)"] : []
        let pause = " every assistant on this computer pauses at a quiet moment first (up to 10 minutes). /status shows who is still busy; /upgrade cancel stops waiting."
        let progress = checking + ["⬇ Updating \(adaCLIVersion) → 9.9.21…" + (coordinated ? pause : "")]
        let trust = ReleaseTrustStore.fileURL
        let staged = try Fixture.pair(StoragePaths.dataRoot.appendingPathComponent("candidate"), sequence: 999, version: "9.9.21")
        UpgradeService.ordinaryHostMaximumForTesting = 1
        UpgradeService.downloadDigestForTesting = { throw URLError(.notConnectedToInternet) }
        for origin in [UpgradeIntent.OrdinaryOrigin.terminal, .telegram] {
            @MainActor func run(_ name: String, _ code: String, _ replies: [String]) async {
                clock.now += 1
                let received: [String]
                if origin == .terminal {
                    received = await manager.handleTerminalCommand("/upgrade") ?? []
                } else {
                    let before = telegram.delivered.count
                    await manager.processPolledUpdate(incoming)
                    await manager.upgradeCoordinatorTask?.value
                    received = Array(telegram.delivered.dropFirst(before))
                }
                let status = UpgradeStatus(now: clock.now, blocked: false)
                let records = status.snapshot?.records.filter { $0.updated == clock.now } ?? []
                let compact = status.phone?.member("settled")
                let steps = compact?.member("steps")?.arrayValue
                // Foundation includes platform-specific diagnostics for the missing executable, and for one that can't be moved.
                let start = ["absent binary": "✖ Update failed: install failed mid-swap (", "journal first rename": "✖ Update cancelled: install failed ("][name]
                let textMatches = start.map {
                    Array(received.dropLast()) == progress && received.last?.hasPrefix($0) == true && received.last?.hasSuffix(replies.last ?? "") == true
                } ?? (received == replies)
                log.check("\(origin) \(name)", textMatches && records.count == 1
                          && records.first?.ordinaryOrigin == origin && records.first?.cli?.outcome == code
                          && compact?.member("origin") == .string(origin.rawValue) && steps?.count == 1
                          && steps?.first?.member("state") == .string("failed")
                          && steps?.first?.member("outcome") == .string(code),
                          "received \(received), history \(String(describing: records.first?.cli?.outcome))")
            }
            for (minimum, code) in [(2, "needs_newer_host"), (0, "manifest_invalid")] {
                var candidate = Self.manifest()
                var object = try JSONSerialization.jsonObject(with: candidate.payload) as! [String: Any]
                object["min_host_api"] = minimum
                candidate.payload = try JSONSerialization.data(withJSONObject: object)
                UpgradeService.ordinaryFeedForTesting = { candidate }
                await run("host gate \(minimum)", code, checking + ["✖ Update check failed: \(code)"])
            }
            UpgradeService.ordinaryFeedForTesting = {
                try ReleaseSigning.verifyEnvelope(Data("{}".utf8), policy: .effective)
            }
            await run("invalid envelope", "manifest_invalid", checking + ["✖ Update check failed: malformed release envelope: not a valid envelope JSON object"])
            let offline = URLError(.notConnectedToInternet)
            UpgradeService.ordinaryFeedForTesting = { throw offline }
            await run("check offline", "offline", checking + ["✖ Update check failed: \(offline.localizedDescription)"])
            let base = Self.manifest()
            UpgradeService.ordinaryFeedForTesting = { base }
            if fm.fileExists(atPath: trust.path) { try fm.removeItem(at: trust) }
            try fm.createDirectory(at: trust, withIntermediateDirectories: false)
            let unreadable = "this computer's release-trust record (\(trust.path)) cannot be read (not a regular file) — no new release is accepted until it can be read"
            await run("unreadable trust", "trust_refused", checking + ["✖ Update check failed: " + unreadable])
            try fm.removeItem(at: trust)
            UpgradeService.ordinaryFeedForTesting = {
                .init(schema: base.schema, channel: base.channel, sequence: base.sequence, version: base.version,
                      published: base.published, expires: base.expires, platforms: [:], payload: base.payload)
            }
            let noBuild = "✖ Release 9.9.21 has no \(platform) build yet" + (coordinated ? "." : " — try again later (ARM builds trail by ~1 hour).")
            await run("no platform", "no_build", checking + [noBuild])
            UpgradeService.ordinaryFeedForTesting = { base }
            UpgradeService.downloadDigestForTesting = { throw offline }
            await run("download offline", "offline", progress + ["✖ Update failed: \(offline.localizedDescription)"])
            let denied = POSIXError(.EACCES)
            UpgradeService.downloadDigestForTesting = { throw denied }
            await run("download permission", "unwritable", progress + ["✖ Update failed: \(denied.localizedDescription)"])
            UpgradeService.downloadDigestForTesting = { String(repeating: "b", count: 64) }
            await run("checksum", "manifest_invalid", progress + ["✖ Update failed: checksum mismatch — download corrupted or tampered with; nothing was changed"])
            let flag = manager.upgradeCancelFlag
            if coordinated {
                let old = try Fixture.pair(StoragePaths.dataRoot.appendingPathComponent(origin.rawValue), sequence: 138, version: "0.2.83")
                manager.upgradeExecutableForTesting = old.binary
                let original = UpgradeBarrier.identity(binary: old.binary, bundle: old.bundle)
                UpgradeService.stageOverrideForTesting = { _ in staged }
                let session = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "session", sessionKind: "menu", profile: "default")
                await run("coordinated timeout", "busy_return", progress + ["✖ Update cancelled: waited 0 minutes; still busy: ‘Default’ has menu open. Nothing was changed."])
                session.release()
                UpgradeJournal.failSecondCopyForTesting = true
                await run("placement copy", "unwritable", progress + ["✖ Update cancelled: \(POSIXError(.ENOSPC).localizedDescription)"])
                UpgradeJournal.failSecondCopyForTesting = false
                UpgradeService.swapHookForTesting = { event, _ in if event == "locked" { flag.set() } }
                await run("cancel under lock", "cancelled_user", progress + ["✖ Update cancelled: cancelled by the user before anything was installed"])
                if getuid() != 0 {  // root may write there anyway
                    let folder = old.binary.deletingLastPathComponent().path
                    UpgradeService.swapHookForTesting = { event, _ in if event == "installing" { chmod(folder, 0o500) } }
                    await run("journal first rename", "unwritable", progress + ["); the previous version is still installed"])
                    chmod(folder, 0o700)
                } else { print("· not as root: \(origin) journal first rename") }
                let unmoved = UpgradeBarrier.automaticRefusal(999)
                UpgradeService.swapHookForTesting = { event, _ in if event == "binary-aside" { flag.set() } }
                let bad = try Fixture.pair(StoragePaths.dataRoot.appendingPathComponent("bad-" + origin.rawValue), sequence: 999, version: "9.9.21")
                try fm.removeItem(at: bad.bundle.appendingPathComponent("999"))
                UpgradeService.stageOverrideForTesting = { _ in bad }
                await run("journal rollback despite late cancel", "rolled_back", progress + ["✖ Update cancelled: install failed (the installed build failed its resource check); the previous version is still installed"])
                log.check("\(origin) journal restored original pair", original != nil && UpgradeBarrier.current()?.rolledBack == original
                          && UpgradeBarrier.identity(binary: old.binary, bundle: old.bundle) == original)
                log.check("\(origin) journal: only that one is remembered as put back", unmoved == nil && UpgradeBarrier.automaticRefusal(999) == .putBack)
                UpgradeBarrier.tookIn(999)
                UpgradeService.swapHookForTesting = nil
                UpgradeService.stageOverrideForTesting = { _ in
                    try ReleaseTrustStore.store(1000, domain: ReleasePolicy.effective.trustDomain)
                    return staged
                }
                await run("changed floor", "trust_refused", progress + ["✖ Update cancelled: the release (sequence 999) is older than this computer's trusted floor 1000; refusing"])
                try fm.removeItem(at: trust)
                UpgradeService.stageOverrideForTesting = nil
            } else {
                try await standaloneFailures(log, candidate: staged, flag: flag, progress: progress, run: run)
            }
        }
    }
}

extension UpgradeIntentSelftest {
    @MainActor private func standaloneFailures(_ log: HostCheckLog, candidate: StagedUpgrade, flag: UpgradeCancelFlag,
                                               progress: [String], run: @MainActor (String, String, [String]) async -> Void) async throws {
        enum Component { case old, new, absent }
        struct Scenario {
            let name: String
            var binary = true
            var bundle = true
            var fault = "verify"
            var cleanup: String?
            var finalBinary: Component = .old
            var finalBundle: Component = .old
            var code = "unknown_outcome"
        }
        let cases = [
            Scenario(name: "first rename", fault: "binary-aside", code: "unwritable"),
            Scenario(name: "absent binary", binary: false, finalBinary: .absent),
            Scenario(name: "absent bundle", bundle: false, fault: "bundle-in", finalBundle: .absent),
            Scenario(name: "absent bundle and failed cleanup", bundle: false, cleanup: "remove-bundle", finalBundle: .new),
            Scenario(name: "binary remains", cleanup: "remove-binary", finalBinary: .new),
            Scenario(name: "bundle remains", cleanup: "remove-bundle", finalBundle: .new),
            Scenario(name: "binary not returned", cleanup: "return-binary", finalBinary: .absent),
            Scenario(name: "bundle not returned", cleanup: "return-bundle", finalBundle: .absent),
            Scenario(name: "rollback after binary placement", fault: "bundle-in", code: "rolled_back"),
            Scenario(name: "rollback after both placements", code: "rolled_back")
        ]
        let fm = FileManager.default
        defer {
            UpgradeService.standalonePairForTesting = nil
            UpgradeService.standaloneFaultForTesting = nil
            UpgradeService.swapHookForTesting = nil
        }
        for scenario in cases {
            let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
            let installed = try Fixture.pair(root, sequence: 138, version: "0.2.83")
            guard let before = UpgradeBarrier.identity(binary: installed.binary, bundle: installed.bundle),
                  let new = UpgradeBarrier.identity(binary: candidate.binary, bundle: candidate.bundle), before != new else { throw ExitCode(1) }
            if !scenario.binary { try fm.removeItem(at: installed.binary) }
            if !scenario.bundle { try fm.removeItem(at: installed.bundle) }
            func components(_ binary: Component, _ bundle: Component) -> Bool {
                let b = UpgradeBarrier.sha256(file: installed.binary)
                let r = UpgradeBarrier.bundleHash(installed.bundle)
                return b == (binary == .old ? before.binarySHA256 : binary == .new ? new.binarySHA256 : nil)
                    && r == (bundle == .old ? before.bundleHash : bundle == .new ? new.bundleHash : nil)
                    && fm.fileExists(atPath: installed.binary.path) == (binary != .absent)
                    && fm.fileExists(atPath: installed.bundle.path) == (bundle != .absent)
            }
            let initial = components(scenario.binary ? .old : .absent, scenario.bundle ? .old : .absent)
            UpgradeService.standalonePairForTesting = (candidate, installed.binary)
            let late = TransportFlag(), noted = TransportFlag()
            UpgradeService.standaloneFaultForTesting = { point in
                // An interruption in this moment would leave what is there now.
                if UpgradeBarrier.automaticRefusal(999) != .putBack { noted.turnOff() }
                if point == scenario.fault {
                    if !flag.set() { late.turnOff() }
                    throw UpgradeService.UpgradeError(message: point)
                }
                if point == scenario.cleanup { throw UpgradeService.UpgradeError(message: point) }
            }
            let advice: String
            switch scenario.code {
            case "rolled_back": advice = " — previous version restored, still on \(adaCLIVersion)"
            case "unwritable": advice = " — nothing was changed, still on \(adaCLIVersion)"
            default: advice = " AND restoring the previous version failed — reinstall with the curl installer"
            }
            let reply = scenario.binary ? "✖ Update failed: install failed mid-swap (\(scenario.fault))" + advice : ")" + advice
            await run(scenario.name, scenario.code, progress + [reply])
            log.check(scenario.name + " before and after", initial && (!scenario.binary || !late.isOn)
                      && components(scenario.finalBinary, scenario.finalBundle))
            let moved = scenario.binary && scenario.fault != "binary-aside"
            log.check(scenario.name + ": remembered whenever something was moved and the version isn't in place",
                      UpgradeBarrier.automaticRefusal(999) == (moved ? .putBack : nil))
            log.check(scenario.name + ": from before the first move on, so that no interruption loses it", noted.isOn)
            UpgradeBarrier.tookIn(999)
        }
        try await standaloneNotes(log, candidate: candidate)
        let installed = try Fixture.pair(StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString), sequence: 138, version: "0.2.83")
        UpgradeService.standaloneFaultForTesting = nil
        UpgradeService.standalonePairForTesting = (candidate, installed.binary)
        UpgradeService.swapHookForTesting = { point, _ in if point == "locked" { flag.set() } }
        let old = UpgradeBarrier.identity(binary: installed.binary, bundle: installed.bundle)
        await run("before publication", "cancelled_user", progress + ["✖ Update failed: Update cancelled."])
        log.check("pre-decision cancellation leaves both originals", old != nil
                  && old == UpgradeBarrier.identity(binary: installed.binary, bundle: installed.bundle))
    }
    /// The same installation without `/upgrade` around it.
    @MainActor private func standaloneNotes(_ log: HostCheckLog, candidate: StagedUpgrade) async throws {
        let note = UpgradeBarrier.Paths.live.putBack
        func place(_ fault: String? = nil, _ other: StagedUpgrade? = nil) async throws -> (error: Error?, old: Bool, new: Bool) {
            let candidate = other ?? candidate
            let installed = try Fixture.pair(StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString), sequence: 138, version: "0.2.83")
            let before = UpgradeBarrier.identity(binary: installed.binary, bundle: installed.bundle)
            UpgradeService.standalonePairForTesting = (candidate, installed.binary)
            UpgradeService.standaloneFaultForTesting = { if $0 == fault { throw UpgradeService.UpgradeError(message: $0) } }
            var failed: Error?
            do {
                try await UpgradeService.downloadAndInstall(.init(version: candidate.version, sequence: candidate.sequence, url: "", sha256: "", size: 0),
                                                            allowSudo: false, progress: { _ in })
            } catch { failed = error }
            let after = UpgradeBarrier.identity(binary: installed.binary, bundle: installed.bundle)
            return (failed, after == before, after == UpgradeBarrier.identity(binary: candidate.binary, bundle: candidate.bundle))
        }
        mkdir(note.path, 0o700)
        let blocked = try await place()
        rmdir(note.path)
        log.check("if it can't be noted, nothing is moved", blocked.old && blocked.error.map { UpgradeService.Failure.classify($0).code } == "unwritable",
                  blocked.error.map { "\($0)" } ?? "installed")
        try UpgradeBarrier.wasPutBack("9.9.20", 998)
        let unmoved = try await place("binary-aside")
        log.check("what was noted of another version is there again when nothing is moved", unmoved.old && unmoved.error != nil
                    && UpgradeBarrier.automaticRefusal(998) == .putBack && UpgradeBarrier.automaticRefusal(999) == nil)
        let good = try await place()
        log.check("an update that simply works leaves no note behind", good.new && good.error == nil && !FileManager.default.fileExists(atPath: note.path),
                  good.error.map { "\($0)" } ?? "")
        // A newer version was put back, and then somebody installs an older one.
        let older = try Fixture.pair(StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString), sequence: 998, version: "9.9.20")
        try UpgradeBarrier.wasPutBack("9.9.21", 999)
        let undone = try await place("bundle-in", older)
        log.check("an older version that is put back as well: both are remembered", undone.old && undone.error != nil
                    && UpgradeBarrier.automaticRefusal(999) == .putBack && UpgradeBarrier.automaticRefusal(998) == .putBack && UpgradeBarrier.automaticRefusal(1000) == nil)
        let taken = try await place(nil, older)
        log.check("an older version that simply works: the newer one is still remembered", taken.new && taken.error == nil
                    && UpgradeBarrier.automaticRefusal(999) == .putBack, taken.error.map { "\($0)" } ?? "")
        UpgradeBarrier.tookIn(999)
    }
}
