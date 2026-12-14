import ArgumentParser
import Foundation

extension UpgradeIntentSelftest {
    /// Real coordinator, installer probes, placement, journal and member
    /// monitor. Only the authenticated feed and the download are local.
    @MainActor final class Fixture {
        let clock: Clock
        let manager: ConversationManager
        let owner: InstanceLease
        let executable: URL
        let staged: StagedUpgrade
        let member: MemberLease?
        let root: URL
        let old: UpgradeBarrier.Identity

        init(_ manager: ConversationManager, clock: Clock, coordinated: Bool = false,
             root: URL = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)) throws {
            guard adaCLIVersion.hasSuffix("-dev"), UpgradeCoordinator.runOverrideForTesting == nil,
                  root.path.hasPrefix(StoragePaths.dataRoot.path + "/") else { throw ExitCode(1) }
            self.clock = clock
            self.manager = manager
            self.root = root
            let installed = try Self.pair(root.appendingPathComponent("install"), sequence: 138, version: "0.2.83")
            executable = installed.binary
            old = UpgradeBarrier.identity(binary: installed.binary, bundle: installed.bundle)!
            staged = try Self.pair(root.appendingPathComponent("download"), sequence: 999, version: "9.9.21")
            guard SoloPublication.enter() else { throw ExitCode(1) }
            if coordinated {
                member = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant", sessionKind: "daemon", profile: "default")
            } else { member = nil }
            owner = try InstanceLease.acquire(label: "intent-executor").get()
            MemberEntry.setTestMember(member)
            manager.startUpgradeMonitor(poll: 0.05)
            clock.prepare(manager)
            UpgradeWork.shared.useClockForTesting { Double(clock.now) }
            UpgradeService.stageOverrideForTesting = { [staged = self.staged] _ in staged }
            manager.upgradeExecutableForTesting = executable
        }

        static func pair(_ base: URL, sequence: Int, version: String) throws -> StagedUpgrade {
            let bin = base.appendingPathComponent("briglia")
            let bundle = base.appendingPathComponent(BundleCheck.bundleName)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let script = """
            #!/bin/sh
            case "$1" in
            __release-identity) echo '{"version":"\(version)","sequence":\(sequence)}' ;;
            bundle-check) test -f "$(dirname "$0")/\(BundleCheck.bundleName)/\(sequence)" ;;
            *) exit 2 ;;
            esac

            """
            try Data(script.utf8).write(to: bin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
            try Data(version.utf8).write(to: bundle.appendingPathComponent(String(sequence)))
            return StagedUpgrade(version: version, sequence: sequence, binary: bin, bundle: bundle, tempDirectory: nil)
        }

        func start() {
            clock.now += 120
            manager.activateUpgradeWorker(owner)
        }

        func finish() {
            manager.upgradeExecution?.cancel()
            manager.upgradeMonitorTask?.cancel()
            manager.upgradeDelivery?.cancel()
            manager.cancelPendingCheck()
            manager.upgradeEventForTesting = nil
            manager.upgradeExecutableForTesting = nil
            owner.release()
            member?.release()
            MemberEntry.setTestMember(nil)
            MemberEntry.isCoordinator = false
            UpgradeService.stageOverrideForTesting = nil
            UpgradeService.swapHookForTesting = nil
            UpgradeWork.shared.useClockForTesting { ProcessInfo.processInfo.systemUptime }
        }

        var installed: UpgradeBarrier.Identity? {
            UpgradeBarrier.identity(binary: executable, bundle: executable.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName))
        }
    }
}

