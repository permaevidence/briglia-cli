import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The member entry protocol (MULTI_ASSISTANT_PLAN §4.4), run from
/// `AdaCLI.main()` right after the profile bootstrap and before
/// ArgumentParser, so no command touches profile state or a bundle resource
/// before it holds its lease:
///
/// 1. extras read their registry record (unlocked) for the generation;
/// 2. create and lock the lease, write its sidecar;
/// 3. THEN re-read the barrier and (extras) the record — removed/regenerated
///    → exit; a barrier → sessions exit, assistants park at startup;
/// 4. assistants run the settings admission check (§5.6);
/// 5. return: the command takes its instance lock and starts.
///
/// "Publish, then look" (the ordering rule): an upgrader publishes the
/// barrier then probes leases; a remover publishes `removing` then probes.
/// Without coordination a session holds only solo publication admission.
enum MemberEntry {
    enum Role: Equatable {
        case assistant(kind: String)
        case session(kind: String)
        /// `briglia upgrade --recover`: a session that may enter during a
        /// barrier because it takes `upgrade.lock` itself (§6.5).
        case recovery
    }

    /// This process's lease (nil when exempt or coordination is inactive).
    // A turn and its tools may already be reading this during first add.
    private static let memberLock = NSLock()
    nonisolated(unsafe) private static var member: MemberLease?
    nonisolated(unsafe) private static var registeredLiveExit = false
    private(set) static var current: MemberLease? {
        get { memberLock.lock(); defer { memberLock.unlock() }; return member }
        set { memberLock.lock(); member = newValue; memberLock.unlock() }
    }

