import ArgumentParser
#if canImport(Combine)
import Combine
#else
import OpenCombine
import OpenCombineDispatch
#endif
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Terminal front-end for ConversationManager: the CLI equivalent of the app's
/// chat window. Registers no transport of its own — it IS the `.app` channel:
/// user input goes in via `sendFromApp`, and output is rendered by observing
/// the published conversation history (text replies over the app channel are
/// deliberately no-ops; history is the UI).
@MainActor
final class TerminalSession {
    // First accessed after acquisition or adoption. A losing startup
    // never starts a manager, phone recovery or intent work.
    private lazy var manager = ConversationManager(deferStartup: true)

    /// `sweepLeftoversAtEntry: true` for the entry commands (`chat`,
    /// `daemon`): this image may be the product of an in-place `execv`
    /// (`/restart`, `/upgrade`), so `LeftoverChildSweep.run()` runs HERE,
    /// before the manager exists — its initializer already schedules polling,
    /// channel bridges and other background work when configured, and the
    /// sweep's "every child is a leftover" invariant holds only before any of
    /// that can spawn. `false` for a same-image handoff (`briglia quicksetup`
    /// → chat): no exec happened, so there is nothing to inherit, and the
    /// setup's own journaled children must not be treated as leftovers.
    init(sweepLeftoversAtEntry: Bool) {
        if sweepLeftoversAtEntry { LeftoverChildSweep.run() }
    }
    private var cancellables = Set<AnyCancellable>()
    private var printedMessageIds = Set<UUID>()
    private var lastActivityDescription: String?
    private var signalSources: [DispatchSourceSignal] = []
    /// The exclusive instance lease: acquired at start, or ADOPTED from
    /// `briglia quicksetup` (which holds it through its run and hands it
    /// over instead of releasing — a second flock in the same process would
    /// block). Released explicitly on every shutdown path.
    private var lease: InstanceLease?
    private static let leaseReleaseLock = NSLock()
    nonisolated(unsafe) private static var leaseForSignalHandler: InstanceLease?

    /// Messages suppressed while privacy mode (/hide) was active, replayed
    /// in order when the user sends /show. Mirrors the app, where the
    /// conversation view reappears with full history on /show.
    private var hiddenWhilePrivate: [Message] = []

    /// Combine on Apple platforms schedules straight on DispatchQueue;
    /// OpenCombine (Linux) needs the `.ocombine` scheduler wrapper.
    #if canImport(Combine)
    private var mainScheduler: DispatchQueue { DispatchQueue.main }
    #else
    private var mainScheduler: DispatchQueue.OCombine { DispatchQueue.main.ocombine }
    #endif

    // MARK: - Entry points

    func runChat(adopting lease: InstanceLease? = nil) async throws {
        try await start(headless: false, adopting: lease)
        printWelcome()
        await inputLoop()
        // Host contract: an accepted quit that is being carried out (its
        // reply, the task's stop on record) goes first; this exit closes
        // nothing before it, and stays inside that quit's bound.
        await HostQuit.shared.settleBeforeOwnExit()
        Self.shutdownChildProcesses(budgetSeconds: HostExitPlan.cleanupBudget(ordinary: Self.childShutdownBudgetSeconds))
        PrivateRuntimeEngine.stopOwnAttempts(lockTimeout: HostExitPlan.cleanupBudget(ordinary: 1))   // follow-up 14: our own stop is not a failed install
        await releaseLease()
        Self.sayWhoStaysOn()
    }

    /// For a person who ends Briglia in a terminal; a service has none.
    nonisolated static func sayWhoStaysOn() {
        guard isatty(STDOUT_FILENO) == 1,
              let note = AssistantControl.stayingOnNote(AssistantControl.stayingOn(service: false), MenuEnvironment.defaultLanguage()) else { return }
        print(note)
    }

    /// The daemon's start line when Telegram is not set up. Under the
    /// Briglia app (host contract) it names no terminal command: Telegram
    /// is set up before the app takes over, or while Briglia is off.
    nonisolated static func noTelegramLine(hosted: Bool) -> String {
        hosted
            ? "⚠ Telegram is not configured — the daemon will listen only on the companion-app socket. Telegram is set up before the Briglia app takes over, or while Briglia is off."
            : "⚠ Telegram is not configured — the daemon will listen only on the companion-app socket. Run `briglia setup` to add Telegram."
    }