extension UpgradeIntentSelftest {
    func crashMatrix(binary: URL) throws {
        var failures: [String] = []
        for point in ["waiting", "checking", "accepted", "decision", "prepared", "installing", "moved-binary-aside",
                      "moved-bundle-aside", "moved-binary-in", "moved-bundle-in", "placed", "verified",
                      "installed", "journal-committed", "barrier-committed", "restart_pending", "closed",
                      "done", "cancelled", "failed", "revoked", "mixed", "missing", "corrupt", "foreign",
                      "journal-link", "different-image", "no-journal", "replacement"] {
            let home = binary.deletingLastPathComponent().appendingPathComponent(point).appendingPathComponent(binary.lastPathComponent)
            var env = HostContractLab.cleanEnvironment(root: home.path)
            env["CFFIXED_USER_HOME"] = home.path
            env[PhoneExperiment.key] = "0"
            env["BRIGLIA_INTENT_CRASH_FIXTURE"] = point
            let interrupt = ["missing": "closed", "corrupt": "closed", "foreign": "placed", "journal-link": "placed",
                             "different-image": "restart_pending", "no-journal": "moved-binary-in", "replacement": "moved-bundle-in"]
            env["BRIGLIA_UPGRADE_KILL"] = interrupt[point] ?? point
            let args = [binary.path, "__upgrade-intent-selftest", "--child"]
            let killed = HostContractLab.run(args, environment: env, timeout: 15)
            env.removeValue(forKey: "BRIGLIA_UPGRADE_KILL")
            let recovered = HostContractLab.run(args, environment: env, timeout: 15)
            if killed.status != 91 || recovered.status != 0 {
                print("Failed interrupt \(point): \(killed.status) \(killed.output) recovery \(recovered.status) \(recovered.output)")
                failures.append(point)
            }
        }
        guard failures.isEmpty else {
            print("Failed solo update crash checks: \(failures.joined(separator: ", "))")
            throw ExitCode(1)
        }
        print("Solo update crash checks passed")
    }