    /// The caller holds upgrade and enrollment admission. Startup entry can
    /// park, exec or exit, none of which is appropriate inside a live turn.
    static func joinRunningDefault(kind: String) throws -> MemberLease {
        let lease = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant",
                                           sessionKind: kind, profile: AssistantProfile.defaultName)
        memberLock.lock()
        defer { memberLock.unlock() }
        guard member == nil, AssistantProfile.isDefault, lease.verifiesCurrentProcess(),
              registeredLiveExit || atexit({ MemberEntry.releaseAtExit() }) == 0 else {
            lease.release()
            throw EnrollmentWait.membership
        }
        registeredLiveExit = true
        member = lease
        return lease
    }

    static func undoJoin(_ lease: MemberLease) {
        memberLock.lock()
        defer { memberLock.unlock() }
        guard member === lease else { return }
        member = nil
        lease.release()
    }
    /// This profile's registry generation (extras).
    nonisolated(unsafe) private(set) static var generation: String?
    /// Writer leases this process created (its own registry transactions).
    nonisolated(unsafe) static var ownTxIds = Set<String>()
    private static let txLock = NSLock()

    static func noteOwnTx(_ id: String) { txLock.lock(); ownTxIds.insert(id); txLock.unlock() }
    static func forgetOwnTx(_ id: String) { txLock.lock(); ownTxIds.remove(id); txLock.unlock() }
    static func isOwnTx(_ id: String) -> Bool { txLock.lock(); defer { txLock.unlock() }; return ownTxIds.contains(id) }

    // MARK: Classification

    /// Commands that never take a lease (§6.1 exempt list): version/help,
    /// the resource-free release identity, the exec trampolines, installer
    /// probes (including bundle-check), read-only doctor,
    /// the supervisor (it holds no profile state) and dev selftests (which
    /// run against temporary roots).
    static func classify(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) -> Role? {
        let words = arguments
        if words.contains("--version") || words.contains("--help") || words.contains("-h") { return nil }
        if words == ["bundle-check"] { return nil }
        // No subcommand = chat (the default command).
        guard let first = words.first(where: { !$0.hasPrefix("-") }) else { return .assistant(kind: "chat") }
        switch first {
        case "help", "__release-identity", "__setsid-exec", "__gate-exec", "__detach-spawn":
            return nil
        case "setup-api" where words == ["setup-api", "discover"]:
            // Host contract: strictly read-only (it joins no assistant and
            // writes nothing, not even a member lease). Only the verb as it
            // is accepted, alone: any other shape (`setup-api status
            // discover`, an extra argument) enters as every `setup-api`
            // command always did.
            return nil
        case "chat":
            return .assistant(kind: "chat")
        case "daemon":
            return words.contains("--all") ? nil : .assistant(kind: "daemon")
        case "doctor":
            return words.contains("--read-only") ? nil : .session(kind: "doctor")
        case "upgrade", "update":
            return words.contains("--recover") ? .recovery : .session(kind: "upgrade")
        case "__board-probe", "__stage3-manager-check":
            return adaCLIVersion.hasSuffix("-dev") ? .assistant(kind: "probe") : .session(kind: "probe")
        case "__upgrade-readiness-check":
            return adaCLIVersion.hasSuffix("-dev") ? .assistant(kind: "probe") : .session(kind: "probe")
        case "__phonelink-build-probe":
            // Stage S0 build proof: state-independent (published vectors, a
            // loopback echo). It joins no assistant and takes no lease, so
            // it creates nothing even with coordination active.
            return nil
        case "__phonelink-selftest":
            // Stage S2: BrigliaLink against its vector files. It reads those
            // files and computes; no state, no assistant, no lease.
            return nil
        case "__room-selftest", "__room-history-selftest":
            // Both hidden commands use only scratch roots and synthetic
            // identities, including when invoked outside a dev build.
            return nil
        case "__phone-transport-selftest", "__phone-sim", "__phone-relay":
            // Stage S4: the relay transport's selftest, the phone simulator
            // and the fake relay. They use loopback sockets, memory and (the
            // simulator) a directory the caller names; none reads or writes
            // an assistant's state, so none joins one or takes a lease.
            return nil
        case "__member-probe":
            // Selftest probe: an assistant only in development builds.
            return words.contains("--assistant") && adaCLIVersion.hasSuffix("-dev")
                ? .assistant(kind: "probe") : .session(kind: "probe")
        default:
            // Dev selftests run against temporary roots (development builds only).
            if adaCLIVersion.hasSuffix("-dev"), first.hasSuffix("selftest") { return nil }
            return .session(kind: first)
        }
    }

    // MARK: Entry

    static func fail(_ message: String, code: Int32 = 2) -> Never {
        FileHandle.standardError.write(Data(("✖ " + message + "\n").utf8))
        current?.release()
        // (A hosted daemon only: a start refused here is a failed start.)
        HostExitRecord.write(.startFailed, detail: "assistant entry")
        exit(code)
    }

    static func leaseDirectory(profile: String, generation: String?) -> URL? {
        MemberLeases.directory(profile: profile, generation: generation)
    }

    /// Both service and toolchain default to status. An explicit toolchain
    /// status may also name a pack and take --json or --packs.
    private static func isDiagnostic(_ arguments: [String]) -> Bool {
        switch arguments.first {
        case "doctor": return true
        case "service": return arguments.count == 1 || arguments == ["service", "status"]
        case "toolchain":
            let tail = arguments.dropFirst()
            return tail.first == "status" || tail.allSatisfy { $0 == "--json" || $0 == "--packs" }
        default: return false
        }
    }

    /// Follow a relocated root, without opening a file or FIFO. Lookup
    /// failures alone do not establish that the root is a non-directory.
    private static func isNonDirectory(_ root: URL) -> Bool {
        var info = stat()
        return stat(root.path, &info) == 0 && info.st_mode & S_IFMT != S_IFDIR
    }

    static func enter(arguments: [String], settings: UpgradeCoordinator.Settings? = nil) {
        guard let role = classify(arguments) else { return }
        // The local runner adapter publishes its session after validating
        // stdin and the starter. Never re-exec it with an unread capability.
        if arguments.starts(with: ["setup-api", "extras-runner"]) { return }
        // Identification and migration own their own zero-write preflight.
        // Leave pending installs to the command gates (including setup-api's
        // structured refusal). No member or publication directory yet.
        if arguments == ["setup-api", "status"] || arguments == ["setup-api", "migrate"] ||
            ["migrate", "__migrate-run", "__migrate-probe", "__migrate-gate"].contains(arguments.first ?? "") { return }
        let diagnostic = isDiagnostic(arguments)
        let migration = IdentityMigration.status()
        if migration.pending {
            // Diagnostics remain usable. API verbs have their own JSON
            // migration_needed response, including the service verbs.
            if arguments.first == "setup-api" || diagnostic { return }
            print(IdentityMigration.pendingMessage(migration))
            exit(2)
        }
        if diagnostic, AssistantProfile.isDefault, !CoordinationMode.active {
            // A non-directory cannot contain a publication lock. Let doctor
            // report it. Solo diagnostics never create state or run recovery.
            if arguments.first == "doctor", isNonDirectory(StoragePaths.dataRoot) { return }
            guard SoloPublication.enterDiagnostic() else { fail(UpgradeBarrier.updatingMessage, code: 75) }
            if !CoordinationMode.active { return }
        }
        if arguments.first == "trigger", AssistantProfile.isDefault,
           let root = [StoragePaths.configRoot, StoragePaths.dataRoot].first(where: isNonDirectory) {
            // Publication itself needs the data root. Diagnose a bad root
            // before attempting admission, without creating or tightening it.
            IdentityMigration.reportStorageError(PrivateStorage.StorageError(
                description: "cannot create directory \(root.path): \(root.path) exists and is not a directory"))
            exit(2)
        }
        if role != .recovery {
            guard SoloPublication.enter() else { fail(UpgradeBarrier.updatingMessage, code: 75) }
            recoverBeforeEntry(role: role, settings: settings ?? .init())
        }
        // An extra always enters: without a registry it is refused there.
        if CoordinationMode.active || AssistantProfile.isExtra { enter(role: role) }
    }

    static func enterRunnerAPI() throws {
        guard AssistantProfile.isDefault, !IdentityMigration.status().pending,
              AssistantRegistry.presence() == .present else { throw ExtrasRunner.Failure.unavailable }
        guard SoloPublication.enter() else { throw ExtrasRunner.Failure.busy }
        let directory = MemberLeases.defaultDirectory()
        current = try MemberLease.create(in: directory, role: "session", sessionKind: "setup-api",
                                         profile: AssistantProfile.defaultName)
        atexit { MemberEntry.releaseAtExit() }
        guard UpgradeBarrier.current()?.isActive != true else { throw ExtrasRunner.Failure.busy }
        startSessionBarrierWatch()
    }

    static func enter(role: Role) {
        let profile = AssistantProfile.selectedName
        // 1. Generation (extras), unlocked.
        if AssistantProfile.isExtra {
            guard let record = registryRecord(profile) else {
                fail("This assistant is not registered on this computer (it may have been removed). Run `briglia profiles list`.")
            }
            guard record.state == "active" || provisioningAdmits(record, role: role) else {
                fail(record.state == "adding" ? "This assistant is still being set up; try again in a moment."
                                              : "This assistant is being removed.")
            }
            generation = record.generation
            enteredRole = role
        }
        guard let directory = leaseDirectory(profile: profile, generation: generation) else {
            fail("This assistant is not registered on this computer.")
        }
        // 2. Lease.
        let (roleName, kind): (String, String) = {
            switch role {
            case .assistant(let k): return ("assistant", k)
            case .session(let k): return ("session", k)
            case .recovery: return ("session", "upgrade-recover")
            }
        }()
        MemberLeases.sweep(directory)
        do {
            current = try MemberLease.create(in: directory, role: roleName, sessionKind: kind, profile: profile)
            if role == .recovery { try current?.update { $0.recovery = true } }
        } catch {
            fail("\(error)", code: 1)
        }
        // Released at every normal exit (a crash leaves a free lock that the
        // next sweep removes).
        atexit { MemberEntry.releaseAtExit() }
        acknowledgeReexecFromBarrier(role: role)
        // Dev-only seam: widen the window between publishing the lease and
        // looking at the barrier/registry (race tests, §16 6a/6d).
        if adaCLIVersion.hasSuffix("-dev"), let ms = Double(ProcessInfo.processInfo.environment["BRIGLIA_TEST_ENTRY_PAUSE_MS"] ?? ""), ms > 0 {
            Thread.sleep(forTimeInterval: ms / 1000)
        }
        // 3. Look.
        recheckRecord(profile)
        if role != .recovery {
            switch role {
            case .session:
                if let barrier = UpgradeBarrier.current(), barrier.isActive { fail(UpgradeBarrier.updatingMessage, code: 75) }
                UpgradeBarrier.reexecIfOlder()
            case .assistant:
                parkAtStartupIfNeeded()
                UpgradeBarrier.reexecIfOlder()
                // 4. Settings admission.
                settingsAdmission(profile: profile)
            case .recovery:
                break
            }
        }
        if case .session(let kind) = role, longLivedSessionKinds.contains(kind) {
            startSessionBarrierWatch()
        }
    }

    static func setTestMember(_ lease: MemberLease?) {
        guard adaCLIVersion.hasSuffix("-dev") else { return }
        current = lease
        // Exempt selftests skip entry. An extra's lease directory pins its generation.
        generation = lease.flatMap {
            $0.sidecar.profile == AssistantProfile.defaultName ? nil : $0.directory.lastPathComponent
        }
    }

    static func releaseAtExit() { current?.release() }

    /// Status lines printed before the command set up its own buffering.
    static func say(_ line: String) {
        print(line)
        fflush(stdout)
    }

    /// Late enrollment (Codex stage-2 R1): an assistant that entered while
    /// coordination was inactive re-checks right after taking its instance
    /// lock (which touches no state). If a registry appeared meanwhile it runs
    /// the assistant entry protocol now ("publish, then look" against the
    /// first `profiles add`, which publishes the registry, then probes for
    /// unleased instances and waits for this enrollment).
    static func enrollLateIfNeeded(kind: String) {
        guard current == nil else { return }
        // Dev-only seam: widen the window between taking the instance lock
        // and looking for the registry (the first-add race test).
        if adaCLIVersion.hasSuffix("-dev"), let ms = Double(ProcessInfo.processInfo.environment["BRIGLIA_TEST_LATE_ENROLL_PAUSE_MS"] ?? ""), ms > 0 {
            Thread.sleep(forTimeInterval: ms / 1000)
        }
        guard AssistantRegistry.presence() != .absent else { return }
        enter(role: .assistant(kind: kind))
    }

    /// Stage 4 (§28.6 S4-P1): a provisional (`adding`) record admits exactly
    /// one kind of member — the `__profile-init` child of the add operation
    /// that published it, identified by `BRIGLIA_PROVISIONING_OP`, while that
    /// operation's tx lease is still held. Nothing else enters before the
    /// record is activated.
    static let provisioningOpKey = "BRIGLIA_PROVISIONING_OP"
    nonisolated(unsafe) private(set) static var enteredRole: Role?

    static func provisioningAdmits(_ record: AssistantRegistry.Record, role: Role?,
                                   environment: [String: String] = ProcessInfo.processInfo.environment,
                                   paths: AssistantRegistry.Paths = .live) -> Bool {
        guard record.state == "adding", case .session(let kind)? = role, kind == "__profile-init",
              let op = environment[provisioningOpKey], !op.isEmpty, record.addingOp == op else { return false }
        return ProfileFileLock.probe(paths.txLease(op)) == .live
    }

    static func registryRecord(_ profile: String) -> AssistantRegistry.Record? {
        (try? AssistantRegistry.read(.live))??.record(profile)
    }

    /// Step 3 for extras: the record is still there, active, same generation.
    static func recheckRecord(_ profile: String) {
        guard AssistantProfile.isExtra else { return }
        guard let record = registryRecord(profile), record.state == "active" || provisioningAdmits(record, role: enteredRole),
              record.generation == generation else {
            fail("This assistant was removed. / Questo assistente è stato rimosso.")
        }
    }

    // MARK: Startup parking (§6.3 step 11)

    /// An assistant that finds an open barrier parks before touching state,
    /// acking `parked` so the coordinator adds it to the snapshot; on
    /// `committed` it re-execs if its image is older; on `cancelled` it
    /// continues. A stuck barrier keeps it parked.
    static func parkAtStartupIfNeeded(poll: TimeInterval = 2) {
        var told = false
        while let barrier = UpgradeBarrier.current(), barrier.isActive {
            // A dead coordinator (open/committed and upgrade.lock free): the
            // starting assistant owns recovery/closure, before any profile
            // initialisation or bundle access (Codex stage-2 R7).
            if barrier.state == .open || barrier.state == .committed {
                recoverAtStartupIfOrphaned(barrier)
                if let again = UpgradeBarrier.current(), again.id == barrier.id, again.state != barrier.state { continue }
            }
            switch barrier.state {
            case .open, .stuck:
                if !told {
                    say(barrier.state == .stuck ? "· \(UpgradeBarrier.stuckMessage)"
                        : "· Briglia is updating; this assistant starts when the update finishes.")
                    told = true
                }
                if barrier.state == .open, let lease = current {
                    UpgradeBarrier.writeAck(UpgradeBarrier.Ack(barrierId: barrier.id, incarnation: lease.sidecar.incarnation,
                                                               state: barrier.intentID == nil ? .parked : .busy, reason: "starting"), lease: lease.uuid)
                }
                Thread.sleep(forTimeInterval: poll)
            case .committed:
                // Run only on the committed pair: older image → re-exec; a disk
                // that does not match the commit → wait (never run unverified).
                guard UpgradeBarrier.committedPairOnDisk(barrier) else {
                    if !told { say("· Briglia is finishing an update; this assistant starts when it is done."); told = true }
                    Thread.sleep(forTimeInterval: poll)
                    continue
                }
                UpgradeBarrier.reexecIfOlder()
                return
            default:
                return
            }
        }
    }

    static func recoverAtStartupIfOrphaned(_ barrier: UpgradeBarrier.Record, paths: UpgradeBarrier.Paths = .live) {
        guard case .acquired(let lock) = UpgradeFiles.take(paths.lock) else { return }
        defer { lock.release() }
        if barrier.intentID != nil {
            do {
                try UpgradeCoordinator.reconcileDecision(.init(paths: paths), now: Int(Date().timeIntervalSince1970), running: nil)
            } catch { return }
        }
        guard let again = UpgradeBarrier.current(paths), again.id == barrier.id else { return }
        switch again.state {
        case .open:
            let outcome = UpgradeJournal.recover(again, allowStuck: false, paths: paths)
            say("· Recovered an interrupted update: \(outcome)")
        case .committed:
            UpgradeCoordinator.closeIfPossible(.init(paths: paths), holdingLock: true)
        default:
            break
        }
    }

    // MARK: Settings admission (§4.4 step 4, §5.6)

    /// A starting assistant waits while an offline setter's transaction of
    /// this profile is live. Never-multi default briefly takes
    /// `machine/identity-tx.lock`. When another assistant of this profile is
    /// already running, the writer may be that assistant: entry continues and
    /// the instance lock reports "already running" as today.
    static func settingsAdmission(profile: String, poll: TimeInterval = 1, maxWait: TimeInterval = .infinity) {
        let started = Date()
        var told = false
        while true {
            switch admissionBlocker(profile: profile) {
            case .none:
                return
            case .some(let why):
                if otherAssistantRunning(profile) { return }
                if !told { say("· \(why)"); told = true }
                if Date().timeIntervalSince(started) > maxWait { return }
                Thread.sleep(forTimeInterval: poll)
            }
        }
    }

    static let settingsFinishingMessage = "a settings change for this assistant is finishing; starting in a moment"

    /// nil = admitted.
    static func admissionBlocker(profile: String, paths: AssistantRegistry.Paths = .live) -> String? {
        switch AssistantRegistry.presence(paths) {
        case .absent:
            guard profile == AssistantProfile.defaultName else { return "this assistant's registry is missing" }
            try? MachinePaths.ensureMachineDir()
            switch ProfileFileLock.take(MachinePaths.identityTxLock) {
            case .acquired(let lock): lock.release(); return nil
            case .busy: return settingsFinishingMessage
            case .failed: return nil    // the setter path fails closed on its own
            }
        case .unreadable(let why):
            return "the assistants registry cannot be read (\(why))"
        case .present:
            do {
                return try AssistantRegistry.withLock(paths) { doc -> String? in
                    guard let record = doc?.record(profile) else { return nil }
                    for (_, active) in record.activeTx where !isOwnTx(active.txId) {
                        if ProfileFileLock.probe(paths.txLease(active.txId)) != .dead { return settingsFinishingMessage }
                    }
                    return nil
                }
            } catch {
                return "\(error)"
            }
        }
    }

    static func otherAssistantRunning(_ profile: String) -> Bool {
        guard let dir = leaseDirectory(profile: profile, generation: generation) else { return false }
        return !MemberLeases.users(dir, assistantsOnly: true, except: current?.uuid).isEmpty
    }

    // MARK: Startup re-exec during a committed barrier (Codex R1)

    /// The barrier this image was re-executed for by `reexecIfOlder` (the
    /// restart marker's counterpart on that path), or nil.
    nonisolated(unsafe) private(set) static var reexecBarrierId: String?

    /// The new image of a participant re-executed by `reexecIfOlder` acks
    /// `restarted` under its old lease right away, before startup recovery
    /// can close the barrier, so closure never records it as not restarted.
    static func acknowledgeReexecFromBarrier(role: Role, paths: UpgradeBarrier.Paths = .live) {
        guard let raw = ProcessInfo.processInfo.environment[UpgradeBarrier.reexecFromKey] else { return }
        unsetenv(UpgradeBarrier.reexecFromKey)
        let parts = raw.split(separator: " ").map(String.init)
        guard parts.count == 2, case .assistant = role, let lease = current,
              let barrier = UpgradeBarrier.current(paths), barrier.id == parts[0], barrier.state == .committed || barrier.state == .closed,
              barrier.participants?.contains(where: { $0.lease == parts[1] }) == true else { return }
        reexecBarrierId = barrier.id
        if barrier.state == .committed {
            UpgradeBarrier.writeAck(.init(barrierId: barrier.id, incarnation: lease.sidecar.incarnation, state: .restarted,
                                          reason: nil, releaseSequence: ReleaseSequence.compiled),
                                    lease: parts[1], paths)
        }
    }

    // MARK: Promotion (menu → terminal chat, quick setup → chat)

    /// Role session → assistant without releasing the lease, then steps
    /// (3)–(4) again (§4.4). Returns a refusal text when the switch must not
    /// happen (a barrier opened meanwhile).
    static func promoteToAssistant(kind: String = "chat") -> String? {
        // From here on this process is the terminal chat: every self-restart
        // (including the re-exec just below) must start `briglia chat`, never
        // the menu / quick setup it was launched as (RestartArgv).
        guard SoloPublication.enter() else { return UpgradeBarrier.updatingMessage }
        RestartArgv.switchToChat()
        guard let lease = current else {
            recoverBeforeEntry(role: .assistant(kind: kind))
            return nil
        }
        do { try lease.update { $0.role = "assistant"; $0.sessionKind = kind } } catch { return "\(error)" }
        stopSessionBarrierWatch()
        recheckRecord(AssistantProfile.selectedName)
        parkAtStartupIfNeeded()
        settingsAdmission(profile: AssistantProfile.selectedName)
        return nil
    }

    // MARK: Long-lived sessions close themselves when a barrier opens

    static let longLivedSessionKinds: Set<String> = ["menu", "setup", "quicksetup", "setup-api"]
    nonisolated(unsafe) private static var watchThread: Thread?
    nonisolated(unsafe) private static var watchStopped = false
    /// Set by the coordinator path: this process opened the barrier.
    nonisolated(unsafe) static var isCoordinator = false

    static func startSessionBarrierWatch(poll: TimeInterval = 2) {
        let thread = Thread {
            while !watchStopped {
                Thread.sleep(forTimeInterval: poll)
                if watchStopped || isCoordinator { continue }
                if let b = UpgradeBarrier.current(), b.state == .open || b.state == .stuck {
                    // (0.2.80) Decided with an operation that ends through
                    // its own answer (setup-api's wait-mode sign-in) in one
                    // place (`SessionExitGate`): from here on the barrier
                    // ends this session. A registered wait mode is asked to
                    // end and its answer exits (75); past the handshake's
                    // bound, the forced exit below follows.
                    switch SessionExitGate.shared.watcherDecides() {
                    case .answerOwnsExit:
                        while true { Thread.sleep(forTimeInterval: 60) }
                    case .handshake(let handshake):
                        if handshake() { while true { Thread.sleep(forTimeInterval: 60) } }
                        SessionExitGate.shared.watcherForces()
                    case .exitNow:
                        break
                    }
                    // Never cut a settings write in half: wait for a short
                    // settings commit of this process (plan B.10), the
                    // pending-changes lock and the secrets lock (every
                    // secrets write holds it), then go.
                    let deadline = Date().addingTimeInterval(30)
                    while SettingsClient.shortCommitsInProgress > 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
                    KeychainHelper.withSecretsLockForExit {
                        // Lock order: secrets.lock → settings-pending.lock.
                        _ = SettingsPendingStore.holdLockForExit()
                        print("\n· \(UpgradeBarrier.updatingMessage)")
                        fflush(stdout)
                        current?.release()
                        exit(75)
                    }
                }
            }
        }
        thread.name = "briglia.session-barrier-watch"
        watchThread = thread
        thread.start()
    }

    static func stopSessionBarrierWatch() { watchStopped = true }
}

/// Installer and recovery verification probes (§6.1 exempt): the
/// coordinator runs the staged/installed binary with
/// `BRIGLIA_UPGRADE_PROBE=<barrier id>`; it is valid only while that barrier
/// is open or committed and `upgrade.lock` is held (a probe never takes it).
enum UpgradeProbe {
    static func valid(_ token: String) -> Bool {
        guard let barrier = UpgradeBarrier.current(), barrier.id == token, barrier.isActive else { return false }
        return ProfileFileLock.probe(UpgradeBarrier.Paths.live.lock) == .live
    }
}