    func runDaemon() async throws {
        // Telegram used to be a hard requirement here. With the companion-app
        // socket the daemon is reachable without it (app-only setups), so a
        // missing pairing is a loud warning instead of a refusal.
        let telegramConfigured = TelegramConfig.isConfigured
        if !telegramConfigured {
            print(Self.noTelegramLine(hosted: HostContext.isHosted))
        }
        try await start(headless: true, adopting: nil)
        print("Briglia daemon running — listening on \(telegramConfigured ? "Telegram and the app socket" : "the app socket"). Ctrl-C to stop.")
        while true {
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
    }

    // MARK: - Startup

    /// Selftest seam: the startup lease grace (10 s).
    nonisolated(unsafe) static var startupLeaseGraceSeconds: Double = {
        if adaCLIVersion.hasSuffix("-dev"), let v = Double(ProcessInfo.processInfo.environment["BRIGLIA_TEST_LEASE_GRACE"] ?? "") { return v }
        return 10
    }()

    private func start(headless: Bool, adopting adopted: InstanceLease?) async throws {
        // Host contract (idempotent: the entry commands already did it; the
        // menu's Start reaches this without them).
        HostContext.adopt(headless: headless)
        if let adopted {
            precondition(adopted.held, "adopted lease must be held")
            lease = adopted
        } else {
            // Startup grace (KEYLESS_WEB_AND_LIVE_MENU plan B.6): a short
            // settings commit of another process holds the lease for a
            // moment; wait up to 10 s (100 ms retries) before failing.
            // The free case stays synchronous (no suspension before the
            // lease, exactly as before); only contention waits.
            let label = headless ? "daemon" : "chat"
            var attempt = InstanceLease.acquire(label: label)
            if case .failure = attempt {
                attempt = await InstanceLease.acquire(label: label, waitSeconds: Self.startupLeaseGraceSeconds)
            }
            switch attempt {
            case .success(let acquired): lease = acquired
            case .failure(let conflict):
                // The lease did not come within the grace. What holds it now
                // decides: a holder that left in the meantime is no holder
                // (the free lease is taken), the rest ends this start.
                // (Hosted: launched by a host. A start of its own, also a
                // supervised or service one, ends as it always did.)
                switch await Self.settleLeaseFailure(conflict, label: label, hosted: HostContext.isHosted) {
                case .acquired(let acquired): lease = acquired
                case .ended(let end):
                    print(end.line)
                    HostExitRecord.write(end.reason, detail: end.detail)
                    // The pairing wait is a temporary condition, exit 75
                    // (the supervisor retries without counting a failure).
                    guard end.code == 75 else { throw ExitCode(end.code) }
                    throw ExitCode(75)
                }
            }
        }
        Self.leaseForSignalHandler = lease
        // A registry created while this process started (first `profiles
        // add`): enroll before anything touches state (Codex stage-2 R1).
        MemberEntry.enrollLateIfNeeded(kind: headless ? "daemon" : "chat")
        ExtrasWorker.checkAdmission()
        installSignalHandlers()
        KeepAwake.follow(reason: "Briglia is running")
        // Both roots must be usable directories before anything writes;
        // a root that exists as something else is a hard startup error.
        do {
            try StoragePaths.ensureRootsChecked()
        } catch {
            print("✖ storage roots: \(error)")
            HostExitRecord.write(.startFailed, detail: "storage roots")
            throw ExitCode(1)
        }
        // The instance lease excludes an offline export. Recover before
        // even constructing the lazy manager and its conversation cache.
        do {
            try MindRoomReplacement.recover()
        } catch {
            print("✖ Cannot finish room memory recovery. Check storage and restart Briglia.")
            HostExitRecord.write(.startFailed, detail: "room memory recovery")
            throw ExitCode(1)
        }
        // Private-by-default storage: every start strips group/other bits
        // from everything under the roots (projects/ and toolchain/
        // excluded), so files created by older versions or by hand end up
        // owner-only without a migration step.
        let sweep = PrivateStorage.sweep()
        if sweep.tightened > 0 || !sweep.errors.isEmpty || sweep.truncated {
            var line = "storage: \(sweep.tightened) entr\(sweep.tightened == 1 ? "y" : "ies") tightened to owner-only (\(sweep.scanned) scanned)"
            if sweep.truncated { line += " — scan budget hit, rerun at next start" }
            if !sweep.errors.isEmpty { line += " — \(sweep.errors.count) could not be changed: \(sweep.errors.prefix(3).joined(separator: "; "))" }
            print(line)
        }
        // Host contract: the tool folders this start inherited, for a
        // managing program that takes this assistant over later (never
        // written by a start under a host).
        LastPath.recordAtStart()
        await manager.startAfterRoomRecovery()
        // The landing folder (~/Documents/Briglia) is created and checked on
        // a thread of its own: macOS can hold the first touch of ~/Documents
        // until the user answers its prompt, and this start never waits.
        LandingAccess.shared.start()
        ProjectsZipAutoExtractor.shared.start()

        // Mark existing history as already seen so a restart doesn't replay
        // the whole conversation into the terminal.
        printedMessageIds = Set(manager.messages.map(\.id))

        // The settings owner (KEYLESS_WEB_AND_LIVE_MENU plan B.5): crash
        // recovery of interrupted settings commits before ordinary work.
        manager.startSettingsOwner()
        await manager.startPolling()
        if let error = manager.error {
            print("✖ \(error)")
            print("  Run `briglia menu` (or `briglia setup`) to configure Briglia, then try again.")
            HostExitRecord.write(.startFailed, detail: error)
            throw ExitCode(1)
        }

        subscribe(headless: headless)

        // Companion-app chat: a JSON-lines front-end on a local Unix socket,
        // live in both interactive and daemon modes. Same-user only (peer-UID
        // checked); bind failure is loud but never blocks startup.
        AppChatSocketServer.shared.start(manager: manager)

        // Briglia-private runtimes (security plan v24 §7.9.5): recovery first,
        // then AgentMail convergence (idle-gated commit), the Node selection
        // (inside the Playwright bootstrap, which awaits it) and the Python
        // venv. Background work: never blocks startup or a turn.
        // Counted by the upgrade barrier's readiness (§6.2): startup
        // convergence reads the bundle and private runtimes.
        let mgr = manager
        Task { await UpgradeReadiness.tracking { await PrivateRuntimeStartup.run(manager: mgr) } }
        if !(RuntimeSeams.isDev && ProcessInfo.processInfo.environment["BRIGLIA_TEST_NO_BROWSER_BOOTSTRAP"] == "1") {
            Task { await UpgradeReadiness.tracking { await BrowserAutomationBootstrap.ensureConfigured() } }
        }
        // The upgrade barrier's monitor (only while coordination is active).
        manager.startUpgradeMonitor()
        if let lease { manager.activateUpgradeWorker(lease, kind: headless ? "daemon" : "chat") }
        if AssistantProfile.isExtra { ExtrasWorker.ready(manager) }
        else {
            manager.settleAssistantChanges()
            AssistantControl.tidySupervisorLog()   // also without other assistants, who may have been deleted
            ExtrasBoot.reconcile()
        }

        // Post-exec restart (/upgrade or /restart re-execs in place): close
        // the loop the old process opened with "I'll confirm when I'm back."
        let restartMarker = UpgradeService.consumeRestartMarker()
        if let marker = restartMarker {
            if let barrierId = marker.barrierId, let oldLease = marker.oldLease {
                ConversationManager.acknowledgeUpgradeRestart(barrierId: barrierId, oldLease: oldLease)
            }
            switch marker.kind {
            case .upgrade:
                guard marker.intentID == nil else { break }
                print("✔ Update \(marker.version) installed — Briglia restarted.")
                await manager.announceUpgradeCompletion(version: marker.version, channel: marker.channel)
            case .restart:
                print("✔ Briglia restarted.")
                await manager.announceRestartCompletion(channel: marker.channel)
            }
        }
        // This assistant was recorded as not restarted after an update
        // (UpgradeBarrier+NotRestarted): say so once, on this start.
        if CoordinationMode.active,
           let missed = UpgradeBarrier.resolveOwnMissedRestart(profile: AssistantProfile.selectedName,
                                                               restartedFromBarrier: restartMarker?.barrierId ?? MemberEntry.reexecBarrierId) {
            let text = UpgradeBarrier.ownMissedRestartText(version: missed.targetVersion)
            print(text)
            await manager.announceMissedRestart(text)
        }
    }

    /// What a refused start records for a host: contention only when
    /// another process is shown to hold the lease now. A lock file that
    /// cannot be opened or examined, and a lease found free again (the
    /// holder's label is still in the file), are a failed start.
    nonisolated static func leaseFailureReason(_ conflict: InstanceLease.LeaseError, pairingLabel: Bool,
                                               probe: UnleasedInstances.LockProbe = UnleasedInstances.probe(StoragePaths.dataRoot)) -> HostExitRecord.Reason {
        guard !conflict.storage, probe == .held else { return .startFailed }
        return pairingLabel ? .pairingWait : .leaseHeld
    }

    /// How a start that did not get the lease ends: its exit code, the line
    /// it prints, and what a host is told.
    struct LeaseEnd: Equatable {
        let code: Int32
        let line: String
        let reason: HostExitRecord.Reason
        let detail: String?
    }

    enum LeaseSettlement {
        case acquired(InstanceLease)
        case ended(LeaseEnd)
    }

    /// The line of a start that waits for the menu's Telegram pairing step.
    nonisolated static let pairingWaitLine = "· Briglia stays off while the menu connects Telegram; it starts when that step is finished."
    /// A lease found free after the failed acquisition is tried again this
    /// many times, each for at most this long.
    nonisolated static let leaseRetryRounds = 3
    nonisolated static let leaseRetrySeconds: Double = 1

    /// The end of a start without the lease. Without a host the label in the
    /// lock file alone decides, as it always has: the menu's pairing step is
    /// a temporary wait (exit 75), anything else is the other instance's
    /// message and exit 1. Under a host the exit code follows what the host
    /// is told, so the two never disagree (the label outlives its writer;
    /// a lock that is not held is no pairing wait for a host).
    nonisolated static func leaseEnd(_ conflict: InstanceLease.LeaseError, pairingLabel: Bool,
                                     probe: UnleasedInstances.LockProbe, hosted: Bool) -> LeaseEnd {
        let reason = leaseFailureReason(conflict, pairingLabel: pairingLabel, probe: probe)
        if hosted ? reason == .pairingWait : pairingLabel {
            return LeaseEnd(code: 75, line: pairingWaitLine, reason: reason, detail: nil)
        }
        return LeaseEnd(code: 1, line: "✖ \(conflict)", reason: reason, detail: conflict.storage ? "instance lock" : nil)
    }

    /// After the final acquisition failed: read the holder's label, look at
    /// the lock once, and when the lock is free (the holder left between the
    /// acquisition and this look) take the lease instead of ending the
    /// start. Bounded. A start that ends without the lease: without a host,
    /// on the label and the conflict it met first, as it always did (a
    /// retry that failed changes neither the exit nor the line); under a
    /// host, on what holds the lock at the end.
    static func settleLeaseFailure(_ first: InstanceLease.LeaseError, label: String, hosted: Bool) async -> LeaseSettlement {
        var conflict = first
        var met: (conflict: InstanceLease.LeaseError, pairingLabel: Bool)?
        var round = 0
        while true {
            LeaseStepSeam.reached("failed")
            let pairingLabel = InstanceLease.holderLabel() == "menu-pairing"
            let original = met ?? (conflict, pairingLabel)
            met = original
            let probe = UnleasedInstances.probe(StoragePaths.dataRoot)
            guard !conflict.storage, probe == .free, round < leaseRetryRounds else {
                if !hosted { return .ended(leaseEnd(original.conflict, pairingLabel: original.pairingLabel, probe: probe, hosted: false)) }
                return .ended(leaseEnd(conflict, pairingLabel: pairingLabel, probe: probe, hosted: true))
            }
            round += 1
            LeaseStepSeam.reached("probed")
            switch await InstanceLease.acquire(label: label, waitSeconds: leaseRetrySeconds) {
            case .success(let acquired): return .acquired(acquired)
            case .failure(let again): conflict = again
            }
        }
    }

    /// The daemon's log form of a status: without a trailing
    /// "(Last check: …)", so a new check time alone is not a new line.
    nonisolated static func daemonStatusLine(_ status: String) -> String {
        guard status.hasSuffix(")"), let open = status.range(of: " (Last check: ", options: .backwards) else { return status }
        return String(status[..<open.lowerBound])
    }

    private func printWelcome() {
        let name = KeychainHelper.load(key: KeychainHelper.userNameKey)
        let greeting = name.flatMap { $0.isEmpty ? nil : "Hi \($0)! " } ?? ""
        print("Briglia CLI \(adaCLIVersion)")
        print("\(greeting)Type a message and press Enter. Commands: /stop /status /prune /attach <path> [text] /help /quit")
        prompt()
    }

    private func prompt() {
        print("› ", terminator: "")
        fflush(stdout)
    }

    // MARK: - Output rendering

    private func subscribe(headless: Bool) {
        manager.$messages
            .receive(on: mainScheduler)
            .sink { [weak self] messages in
                self?.renderNewMessages(messages, headless: headless)
            }
            .store(in: &cancellables)

        guard !headless else {
            // Daemon: status only; message traffic is on Telegram.
            // Logged on changes of state only: the poll loop rewrites the
            // status with the time of every check ("Listening... (Last
            // check: …)"), which used to print a line per second.
            // (Development builds only: `BRIGLIA_TEST_DAEMON_EVERY_STATUS=1`
            // logs every status with its check time again, the heartbeat
            // the multi-assistant battery watches for a running poll loop.)
            let everyStatus = adaCLIVersion.hasSuffix("-dev")
                && ProcessInfo.processInfo.environment["BRIGLIA_TEST_DAEMON_EVERY_STATUS"] == "1"
            manager.$statusMessage
                .map { everyStatus ? $0 : Self.daemonStatusLine($0) }
                .removeDuplicates()
                .receive(on: mainScheduler)
                .sink { print("· \($0)") }
                .store(in: &cancellables)
            return
        }

        manager.$turnActivity
            .receive(on: mainScheduler)
            .sink { [weak self] activity in
                self?.renderActivity(activity)
            }
            .store(in: &cancellables)

        // /show after /hide: replay the messages suppressed while private.
        manager.$isPrivacyModeEnabled
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { [weak self] enabled in
                guard let self, !enabled, !self.hiddenWhilePrivate.isEmpty else { return }
                print("\n— revealing \(self.hiddenWhilePrivate.count) message(s) hidden by privacy mode —")
                for message in self.hiddenWhilePrivate {
                    self.render(message)
                }
                self.hiddenWhilePrivate.removeAll()
            }
            .store(in: &cancellables)

        manager.$isTurnActive
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { [weak self] active in
                if !active {
                    self?.lastActivityDescription = nil
                    self?.prompt()
                }
            }
            .store(in: &cancellables)

        manager.$error
            .compactMap { $0 }
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { print("\n✖ \($0)") }
            .store(in: &cancellables)

        manager.$maintenanceNotice
            .compactMap { $0 }
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { print("\n· \($0)") }
            .store(in: &cancellables)

        // /stop visibility (§4.2): every local stop notice, repeats included
        // (deliberately no removeDuplicates).
        manager.stopNoticeEvents
            .receive(on: mainScheduler)
            .sink { print("\n· \($0)") }
            .store(in: &cancellables)

        // Agent-initiated mid-turn messages (mid_turn_message_user tool) need
        // no dedicated pipe: delivery appends a durable assistant message to
        // history, which renderNewMessages prints live — and privacy mode's
        // hidden-queue / /show replay applies automatically.
    }

    private func renderNewMessages(_ messages: [Message], headless: Bool) {
        for message in messages where !printedMessageIds.contains(message.id) {
            printedMessageIds.insert(message.id)
            guard !headless else { continue }
            if message.role == .assistant && BackgroundReply.isMarker(message.content) { continue }

            // Privacy mode (/hide): the on-screen conversation must stay
            // hidden — queue the message and print only a content-free notice.
            if manager.isPrivacyModeEnabled {
                if isRenderable(message) {
                    hiddenWhilePrivate.append(message)
                    print("\n· message hidden (privacy mode — /show to reveal)")
                }
                continue
            }
            render(message)
        }
    }

    private func isRenderable(_ message: Message) -> Bool {
        switch message.role {
        case .assistant:
            let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty || !(message.imageFileNames + message.documentFileNames
                + message.generatedFilePaths).isEmpty
        case .user:
            return message.originChannel.map { $0.kind != .app } ?? false
                && message.kind == .userText
        }
    }

    private func render(_ message: Message) {
        switch message.role {
        case .assistant:
            let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                print("\n\(AssistantProfile.isDefault ? "Briglia" : AssistantName.current()) ▸ \(text)")
            }
            renderAttachments(of: message)
        case .user:
            // Echo traffic that did NOT originate from this terminal so a
            // shared session (Telegram + terminal open at once) stays
            // readable. Terminal-typed messages are already on screen.
            if let origin = message.originChannel, origin.kind != .app, message.kind == .userText {
                let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                print("\n[\(origin.kind.displayName)] \(text)")
            }
        }
    }