    @MainActor func crashChild(_ point: String) async throws {
        let store = UpgradeIntentStore.live
        let now = Self.instant
        let root = store.root.appendingPathComponent("private-pair")
        let killing = ProcessInfo.processInfo.environment["BRIGLIA_UPGRADE_KILL"] != nil
        guard !CoordinationMode.active, ProcessInfo.processInfo.environment[AssistantProfile.experimentalKey] == nil else { throw ExitCode(1) }
        if point == "entry" {
            guard !SoloPublication.enter(), MemberEntry.promoteToAssistant() != nil,
                  MemberEntry.classify(["bundle-check"]) == nil, MemberEntry.classify(["__release-identity"]) == nil,
                  MemberEntry.classify(["upgrade", "--recover"]) == .recovery,
                  case .acquired(let identity) = ProfileFileLock.take(MachinePaths.identityTxLock) else { throw ExitCode(1) }
            defer { identity.release() }
            guard (try? SoloPublication.enrollment()) == nil else { throw ExitCode(1) }
            return
        }
        if point == "mixed" { try await mixedBatch(killing: killing); return }
        if killing {
            let m = ConversationManager()
            try UpdateNoticeStore.setEnabled(false, paths: .live, now: Date(timeIntervalSince1970: Double(now)))
            await m.startPolling()
            guard m.isPolling else { throw ExitCode(1) }
            let fx = try Fixture(m, clock: Clock(), root: root)
            defer { fx.finish() }
            let epoch = try store.startup(now: now).epoch
            let id = epoch.issue(now: now)
            guard let admission = try store.admit(now: now, generation: epoch.generation, id: id,
                                                  authority: .terminal, token: nil), !admission.intent.pending else { throw ExitCode(1) }
            UpgradeJournal.killPoint("waiting")
            if ["cancelled", "failed", "revoked"].contains(point) {
                try store.transaction(now: now) { files, view in
                    var record = view.active!
                    if point == "cancelled" { record.finish(.cancelled, code: "cancelled_stop", now: now) }
                    if point == "failed" { record.stopped("trust_refused", now: now) }
                    if point == "revoked" { _ = record.authorize(now: now) { _ in .revoked } }
                    try files.save(record)
                }
                UpgradeJournal.killPoint(point)
            }
            UpgradeService.restartInterceptForTesting = {
                var settings = UpgradeCoordinator.Settings()
                settings.executable = fx.executable
                guard UpgradeCoordinator.closeIfPossible(settings) else { Foundation.exit(3) }
                try? UpgradeCoordinator.reconcileDecision(settings, now: now, running: .init(version: "9.9.21", sequence: 999))
                UpgradeJournal.killPoint("done")
                Foundation.exit(4)
            }
            fx.start()
            for _ in 0..<10 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                fx.clock.now += 120
            }
            throw ExitCode(1)
        }
        let lock = try UpgradeCoordinator.acquire().get()
        defer { lock.release() }
        var settings = UpgradeCoordinator.Settings()
        settings.executable = root.appendingPathComponent("install/briglia")
        guard let before = try store.startup(now: now).records.first else { throw ExitCode(1) }
        if ["done", "cancelled", "failed", "revoked"].contains(point) {
            guard !before.active, before.outcome == point else { throw ExitCode(1) }
            return
        }
        if ["waiting", "checking", "accepted"].contains(point) {
            guard before.steps.first?.state.rawValue == point, !before.decided else { throw ExitCode(1) }
            lock.release()
            let m = ConversationManager()
            let lease = try InstanceLease.acquire(label: "crash-retry").get()
            defer { lease.release() }
            m.upgradeOwner = lease
            m.upgradeClock = { now }
            m.upgradeExecutableForTesting = settings.executable
            try await m.executeUpgrade(before)
            guard store.read(now: now).value?.active?.steps.first?.state == .waiting else { throw ExitCode(1) }
            return
        }
        guard before.decided, let evidence = before.evidence else { throw ExitCode(1) }
        let cancelled = try store.cancel(now: now, generation: before.generation, id: before.id)
        guard cancelled.active && cancelled.decided else { throw ExitCode(1) }
        if ["missing", "corrupt", "foreign", "journal-link", "different-image", "no-journal", "replacement"].contains(point) {
            try conflictingRecovery(point, settings: settings, record: before, now: now)
            return
        }
        if ["moved-binary-aside", "moved-bundle-aside"].contains(point) {
            guard !FileManager.default.fileExists(atPath: settings.executable.path) else { throw ExitCode(1) }
            // An installer, not the journal, repairs the absent binary.
            let dir = settings.executable.deletingLastPathComponent()
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(BundleCheck.bundleName))
            let pair = try Fixture.pair(dir, sequence: 999, version: "9.9.21")
            guard let barrier = UpgradeBarrier.current() else { throw ExitCode(1) }
            guard case .stuck = UpgradeJournal.recover(barrier, allowStuck: true),
                  UpgradeBarrier.identity(binary: pair.binary, bundle: pair.bundle) == evidence.pair else { throw ExitCode(1) }
            // Settlement and the subsequent retention check share the fixture clock.
            try UpgradeCoordinator.acceptVerifiedReplacement(evidence.pair, settings: settings, version: "9.9.21",
                                                              sequence: 999, clock: { now })
        }
        try UpgradeCoordinator.reconcileDecision(settings, now: now, running: .init(version: "9.9.21", sequence: 999))
        let after = store.read(now: now).value?.find(before.id)
        if ["decision", "prepared", "installing", "moved-binary-in", "moved-bundle-in", "placed"].contains(point) {
            guard after?.steps.first?.state == .waiting, after?.attempts == 1, after?.retryAt == now + 900,
                  UpgradeBarrier.releaseIdentity(of: settings.executable)?.sequence == 138 else { throw ExitCode(1) }
            if point == "placed" {
                UpgradeBarrier.reexecIfOlder(runningSequence: 999, executable: settings.executable) { path, _ in
                    Foundation.exit(path == settings.executable.path ? 0 : 1)
                }
                throw ExitCode(1)
            }
        } else {
            guard after?.outcome == "done", after?.evidence?.pair == evidence.pair else { throw ExitCode(1) }
        }
    }

    private func conflictingRecovery(_ point: String, settings: UpgradeCoordinator.Settings, record: UpgradeIntent, now: Int) throws {
        let store = UpgradeIntentStore.live
        let paths = settings.paths
        let fm = FileManager.default
        let intent = store.root.appendingPathComponent("upgrade/intents/" + record.id + ".json")
        let sentinel = store.root.appendingPathComponent("outside-journal")
        let bytes = Data("must survive".utf8)
        try bytes.write(to: sentinel)
        switch point {
        case "missing", "corrupt":
            var object = try JSONSerialization.jsonObject(with: Data(contentsOf: intent)) as! [String: Any]
            if point == "missing" { object.removeValue(forKey: "evidence") }
            else { object["evidence"] = "broken" }
            try JSONSerialization.data(withJSONObject: object).write(to: intent)
        case "foreign":
            guard case .value(var journal) = UpgradeBarrier.journal(paths) else { throw ExitCode(1) }
            journal.stagedBinary = sentinel.path
            try UpgradeBarrier.writeJournal(journal, paths)
        case "journal-link":
            try fm.removeItem(at: paths.journal)
            try fm.createSymbolicLink(at: paths.journal, withDestinationURL: sentinel)
        case "no-journal":
            try fm.removeItem(at: paths.journal)
        case "replacement":
            // Same authenticated bytes, independently placed inode.
            let tmp = store.root.appendingPathComponent("new-install")
            try fm.copyItem(at: settings.executable, to: tmp)
            try fm.removeItem(at: settings.executable)
            try fm.moveItem(at: tmp, to: settings.executable)
        default: break
        }
        for _ in 0..<2 {
            try UpgradeCoordinator.reconcileDecision(settings, now: now,
                running: .init(version: "9.9.21", sequence: point == "different-image" ? 998 : 999))
            guard let read = store.read(now: now).value?.find(record.id), !read.active,
                  read.steps.first?.outcome == "unknown_outcome",
                  try Data(contentsOf: sentinel) == bytes,
                  UpgradeBarrier.sha256(file: settings.executable) == record.evidence?.pair.binarySHA256 else { throw ExitCode(1) }
        }
    }

    @MainActor func mixedBatch(killing: Bool) async throws {
        TelegramBotService.transportOverrideForTesting = { _ in throw ExitCode(1) }
        defer { TelegramBotService.transportOverrideForTesting = nil }
        let token = "123:fixture"
        if killing {
            let m = ConversationManager()
            m.pairedChatId = 456
            m._svRegisterChannel(SVRecordingChannel(kind: .telegram))
            await m.telegramService.configure(token: token)
            m.pauseAdmission()
            m.upgradeStarting = true
            let batch = try ["before", "/stop", "after"].enumerated().map { index, text -> TelegramBotService.PolledUpdate in
                let msg: [String: Any] = ["message_id": index + 1, "date": 123, "text": text,
                    "from": ["id": 456, "first_name": "A", "is_bot": false], "chat": ["id": 456, "type": "private"]]
                let raw = try JSONSerialization.data(withJSONObject: ["update_id": index + 1, "message": msg] as [String: Any])
                return .init(updateId: index + 1, update: try JSONDecoder().decode(TelegramUpdate.self, from: raw))
            }
            let file = StoragePaths.dataRoot.appendingPathComponent("telegram_offset.json")
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            do { try await m.retainDuringUpgrade(batch); throw ExitCode(1) }
            catch is ExitCode { throw ExitCode(1) }
            catch {}
            guard m.upgradeCancelFlag.value, await m.telegramService.confirmedCursor().lastUpdateId == 0 else { throw ExitCode(1) }
            try FileManager.default.removeItem(at: file)
            try await m.retainDuringUpgrade(batch)
            UpgradeJournal.killPoint("mixed")
        }
        let service = TelegramBotService()
        await service.configure(token: token)
        guard await service.confirmedCursor().lastUpdateId == 3, await service.retainedHead()?.message?.text == "before" else { throw ExitCode(1) }
        await service.confirmProcessed(updateId: 1)
        guard await service.retainedHead()?.message?.text == "after", await service.confirmedCursor().lastUpdateId == 3 else { throw ExitCode(1) }
    }
}