    private func renderAttachments(of message: Message) {
        let names = message.imageFileNames + message.documentFileNames
            + message.generatedFilePaths
        for name in names {
            print("  📎 \(name)")
        }
    }

    private func renderActivity(_ activity: ConversationManager.TurnActivity?) {
        guard let activity else { return }
        let description: String
        switch activity.kind {
        case .thinking:
            description = "thinking…"
        case .tools(let names):
            // Tool names can leak what the conversation is about (file paths,
            // search queries) — keep them generic while privacy mode is on.
            description = manager.isPrivacyModeEnabled ? "working…" : names.joined(separator: ", ")
        }
        guard description != lastActivityDescription else { return }
        lastActivityDescription = description
        print("  ⚙ \(description)")
    }

    // MARK: - Input loop

    func finishTerminalUpdates() async {
        manager.sealUpgradeWork(exiting: false)
        await manager.joinUpgradeWork()
    }

    private func inputLoop() async {
        for await line in Self.stdinLines() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { prompt(); continue }
            if await dispatchUpgrade(trimmed) { continue }
            if await handleCommand(trimmed) { break }
        }
        await finishTerminalUpdates()
    }

    // Captured replies remain attached to their own command. Keep reading
    // this same stdin while the update waits for the coordinator.
    func inputForTesting(_ line: String, on owner: ConversationManager) async {
        guard adaCLIVersion.hasSuffix("-dev") else { return }
        manager = owner
        if !(await dispatchUpgrade(line)), await handleCommand(line) { await finishTerminalUpdates() }
    }

    func dispatchUpgrade(_ line: String) async -> Bool {
        guard line.lowercased() == "/upgrade" else { return false }
        guard !manager.upgradeWorkerClosing else { return true }
        // Give the handler its first main-actor turn before consuming a
        // second line, even when both were already buffered on stdin.
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            let id = UUID()
            let shutdown = manager.upgradeShutdown
            shutdown.readers[id] = shutdown.task {
                defer { shutdown.readers[id] = nil }
                started.resume()
                guard !Task.isCancelled else { return }
                _ = await self.handleCommand(line)
            }
        }
        return true
    }

    /// Returns true when the loop should end (user quit / stdin closed).
    private func handleCommand(_ line: String) async -> Bool {
        switch true {
        case line == "/quit" || line == "/exit":
            return true

        case line == "/help":
            // Shared block derives from ChatCommandRegistry — the same table
            // that builds the Telegram menu and /commands — so the surfaces
            // can't drift. Terminal-only and power commands are appended here.
            for helpLine in ChatCommandRegistry.terminalHelpLines() {
                print(helpLine)
            }
            print("""
              /attach <path> [message]   send a file (with optional text)
              /quit             exit (also Ctrl-C)
            Power commands: /spend [turn|daily|monthly <usd|off>] (limits are off by default;
              /more1 /more5 /more10 raise a reached daily/monthly limit), /hide, /show,
              /transcribe_local, /transcribe_openai
            All Telegram commands work here too — the two surfaces share one command set.
            """)
            prompt()

        case line == "/stop":
            if let refusal = await manager.stopFromApp() {
                print("  \(refusal)")
                prompt()
            }

        case line == "/status":
            let state = manager.isTurnActive ? "working" : (manager.isPolling ? "idle, listening" : "stopped")
            print("  status: \(state) — \(manager.statusMessage)")
            if let progress = manager.coordinatedUpgradeLine { print("  " + progress) }
            if let line = manager.activeUpgradeLine { print("  " + line) }
            if let activity = manager.turnActivity, case .tools(let names) = activity.kind {
                let seconds = Int(Date().timeIntervalSince(activity.startedAt))
                print("  running: \(names.joined(separator: ", ")) (\(seconds)s)")
            }
            if let tokens = manager.lastPromptTokens {
                print("  context: ~\(tokens) tokens")
            }
            for line in manager.stoppedRunStatusLines() {
                print("  " + line)
            }
            prompt()

        case line == "/prune":
            // Parked for an update (Codex stage-2 F2): refused before any
            // work; the manager refuses too (its app-channel reply is not
            // shown in the terminal, so say it here).
            if manager.admissionPaused {
                print("  \(ConversationManager.updatingRefusal)")
                prompt()
                break
            }
            await manager.manualPruneFromApp()

        case line.hasPrefix("/attach "):
            let rest = String(line.dropFirst("/attach ".count))
                .trimmingCharacters(in: .whitespaces)
            let parts = Self.splitAttachArgument(rest)
            guard let first = parts.first, !first.isEmpty else {
                print("  usage: /attach <path> [message]   (quote paths containing spaces)")
                prompt()
                break
            }
            let url = URL(fileURLWithPath: (first as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                print("  ✖ no such file: \(url.path)")
                prompt()
                break
            }
            let text = parts.count > 1 ? parts[1] : ""
            submit(text: text, attachments: [url])

        case line.hasPrefix("/"):
            // Everything else routes through the SAME command set Telegram
            // uses (/model, /effort, /spend, /hide, /llm…), so the surfaces
            // can't drift apart.
            // Delivery-aware: the lines are printed BEFORE any follow-up
            // notice of this command is released (/stop visibility §4.2).
            await RoomView.$terminal.withValue(true) {
                await manager.handleTerminalCommand(line) { responses in
                    if let responses {
                        if responses.isEmpty {
                            print("  done")
                        } else {
                            for response in responses {
                                print("  " + response.replacingOccurrences(of: "\n", with: "\n  "))
                            }
                        }
                    } else {
                        print("  unknown command \(line) — try /help")
                    }
                }
            }
            prompt()

        default:
            submit(text: line, attachments: [])
        }
        return false
    }

    /// Fire-and-forget so the input loop stays responsive during a turn:
    /// /stop must work while the agent is working, and messages typed
    /// mid-turn flow into the existing mid-turn steering queue. A refusal
    /// (restore gate, disk write failure, bad attachment) prints instead of
    /// vanishing — the terminal's equivalent of the app socket's nack.
    private func submit(text: String, attachments: [URL]) {
        Task {
            switch await manager.sendFromApp(text: text, attachments: attachments, policy: .terminal) {
            case .refused(let reason):
                print("\n  ✖ not accepted: \(reason)")
                prompt()
            case .queuedMidTurn:
                // Local receipt signal (mid-turn early wake §3.8): dim, no
                // message enters history.
                print("\n  \u{1B}[2m· queued for the running turn — read within a few seconds\u{1B}[0m")
                prompt()
            case .heldForRecovery(let notice), .intercepted(let notice):
                print("\n  \(notice)")
                prompt()
            case .accepted:
                break
            }
        }
    }

    /// Split "/attach"'s argument into [path, message?]. The path may be
    /// wrapped in single or double quotes (spaces inside are preserved) or
    /// use backslash-escaped spaces; otherwise it ends at the first space.
    static func splitAttachArgument(_ rest: String) -> [String] {
        guard let quote = rest.first, quote == "\"" || quote == "'" else {
            // Unquoted: honor backslash-escaped spaces, else split at first space.
            var path = ""
            var index = rest.startIndex
            while index < rest.endIndex {
                let ch = rest[index]
                if ch == "\\", rest.index(after: index) < rest.endIndex,
                   rest[rest.index(after: index)] == " " {
                    path.append(" ")
                    index = rest.index(index, offsetBy: 2)
                    continue
                }
                if ch == " " { break }
                path.append(ch)
                index = rest.index(after: index)
            }
            let message = String(rest[index...]).trimmingCharacters(in: .whitespaces)
            return message.isEmpty ? [path] : [path, message]
        }
        let body = rest.dropFirst()
        guard let closing = body.firstIndex(of: quote) else {
            // Unterminated quote: treat the remainder as the whole path.
            return [String(body)]
        }
        let path = String(body[..<closing])
        let message = String(body[body.index(after: closing)...])
            .trimmingCharacters(in: .whitespaces)
        return message.isEmpty ? [path] : [path, message]
    }

    private static func stdinLines() -> AsyncStream<String> {
        AsyncStream { continuation in
            Thread.detachNewThread {
                while let line = WizardIO.nextLine() {
                    continuation.yield(line)
                }
                continuation.finish()
            }
        }
    }

    // MARK: - Shutdown

    // Isolated selftest child only. Use the real signal sources, accepted
    // quit handlers and lease release. Observe only a graceful exit.
    func installShutdownForTesting(_ owner: ConversationManager, lease: InstanceLease,
                                   afterRelease: @escaping @MainActor () -> Void) {
        precondition(adaCLIVersion.hasSuffix("-dev") && Self.leaseForSignalHandler == nil && lease.held)
        manager = owner
        Self.leaseForSignalHandler = lease
        afterReleaseForTesting = afterRelease
        installSignalHandlers()
    }

    private var afterReleaseForTesting: (@MainActor () -> Void)?

    private func installSignalHandlers() {
        let settingsOwner = manager
        let afterRelease = afterReleaseForTesting
        let shutdown = ShutdownSignalCoordinator(settle: {
            print("\nShutting down… (press Ctrl-C again to force exit)")
            await TerminalSession.settleBeforeClosing(settingsOwner)
        }, gracefulExit: {
            AppChatSocketServer.shared.stop()
            // (After an accepted quit: what is left of its bound, not a
            // wait of its own. Otherwise the budget it always had.)
            TerminalSession.shutdownChildProcesses(budgetSeconds: HostExitPlan.cleanupBudget(ordinary: TerminalSession.childShutdownBudgetSeconds))
            PrivateRuntimeEngine.stopOwnAttempts(lockTimeout: HostExitPlan.cleanupBudget(ordinary: 1))   // follow-up 14: our own stop is not a failed install
            TerminalSession.releaseLeaseForShutdown()
            TerminalSession.sayWhoStaysOn()
            ExtrasWorker.finished()
            if adaCLIVersion.hasSuffix("-dev") { afterRelease?() }
            // Host contract: why this process ended (an accepted quit's
            // record, else `signal`), flushed before the end.
            HostExitPlan.writeFinalRecord()
            exit(0)
        }, forceExit: {
            // Keep the lease until process teardown kills every in-process
            // callback. Never unlock while an unsettled save can still write.
            // Second Ctrl-C: the user wants out now — signals go out
            // immediately either way, only the wait is shortened.
            TerminalSession.shutdownChildProcesses(budgetSeconds: HostExitPlan.cleanupBudget(ordinary: 3))
            PrivateRuntimeEngine.stopOwnAttempts(lockTimeout: HostExitPlan.cleanupBudget(ordinary: 1))   // follow-up 14, within what is left of the bound
            HostExitPlan.writeFinalRecord()
            // An accepted quit promised exit 0 (its settlement ran out of
            // time, the quit itself holds); a forced signal exit is 130.
            exit(HostExitPlan.closing ? 0 : 130)
        })
        // An accepted `quit` (host contract) takes the same graceful path,
        // inside its one bound, counted from its acceptance: the forced end
        // starts early enough to be over by then.
        HostQuit.shutdownHandler = { shutdown.requestGraceful() }
        HostQuit.deadlineHandler = { acceptedAt in shutdown.armAbsoluteDeadline(due: acceptedAt + HostQuit.forceAfterSeconds) }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    Self.handleShutdownSignal(settingsOwner, shutdown: shutdown)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private static func handleShutdownSignal(_ manager: ConversationManager, shutdown: ShutdownSignalCoordinator) {
        switch signalAction(quitAccepted: HostExitPlan.closing) {
        case .joinAcceptedQuit: HostQuit.shared.signalJoined()
        case .request:
            manager.sealUpgradeWork(exiting: true)
            shutdown.request()
        }
    }

    /// Cancel updates synchronously. While they unwind or finish a decided
    /// placement, settle settings and owed quit replies in their existing
    /// order. Join before closing servers or releasing the instance lease.
    static func settleBeforeClosing(_ manager: ConversationManager) async {
        manager.sealUpgradeWork(exiting: true)
        await manager.settleSettingsForShutdown(orUntil: { HostQuit.shared.writerDeadline })
        await HostQuit.shared.seal()
        await manager.joinUpgradeWork()
        await BrowserSettingsHost.stopShared()
        await MenuHost.stopShared()
    }

    enum SignalAction: Equatable { case request, joinAcceptedQuit }

    /// What SIGINT or SIGTERM does. After an accepted quit (host contract)
    /// the shutdown belongs to that request: a signal then only joins it.
    /// It is not the second press that forces, it starts nothing (the
    /// request's own order holds: reply, task stop, shutdown), and it does
    /// not move the request's deadline.
    nonisolated static func signalAction(quitAccepted: Bool) -> SignalAction {
        quitAccepted ? .joinAcceptedQuit : .request
    }

    /// Release the instance lease after the poller stopped and the socket
    /// closed. Explicit on every normal path, so the `deinit` fallback of
    /// `InstanceLease` never fires for a session that ended cleanly.
    private func releaseLease() async {
        await BrowserSettingsHost.stopShared()
        await MenuHost.stopShared()
        AppChatSocketServer.shared.stop()
        manager.cancelPendingCheck()
        Self.releaseLeaseForShutdown()
        lease = nil
    }

    /// Signal-handler-safe variant (runs on the main queue): releases the
    /// lease registered at start, once.
    static func releaseLeaseForShutdown() {
        leaseReleaseLock.lock()
        defer { leaseReleaseLock.unlock() }
        if let lease = leaseForSignalHandler, lease.held { lease.release() }
        leaseForSignalHandler = nil
    }

    /// Kill every child the agent spawned (background bash, foreground
    /// subprocesses, language servers, MCP servers) so nothing outlives the
    /// CLI as an orphan. Runs on every exit path AND immediately before the
    /// in-place `execv` of `/restart` and `/upgrade` — where an orphan is not
    /// merely untidy: it stays a child of this pid forever, in its own
    /// session, with no `Process` object left to signal or reap it.
    ///
    /// MCP servers were missing from this list until v0.2.21; every restart
    /// leaked the previous Playwright server (shim + node, sometimes a
    /// browser tree). `includeMCP` exists only for the lifecycle selftest's
    /// negative control.
    ///
    /// The MCP shutdown is terminal and concurrent: it owns servers still
    /// bootstrapping, refuses new spawns, and ends every server in parallel,
    /// so its cost is one client's grace + collection budget
    /// (`MCPClient.shutdownGraceNanos` + `shutdownReapBudgetNanos`), not the
    /// server count or a stuck initialize. The wait budget here leaves room
    /// above that; an overrun is reported, not silent. After an exec the next
    /// image's LeftoverChildSweep collects what was still dying; after a real
    /// exit nothing can, which is why termination is INITIATED for every
    /// owned server before any waiting happens.
    static let childShutdownBudgetSeconds: Double = 15

    /// One monotonic deadline for the whole call (Codex round 2 R-C). The
    /// three registries shut down CONCURRENTLY — background bash jobs,
    /// language servers and MCP servers are independent process trees, and
    /// running them in sequence let the first two spend part of a 3 s
    /// forced-exit budget before an MCP server had even been signalled. The
    /// MCP layer receives the deadline and SIGKILLs no later than
    /// `deadline − ShutdownPlan.collectionReserveNanos`, so termination is
    /// initiated for every owned server with time left for collection; the
    /// semaphore below waits until that same instant, not a fresh budget.
    static func shutdownChildProcesses(includeMCP: Bool = true,
                                       budgetSeconds: Double = childShutdownBudgetSeconds) {
        let deadline = ShutdownDeadline.after(seconds: budgetSeconds)
        ToolExecutor.terminateAllRegisteredProcesses()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await BackgroundProcessRegistry.shared.terminateAll() }
                group.addTask { await LSPRegistry.shared.shutdownAll() }
                if includeMCP {
                    group.addTask { await MCPRegistry.shared.shutdownForExit(deadline: deadline) }
                }
            }
            sem.signal()
        }
        if sem.wait(timeout: deadline.dispatchTime) == .timedOut {
            FileHandle.standardError.write(Data(
                "⚠ child shutdown did not finish within \(Int(budgetSeconds)) s — a server may outlive this process; the next start sweeps leftovers\n".utf8))
        }
    }
}

/// Minimal read-side helper for daemon-mode gating (the full validation lives
/// in the wizard/doctor).
enum TelegramConfig {
    static var isConfigured: Bool {
        let token = KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey) ?? ""
        let chatId = KeychainHelper.load(key: KeychainHelper.telegramChatIdKey) ?? ""
        return !token.isEmpty && !chatId.isEmpty
    }

    /// Whether somebody can write to a Briglia in the background: from its
    /// Telegram chat or a phone. Phones that can't be read are not "none".
    static func reachable(telegram: Bool = TelegramConfig.isConfigured,
                          phones: @autoclosure () -> HostStored<[String]> = HostStoredState.connectedPhones()) -> Bool {
        telegram || phones().value?.isEmpty != true
    }
}


/// Only for whole-process signal exits. A normal host close still settles all
/// callbacks before releasing its lease. Forced exit leaves unlocking to the OS.
@MainActor
final class ShutdownSignalCoordinator {
    private let settle: () async -> Void
    private let gracefulExit: () -> Void
    private let forceExit: () -> Void
    private let graceNanoseconds: UInt64
    private var requested = false
    private var finished = false
    /// An accepted quit armed its deadline: the only one from then on.
    private var absolute = false
    private var deadline: Task<Void, Never>?

    init(graceNanoseconds: UInt64 = 5_000_000_000,
         settle: @escaping () async -> Void,
         gracefulExit: @escaping () -> Void, forceExit: @escaping () -> Void) {
        self.graceNanoseconds = graceNanoseconds
        self.settle = settle; self.gracefulExit = gracefulExit; self.forceExit = forceExit
    }