extension UpgradeIntentSelftest {
    @MainActor func executionChecks(_ log: HostCheckLog) async throws {
        let clock = Clock()
        let m = ConversationManager()
        let fx = try Fixture(m, clock: clock)
        let store = UpgradeIntentStore.live
        let fm = FileManager.default
        let trust = ReleaseTrustStore.fileURL
        let prior = try? Data(contentsOf: trust)
        UpgradeService.restartInterceptForTesting = { Foundation.exit(1) }
        defer {
            UpgradeService.restartInterceptForTesting = nil
            fx.finish()
            if let prior { try? prior.write(to: trust) } else { try? fm.removeItem(at: trust) }
            UpgradeService.checkOverrideForTesting = nil
            ConversationManager.upgradeFetchForTesting = nil
            HostDir.failReplaceFlushForTesting = nil
            UpgradeService.noPlacementLockForTesting = false
        }
        do {
            guard let exclusive = SoloPublication.Exclusive() else { throw ExitCode(1) }
            defer { withExtendedLifetime(exclusive) {} }
            let child = HostContractLab.run([HostContractLab.selfPath, "__upgrade-intent-selftest", "--child"],
                environment: HostContractLab.childEnvironment(["BRIGLIA_INTENT_CRASH_FIXTURE": "entry"]), timeout: 10)
            log.check("exclusive publication excludes entry, menu promotion and first enrollment", child.status == 0, child.output)
        }
        let epoch = try store.startup(now: clock.now).epoch
        func request() throws -> UpgradeIntent {
            let at = clock.now
            let check = UpgradeObservation.verified(Self.manifest(), now: at, floor: nil)
            try store.transaction(now: at) { files, _ in try files.write(check, "check.json") }
            guard let reply = try store.admit(now: at, generation: epoch.generation, id: epoch.issue(now: at),
                                              authority: .terminal, token: nil) else { throw ExitCode(1) }
            return reply.intent
        }
        func current() -> UpgradeIntent? { store.read(now: clock.now).value?.active }
        func outcome(_ record: UpgradeIntent) -> String? {
            store.read(now: clock.now).value?.find(record.id)?.steps.first?.outcome
        }
        func cancel() throws {
            if let record = current() { _ = try store.cancel(now: clock.now, generation: record.generation, id: record.id) }
        }
        var checks = 0
        UpgradeService.checkOverrideForTesting = { checks += 1; return .upToDate("test") }
        let terminal = TerminalSession(sweepLeftoversAtEntry: false)
        let starting = LifeGate()
        m.upgradeEventForTesting = { if $0 == "ordinary-starting" { await starting.wait() } }
        await terminal.inputForTesting("/upgrade", on: m)
        let held = await transportEventually(3) { starting.hasEntered }
        let arrived = try request()
        let visible = m.coordinatedUpgradeLine != nil && m.upgradeCoordinatorTask == nil
        let cli = try Upgrade.parse(["--yes"])
        var refused = false
        do { try await cli.run() } catch { refused = true }
        await terminal.inputForTesting("/upgrade cancel", on: m)
        starting.release()
        let ended = await transportEventually(3) { !m.ordinaryUpgradeRunning }
        log.check("same terminal cancels during ordinary startup; concurrent CLI refuses, later intent cancelled separately",
                  held && visible && refused && ended && checks == 0 && outcome(arrived) == "cancelled_user")
        let checking = LifeGate()
        UpgradeService.checkOverrideForTesting = { await checking.wait(); return .upToDate("test") }
        let ordinary = Task { try await cli.run() }
        let cliHeld = await transportEventually(3) { checking.hasEntered }
        let competing = await m.handleTerminalCommand("/upgrade")
        let duringCLI = try request()
        checking.release()
        try await ordinary.value
        log.check("standalone CLI first excludes chat through its check and leaves a new intent waiting",
                  cliHeld && competing?.joined().contains(UpgradeCoordinator.alreadyRunning) == true
                    && current()?.id == duringCLI.id && current()?.steps.first?.state == .waiting)
        try cancel()
        UpgradeService.checkOverrideForTesting = { checks += 1; return .upToDate("test") }
        let first = try request()
        refused = false
        do { try await cli.run() } catch { refused = true }
        let joined = await m.handleTerminalCommand("/upgrade")
        log.check("intent first excludes the CLI and the manager joins", refused && checks == 0
                  && joined?.joined().contains(first.id) == true && current()?.aliases.count == 1)

        m.upgradeOwner = fx.owner
        m.upgradeEventForTesting = nil
        clock.now += 119
        try await m.executeUpgrade(first)
        let before = UpgradeWork.shared.free
        m.browserSettingsAppIngress += 1
        m.browserSettingsAppIngress -= 1
        clock.now += 119
        let reset = UpgradeWork.shared.free
        clock.now += 1
        let uninterrupted = UpgradeWork.shared.free
        _ = await m.handleTerminalCommand("/upgrade status")
        _ = await m.handleTerminalCommand("/upgrade get \(first.id)")
        log.check("work entirely between polls resets 120 s; read-only queries leave it intact",
                  before == nil && reset == nil && uninterrupted != nil && UpgradeWork.shared.free == uninterrupted)
        m.upgradeEventForTesting = { if $0 == "accepted" { UpgradeWork.shared.changed() } }
        try await m.executeUpgrade(first)
        log.check("busy return preserves authenticated staging", current()?.steps.first?.state == .waiting
                  && m.upgradeStaging != nil && fx.installed == fx.old && !m.admissionPaused)
        clock.now += 120
        m.upgradeEventForTesting = nil
        guard case .acquired(let spectator) = UpgradeFiles.take(SoloPublication.path, shared: true) else { throw ExitCode(1) }
        try await m.executeUpgrade(first)
        let locked = SoloPublication.Exclusive() == nil
        spectator.release()
        log.check("another resource session excludes solo publication and first enrollment",
                  locked && current()?.steps.first?.state == .waiting && !m.admissionPaused && fx.installed == fx.old)
        ConversationManager.upgradeFetchForTesting = { Self.manifest(artifact: "b") }
        try await m.executeUpgrade(first)
        log.check("incompatible artifact during wait never uses retained staging", outcome(first) == "superseded" && fx.installed == fx.old)
        ConversationManager.upgradeFetchForTesting = { Self.manifest() }

        let wrongImage = try request()
        var mismatch = try Fixture.pair(fx.root.appendingPathComponent("wrong-identity"), sequence: 998, version: "9.9.21")
        mismatch.sequence = 999
        UpgradeService.stageOverrideForTesting = { [mismatch] _ in mismatch }
        try await m.executeUpgrade(wrongImage)
        log.check("the staged binary itself must report the authenticated sequence",
                  outcome(wrongImage) == "manifest_invalid" && fx.installed == fx.old)
        UpgradeService.stageOverrideForTesting = { [staged = fx.staged] _ in staged }
        let noLock = try request()
        UpgradeService.noPlacementLockForTesting = true
        try await m.executeUpgrade(noLock)
        UpgradeService.noPlacementLockForTesting = false
        log.check("no flock refuses before a decision", outcome(noLock) == "trust_refused" && fx.installed == fx.old)
        let unknown = try request()
        let saved = try Data(contentsOf: fx.executable)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: fx.executable)
        try await m.executeUpgrade(unknown)
        log.check("unknown installed identity refuses", outcome(unknown) == "trust_refused" && (try? Data(contentsOf: fx.executable)) != saved)
        try saved.write(to: fx.executable)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fx.executable.path)

        for failing in [1, 2] {
            let uncertain = try request()
            var flush = 0
            UpgradeService.swapHookForTesting = { event, _ in
                if event == "locked" {
                    HostDir.failReplaceFlushForTesting = { file in
                        guard file == uncertain.id + ".json" else { return false }
                        flush += 1
                        return flush >= failing && flush <= failing + 1
                    }
                }
            }
            try await m.executeUpgrade(uncertain)
            HostDir.failReplaceFlushForTesting = nil
            UpgradeService.swapHookForTesting = nil
            log.check("failed \(failing == 1 ? "grant confirmation" : "post-rename decision flush") never places the pair",
                      flush >= failing && fx.installed == fx.old && !m.admissionPaused && current()?.decided == false)
            try cancel()
        }
        let blocked = try request()
        let preparing = TransportFlag()
        guard let placement = try UpgradeService.placementLock(in: fx.executable.deletingLastPathComponent()) else { throw ExitCode(1) }
        UpgradeService.placementLockWaitForTesting = 5
        UpgradeService.swapHookForTesting = { event, _ in if event == "staged" { preparing.turnOff() } }
        let publishing = Task { @MainActor in try await m.executeUpgrade(blocked) }
        let waiting = await transportEventually(3) { !preparing.isOn && m.admissionPaused }
        let response = (await m.handleTerminalCommand("/upgrade cancel") ?? []).joined()
        let stillOpen = UpgradeBarrier.current()?.state == .open
        placement.release()
        try await publishing.value
        UpgradeService.placementLockWaitForTesting = nil
        UpgradeService.swapHookForTesting = nil
        log.check("controls run during placement contention and a cancellation excludes the decision",
                  waiting && stillOpen && response.contains("cancelled_user") && outcome(blocked) == "cancelled_user"
                    && !m.admissionPaused && fx.installed == fx.old)
        clock.now += 120
        let stopped = try request()
        m.upgradeEventForTesting = { event in
            if event == "ready" { await terminal.inputForTesting("/status", on: m); await terminal.inputForTesting("/stop", on: m) }
        }
        try await m.executeUpgrade(stopped)
        log.check("paused terminal status and stop win before decision", outcome(stopped) == "cancelled_stop"
                  && !m.admissionPaused && fx.installed == fx.old)
        clock.now += 120
        m.upgradeEventForTesting = nil
        let lateFloor = try request()
        m.discardUpgradeStaging()
        let pair = fx.staged
        UpgradeService.stageOverrideForTesting = { _ in
            try ReleaseTrustStore.store(1000, domain: ReleasePolicy.effective.trustDomain)
            return pair
        }
        try await m.executeUpgrade(lateFloor)
        log.check("floor raised during download is binding", outcome(lateFloor) == "trust_refused" && fx.installed == fx.old)
        try cancel()
        guard case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
    }
}