    /// A signal: the first starts the graceful shutdown, the second forces.
    func request() {
        guard !finished else { return }
        if requested { force(); return }
        start()
    }

    private func start() {
        requested = true
        if !absolute { armDeadline(graceNanoseconds) }
        Task {
            await settle()
            guard !finished else { return }
            finished = true; deadline?.cancel(); deadline = nil
            gracefulExit()
        }
    }
    private func armDeadline(_ grace: UInt64) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(nanoseconds: grace) } catch { return }
            force()
        }
    }

    /// The one deadline of an accepted `quit`: the forced end is due at
    /// `due` (monotonic, as `ProcessInfo.systemUptime`), counted from the
    /// acceptance however late its task first runs on the main actor. It
    /// replaces a signal's shorter one (the settling it bounds includes a
    /// settings save that is being written) and is armed once. Nothing that
    /// arrives later moves it.
    func armAbsoluteDeadline(due: TimeInterval) {
        guard !finished, !absolute else { return }
        absolute = true
        deadline?.cancel()
        deadline = Task {
            // Counted from the acceptance, however late this task first runs.
            let remaining = due - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) } catch { return }
            }
            force()
        }
    }

    /// The graceful request of an accepted `quit`: never the second press
    /// that forces (a shutdown already on its way just goes on), and it
    /// arms nothing when the quit's deadline is running.
    func requestGraceful() {
        guard !finished, !requested else { return }
        start()
    }
    private func force() {
        guard !finished else { return }
        finished = true; deadline?.cancel(); deadline = nil
        forceExit()
    }

    var deadlineIsAbsoluteForTesting: Bool { absolute }
}

/// Selftest seam (dev builds only): the steps of a start that did not get
/// the lease, held one at a time. With `BRIGLIA_TEST_LEASE_STEPS=<folder>`
/// each step, the first time it is reached, leaves `<folder>/<step>` and
/// waits (at most 20 s) for `<folder>/<step>.go`.
enum LeaseStepSeam {
    static let key = "BRIGLIA_TEST_LEASE_STEPS"

    static func reached(_ step: String) {
        guard adaCLIVersion.hasSuffix("-dev"), let folder = ProcessInfo.processInfo.environment[key], !folder.isEmpty else { return }
        let mark = folder + "/" + step
        guard !FileManager.default.fileExists(atPath: mark) else { return }
        try? PrivateStorage.writeAtomically(Data(), to: URL(fileURLWithPath: mark), mode: 0o600)
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while !FileManager.default.fileExists(atPath: mark + ".go"), ProcessInfo.processInfo.systemUptime < deadline { usleep(20_000) }
    }
}
