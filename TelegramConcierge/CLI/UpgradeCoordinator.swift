import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The machine upgrade barrier (MULTI_ASSISTANT_PLAN §6.3): every running
/// assistant reaches a restart-ready point and parks, then the binary and
/// bundle are swapped under a crash-safe journal, then every one restarts.
/// A busy assistant delays the upgrade (up to 10 minutes, D17); nobody's
/// work is killed. Used by `briglia upgrade` (a session coordinator) and by
/// the default assistant's `/upgrade` (an assistant coordinator).
enum UpgradeCoordinator {
    struct Settings {
        var paths: UpgradeBarrier.Paths = .live
        var publication: IntentPublication?
        // Ordinary callers keep their historical Outcome text. Deliver the
        // decision alongside it before returning to the command actor.
        var ordinaryFailure: ((UpgradeService.Failure) -> Void)?
        var solo = false
        var ready: () async -> Bool = { true }
        var registryPaths: AssistantRegistry.Paths = .live
        var executable: URL = UpgradeService.executableURL
        var waitSeconds: TimeInterval = UpgradeCoordinator.defaultWaitSeconds
        var poll: TimeInterval = 1
        var ownLease: MemberLease? = MemberEntry.current
        /// One progress line at most per waiting episode, plus results.
        var progress: (String) -> Void = { print($0) }
        /// The data roots whose unfinished-turn checkpoint must not exist.
        var checkpointRoots: () -> [URL] = UpgradeCoordinator.registeredDataRoots
        /// The anti-rollback floor of the candidate's trust domain (re-read
        /// under the upgrade lock).
        var trustFloor: () -> ReleaseTrustStore.Floor = { ReleaseTrustStore.cli.floor(for: ReleasePolicy.effective.trustDomain) }
        var installedSequence: (URL) -> Int? = { UpgradeBarrier.installedSequence(.live, executable: $0) }
        /// The names still waited for, after every poll (for `/status`).
        var onWaiting: ([String]) -> Void = { _ in }
        /// The user asked to stop waiting (`/upgrade cancel`, `/stop`):
        /// honoured only before anything is installed.
        var cancelRequested: () -> Bool = { false }
        /// Under the placement lock, close the manager's cancellation window
        /// only if no request arrived since the preceding check.
        var closeCancellation: () -> Bool = { true }
        /// Running Briglias without a member lease (refused, R1).
        var unleased: () -> [UnleasedInstances.Finding] = { UnleasedInstances.findings() }

        func beginPublication() -> Bool {
            !cancelRequested() && closeCancellation()
        }
    }

    enum Reason: String, Error {
        case busy = "busy_return", unwritable, trust = "trust_refused"
        case host = "needs_newer_host", invalid = "manifest_invalid"
        case recovery = "stuck_recovery"
    }

    enum Outcome: Equatable {
        case publicationFailed(Reason)
        case committed(version: String, barrierId: String)
        case cancelled(String)
        case refused(String)
        case stuck(String)
    }

    struct MemberDir: Equatable { var profile: String; var generation: String?; var directory: URL }

    /// 10 minutes (D17); development builds may shorten it for tests.
    static var defaultWaitSeconds: TimeInterval {
        if adaCLIVersion.hasSuffix("-dev"), let v = Double(ProcessInfo.processInfo.environment["BRIGLIA_TEST_UPGRADE_WAIT_SECONDS"] ?? ""), v > 0 { return v }
        return 600
    }

    /// The trust rule at publication (§5.1): candidate ≥ the persisted floor
    /// of its trust domain (equality is normal), and > the installed
    /// sequence. nil = accepted.
    static func trustRefusal(candidate: Int, floor: Int?, installed: Int?) -> String? {
        if let floor, candidate < floor {
            return "the release (sequence \(candidate)) is older than this computer's trusted floor \(floor); refusing"
        }
        if let installed, candidate <= installed {
            return "the release (sequence \(candidate)) is not newer than what is installed (\(installed)); nothing to do"
        }
        return nil
    }

    static let alreadyRunning = "An update or a recovery is already running on this computer. Try again in a moment. / Un aggiornamento o un ripristino è già in corso su questo computer. Riprova tra poco."

    // MARK: Lock and the previous barrier

    /// A command in its own process may wait: a status answer or a new
    /// assistant holds this lock too, for a moment.
    static func acquire(_ paths: UpgradeBarrier.Paths = .live,
                        waitSeconds: Double = 0) -> Result<ProfileFileLock, UpgradeJournal.Failure> {
        switch UpgradeFiles.take(paths.lock, waitSeconds: waitSeconds) {
        case .acquired(let l): return .success(l)
        case .busy: return .failure(.init(alreadyRunning, reason: .busy))
        case .failed(let why): return .failure(.init(why))
        }
    }

    /// With `upgrade.lock` held: an earlier barrier must be finished before a
    /// new one opens. nil = clear to proceed.
    static func settlePrevious(_ settings: Settings) -> String? {
        let previous = UpgradeBarrier.current(settings.paths)
        if let previous, previous.state == .closed, previous.reason == UpgradeJournal.repairReason {
            if case .absent = UpgradeBarrier.journal(settings.paths) { return nil }
            do { try UpgradeJournal.finishRepair(previous, settings.paths); return nil }
            catch { return UpgradeBarrier.stuckMessage }
        }
        switch UpgradeBarrier.journal(settings.paths) {
        case .absent: break
        case .malformed: return UpgradeBarrier.stuckMessage
        case .value(let journal):
            guard let previous, UpgradeJournal.valid(journal, for: previous) else { return UpgradeBarrier.stuckMessage }
        }
        guard let barrier = previous else { return nil }
        switch barrier.state {
        case .cancelled:
            if case .value = UpgradeBarrier.journal(settings.paths) {
                guard case .cancelled = UpgradeJournal.recover(barrier, allowStuck: false, paths: settings.paths) else {
                    return UpgradeBarrier.stuckMessage
                }
            }
            guard case .absent = UpgradeBarrier.journal(settings.paths) else { return UpgradeBarrier.stuckMessage }
            return nil
        case .closed:
            UpgradeJournal.cleanup(settings.paths)
            guard case .absent = UpgradeBarrier.journal(settings.paths) else { return UpgradeBarrier.stuckMessage }
            return nil
        case .stuck:
            return UpgradeBarrier.stuckMessage
        case .open:
            // Its coordinator died (we hold the lock): the recovery table.
            switch UpgradeJournal.recover(barrier, allowStuck: false, paths: settings.paths) {
            case .cancelled, .nothing, .closedCleanup: return nil
            case .committed: return closeRefusal(settings)
            case .stuck(let why), .malformed(let why): return why
            }
        case .committed:
            return closeRefusal(settings)
        }
    }

    static func closeRefusal(_ settings: Settings) -> String? {
        switch closeAttempt(settings) {
        case .closed: return nil
        case .pairMismatch: return UpgradeBarrier.stuckMessage
        case .waiting:
            settings.ordinaryFailure?(.refused(.busy))
            return "The previous update is still finishing (assistants are restarting); try again in a minute."
        }
    }

    // MARK: Participants

    static func memberDirectories(_ registryPaths: AssistantRegistry.Paths = .live,
                                  defaultDirectory: URL = MemberLeases.defaultDirectory()) -> [MemberDir] {
        var dirs = [MemberDir(profile: AssistantProfile.defaultName, generation: nil, directory: defaultDirectory)]
        if let doc = (try? AssistantRegistry.read(registryPaths)) ?? nil {
            for r in doc.records where r.name != AssistantProfile.defaultName {
                let dir = registryPaths.root.appendingPathComponent("members", isDirectory: true)
                    .appendingPathComponent(r.name, isDirectory: true).appendingPathComponent(r.generation, isDirectory: true)
                dirs.append(MemberDir(profile: r.name, generation: r.generation, directory: dir))
            }
        }
        return dirs
    }

    static func registeredDataRoots() -> [URL] {
        var roots = [MachinePaths.defaultDataRoot()]
        if let doc = (try? AssistantRegistry.read(.live)) ?? nil {
            roots += doc.records.filter { $0.name != AssistantProfile.defaultName }.map { AssistantProfile.extraDataRoot($0.name) }
        }
        return roots
    }

    static func displayName(_ profile: String, _ registryPaths: AssistantRegistry.Paths) -> String {
        if let r = ((try? AssistantRegistry.read(registryPaths)) ?? nil)?.record(profile) { return r.displayName }
        return profile == AssistantProfile.defaultName ? (KeychainHelper.load(key: KeychainHelper.assistantNameKey) ?? "Bree") : profile
    }

    private static func instanceFailure(_ findings: [UnleasedInstances.Finding]) -> Reason {
        for finding in findings {
            if case .uncheckable = finding.kind { return .trust }
        }
        return .busy
    }

    // MARK: Run (steps 3–10)

    /// Selftests (development builds only): replaces the barrier protocol;
    /// receives the real after-commit closure.
    nonisolated(unsafe) static var runOverrideForTesting: ((StagedUpgrade, Settings, (UpgradeBarrier.Record) async -> Void) async -> Outcome)?

    static func run(staged: StagedUpgrade, settings: Settings, holding lock: ProfileFileLock,
                    afterCommit: (UpgradeBarrier.Record) async -> Void = { _ in }) async -> Outcome {
        withExtendedLifetime(lock) {}
        if adaCLIVersion.hasSuffix("-dev"), let override = runOverrideForTesting { return await override(staged, settings, afterCommit) }
        let paths = settings.paths
        let own = settings.ownLease
        if settings.publication != nil { UpgradeService.swapHook("coordinator", staged.binary) }
        // 3. Publish the barrier (under registry.lock when there is one).
        var barrier = UpgradeBarrier.Record(
            id: settings.publication?.barrierID ?? UUID().uuidString.lowercased(), state: .open, targetVersion: staged.version, targetSequence: staged.sequence,
            openedAt: Date(),
            coordinator: .init(lease: own?.uuid ?? "", pid: getpid(), processStartTime: ProcessIdentity.selfStartTime),
            participants: nil, committedBinarySHA256: nil, reason: nil)
        barrier.executable = settings.executable.path
        barrier.intentID = settings.publication?.id
        // Every running Briglia must be a member (R1): one without a lease
        // would never park.
        let unleased = settings.unleased()
        if !unleased.isEmpty {
            settings.ordinaryFailure?(.refused(instanceFailure(unleased)))
            return settings.publication == nil ? .refused(UnleasedInstances.describe(unleased)) : .publicationFailed(instanceFailure(unleased))
        }
        do {
            if AssistantRegistry.exists(settings.registryPaths) {
                try AssistantRegistry.withLock(settings.registryPaths) { doc in
                    for r in doc?.records ?? [] {
                        // A provisional add whose `profiles add` died is inert (never
                        // admissible); a live one is still being set up.
                        if r.state == "adding", let op = r.addingOp,
                           ProfileFileLock.probe(settings.registryPaths.txLease(op)) == .dead { continue }
                        if r.state == "adding" { throw UpgradeJournal.Failure("‘\(r.displayName)’ is being set up; try again in a minute", reason: .busy) }
                        if r.state != "active" { throw UpgradeJournal.Failure("‘\(r.displayName)’ is being removed; try again in a minute", reason: .busy) }
                        for (_, a) in r.activeTx where ProfileFileLock.probe(settings.registryPaths.txLease(a.txId)) != .dead {
                            throw UpgradeJournal.Failure("a settings change of ‘\(r.displayName)’ is finishing; try again in a minute", reason: .busy)
                        }
                    }
                    UpgradeBarrier.clearAcks(paths)
                    try UpgradeBarrier.writeBarrier(barrier, paths)
                }
            } else {
                UpgradeBarrier.clearAcks(paths)
                try UpgradeBarrier.writeBarrier(barrier, paths)
            }
        } catch {
            if settings.publication != nil { return .publicationFailed((error as? UpgradeJournal.Failure)?.reason ?? .unwritable) }
            settings.ordinaryFailure?(.refused((error as? UpgradeJournal.Failure)?.reason ?? .unwritable))
            return .refused("\(error)")
        }
        MemberEntry.isCoordinator = true
        try? own?.update { $0.coordinator = true }
        func cancel(_ why: String, _ reason: Reason = .busy, ordinary: UpgradeService.Failure? = nil) -> Outcome {
            barrier.state = .cancelled
            barrier.reason = why
            try? UpgradeBarrier.writeBarrier(barrier, paths)
            try? own?.update { $0.coordinator = false }
            MemberEntry.isCoordinator = false
            settings.ordinaryFailure?(ordinary ?? .refused(reason))
            return settings.publication == nil ? .cancelled(why) : .publicationFailed(reason)
        }
        // Then probe every lease (the ordering rule). Snapshot assistants.
        let dirs = settings.solo ? [] : memberDirectories(settings.registryPaths, defaultDirectory: paths.root.deletingLastPathComponent().appendingPathComponent("members", isDirectory: true))
        var participants: [UpgradeBarrier.Participant] = []
        for d in dirs {
            for e in MemberLeases.list(d.directory) where e.probe != .dead {
                if e.probe == .unknown { return cancel("a Briglia process of ‘\(displayName(d.profile, settings.registryPaths))’ cannot be identified", .trust) }
                if e.isAssistant, let side = e.sidecar {
                    participants.append(.init(profile: d.profile, generation: d.generation, lease: e.uuid,
                                              incarnation: side.incarnation, coordinator: e.uuid == own?.uuid))
                }
            }
        }
        barrier.participants = participants
        do { try UpgradeBarrier.writeBarrier(barrier, paths) } catch { return cancel("cannot record the update: \(error)", .unwritable) }

        // 4–5. Wait for every participant to park and every session to end.
        let deadline = Date().addingTimeInterval(settings.waitSeconds)
        var toldWaiting = false
        let started = Date()
        while true {
            var busy: [String] = []
            for d in dirs {
                for e in MemberLeases.list(d.directory) where e.probe != .dead {
                    if e.probe == .unknown { return cancel("a Briglia process of ‘\(displayName(d.profile, settings.registryPaths))’ cannot be identified", .trust) }
                    if e.uuid == own?.uuid, !e.isAssistant { continue }      // a session coordinator
                    if e.isAssistant {
                        if !participants.contains(where: { $0.lease == e.uuid }) {
                            if settings.publication != nil { return cancel("An assistant is starting.") }
                            // A late starter: it parks at startup and acks;
                            // add it to the snapshot before publication.
                            if let ack = UpgradeBarrier.readAck(e.uuid, paths), ack.barrierId == barrier.id, ack.state == .parked,
                               let side = e.sidecar {
                                participants.append(.init(profile: d.profile, generation: d.generation, lease: e.uuid,
                                                          incarnation: side.incarnation, coordinator: false))
                                barrier.participants = participants
                                try? UpgradeBarrier.writeBarrier(barrier, paths)
                            } else {
                                busy.append("‘\(displayName(d.profile, settings.registryPaths))’ is starting")
                            }
                        }
                    } else {
                        busy.append("‘\(displayName(d.profile, settings.registryPaths))’ has \(e.sidecar?.sessionKind ?? "a window") open")
                    }
                }
            }
            for p in participants {
                let dir = dirs.first { $0.profile == p.profile }?.directory
                let lease = dir?.appendingPathComponent("\(p.lease).lock")
                if lease.map({ ProfileFileLock.probe($0) }) != .live {
                    return cancel("‘\(displayName(p.profile, settings.registryPaths))’ stopped during the update")
                }
                let ack = UpgradeBarrier.readAck(p.lease, paths)
                if ack?.barrierId == barrier.id, ack?.incarnation == p.incarnation, ack?.state == .parked { continue }
                let reason = (ack?.barrierId == barrier.id ? ack?.reason : nil) ?? "a job to finish"
                busy.append("‘\(displayName(p.profile, settings.registryPaths))’ (\(reason))")
            }
            settings.onWaiting(busy)
            // Checked before readiness is accepted (S3-6).
            if settings.cancelRequested() {
                return cancel("cancelled by the user before anything was installed", ordinary: .cancelled)
            }
            if let publication = settings.publication, !publication.mayContinue { return cancel("busy_return") }
            if busy.isEmpty { break }
            if Date() >= deadline {
                return cancel("waited \(Int(settings.waitSeconds / 60)) minutes; still busy: \(busy.joined(separator: ", ")). Nothing was changed.")
            }
            if !toldWaiting, Date().timeIntervalSince(started) > 5 {
                toldWaiting = true
                settings.progress("Waiting for \(busy.joined(separator: ", "))… / In attesa di \(busy.joined(separator: ", "))…")
            }
            try? await Task.sleep(nanoseconds: UInt64(settings.poll * 1_000_000_000))
        }

        guard await settings.ready() else { return cancel("busy_return") }
        let exclusive: SoloPublication.Exclusive?
        do { exclusive = settings.solo ? try SoloPublication.Exclusive.acquire() : nil }
        catch let reason as Reason { return cancel(reason.rawValue, reason) }
        catch { return cancel("Cannot lock the installation.", .unwritable) }
        defer { withExtendedLifetime(exclusive) {} }
        if settings.solo && CoordinationMode.active { return cancel("busy_return") }
        // 6. Pre-publication checks with everyone parked.
        let lateUnleased = settings.unleased()
        if !lateUnleased.isEmpty { return cancel(UnleasedInstances.describe(lateUnleased), instanceFailure(lateUnleased)) }
        for root in settings.checkpointRoots() {
            do { try TurnCheckpointStore.refuseReplacementWithUnfinishedEnvelope(dataRoot: root) } catch {
                return cancel("\(error)", .recovery)
            }
        }
        // The trust floor (an unreadable one is not known: nothing is
        // installed against it), what is installed, and a requested cancel
        // (S3-6; a phone's authority ending counts): checked now, and again
        // once the shared placement lock is held, since another installer may
        // place a pair, or a cancel arrive, while the swap waits for it.
        func checkCandidate() -> String? {
            let floor = settings.trustFloor()
            if let why = floor.unreadableReason { return UpgradeService.unreadableTrustMessage(why) }
            return trustRefusal(candidate: staged.sequence, floor: floor.sequence,
                                installed: settings.installedSequence(settings.executable))
        }
        var boundaryReason: Reason?
        var cancelledAtPlacement = false
        func publicationRefusal() -> String? {
            if let refusal = checkCandidate() { return settings.publication == nil ? refusal : "trust_refused" }
            guard lock.verifyName(), exclusive?.verifyName() != false else { return "trust_refused" }
            if let publication = settings.publication {
                boundaryReason = publication.decide(installed: settings.installedSequence(settings.executable), solo: settings.solo)
                return boundaryReason?.rawValue
            }
            cancelledAtPlacement = !settings.beginPublication()
            return cancelledAtPlacement ? "cancelled by the user before anything was installed" : nil
        }
        if let refusal = checkCandidate() { return cancel(settings.publication == nil ? refusal : "trust_refused", .trust) }
        if settings.cancelRequested() { return cancel("cancelled by the user before anything was installed", ordinary: .cancelled) }
        // 7–8. Journal, swap, verify, commit.
        do {
            let journal = try UpgradeJournal.swap(staged, barrierId: barrier.id, executable: settings.executable, paths: paths,
                                                  expected: settings.publication?.evidence,
                                                  afterJournal: { try settings.publication?.installing() },
                                                  underLock: publicationRefusal)
            try UpgradeJournal.commit(journal, barrier: &barrier, paths: paths)
        } catch let notMoved as UpgradeJournal.NothingMoved {
            return cancel(notMoved.description, boundaryReason ?? notMoved.reason,
                          ordinary: cancelledAtPlacement ? .cancelled : nil)
        } catch {
            // The same table recovery uses (rollback or stuck).
            let current = UpgradeBarrier.current(paths) ?? barrier
            switch UpgradeJournal.recover(current, allowStuck: true, paths: paths) {
            case .cancelled(let why):
                barrier = UpgradeBarrier.current(paths) ?? barrier
                _ = cancel("\(error); \(why)", .unwritable, ordinary: barrier.rolledBack == nil || barrier.untouched == true ? nil : .rolledBack)
                return .cancelled("install failed (\(error)); the previous version is still installed")
            case .committed: barrier = UpgradeBarrier.current(paths) ?? barrier
            case .stuck(let why), .malformed(let why): return .stuck(why)
            case .nothing, .closedCleanup: return .stuck("unexpected state after a failed install: \(error)")
            }
        }
        try? settings.publication?.placed()
        settings.progress("✔ Installed \(staged.version).")
        // 9. Assistants restart (the initiating one through afterCommit).
        await afterCommit(barrier)
        // 10. A session coordinator closes the barrier itself (R5-1).
        let closeDeadline = Date().addingTimeInterval(max(settings.waitSeconds, 60))
        while Date() < closeDeadline {
            let closing = closeAttempt(settings, holdingLock: true)
            if closing == .closed { break }
            if closing == .pairMismatch {
                try? own?.update { $0.coordinator = false }
                MemberEntry.isCoordinator = false
                return .stuck(pairMismatchReason + "; run `briglia upgrade --recover`")
            }
            try? await Task.sleep(nanoseconds: UInt64(settings.poll * 1_000_000_000))
        }
        try? own?.update { $0.coordinator = false }
        MemberEntry.isCoordinator = false
        return .committed(version: staged.version, barrierId: barrier.id)
    }

    // MARK: Closure (§6.3 step 10)

    /// Computed from disk only. With `holdingLock: false` the caller tries
    /// `upgrade.lock` non-blocking first (assistants' monitor and startup).
    @discardableResult
    static func closeIfPossible(_ settings: Settings, holdingLock: Bool = true) -> Bool {
        closeAttempt(settings, holdingLock: holdingLock) == .closed
    }

    enum CloseResult: Equatable {
        case closed
        /// Not committed, lock busy, or participants still restarting.
        case waiting
        /// Codex stage-2 F3: the installed pair is not the committed one. The
        /// barrier was marked `stuck`; journal and backups are kept.
        case pairMismatch
    }

    static let pairMismatchReason = "the installed files do not match the committed update"

    /// Closure validates the committed pair FIRST (Codex stage-2 F3): every
    /// caller (startup recovery, the assistants' monitor, the coordinator,
    /// `upgrade --recover`) goes through here, so recovery material is never
    /// discarded for a pair that is not the committed one.
    static func closeAttempt(_ settings: Settings, holdingLock: Bool = true) -> CloseResult {
        var held: ProfileFileLock?
        if !holdingLock {
            guard case .acquired(let l) = UpgradeFiles.take(settings.paths.lock) else { return .waiting }
            held = l
        }
        defer { held?.release() }
        guard var barrier = UpgradeBarrier.current(settings.paths), barrier.state == .committed else { return .waiting }
        // An unrelated hosted launch cannot diagnose a bad installation
        // merely because its launcher selected a different executable.
        if HostContext.isHosted, let path = barrier.executable, path != UpgradeService.executableURL.path {
            return .waiting
        }
        guard UpgradeBarrier.committedPairOnDisk(barrier, paths: settings.paths) else {
            barrier.state = .stuck
            barrier.reason = pairMismatchReason
            _ = try? UpgradeBarrier.writeBarrier(barrier, settings.paths)
            return .pairMismatch
        }
        let dirs = memberDirectories(settings.registryPaths, defaultDirectory: settings.paths.root.deletingLastPathComponent().appendingPathComponent("members", isDirectory: true))
        var notRestarted: [String] = []
        for p in barrier.participants ?? [] {
            if let ack = UpgradeBarrier.readAck(p.lease, settings.paths), ack.barrierId == barrier.id, ack.state == .restarted,
               (ack.releaseSequence ?? 0) >= barrier.targetSequence { continue }
            let dir = dirs.first { $0.profile == p.profile }?.directory
            guard let dir, ProfileFileLock.probe(dir.appendingPathComponent("\(p.lease).lock")) == .dead else { return .waiting }
            // Dead: closable only when no assistant of that profile still runs an older image.
            let stale = MemberLeases.users(dir, assistantsOnly: true).contains { ($0.sidecar?.releaseSequence ?? 0) < barrier.targetSequence }
            if stale { return .waiting }
            // Gone without a `restarted` ack: recorded, never silent (it may
            // also be mid-exec; the surfaces wait a grace period and re-check
            // that the profile is really not running).
            if !notRestarted.contains(p.profile) { notRestarted.append(p.profile) }
        }
        barrier.state = .closed
        if !notRestarted.isEmpty {
            barrier.notRestarted = notRestarted.sorted()
            barrier.closedAt = Date()
            print("[upgrade] closed the update to \(barrier.targetVersion); not restarted: \(barrier.notRestarted!.joined(separator: ", "))")
        }
        guard (try? UpgradeBarrier.writeBarrier(barrier, settings.paths)) != nil else { return .waiting }
        UpgradeJournal.killPoint("closing")
        UpgradeJournal.cleanup(settings.paths)
        UpgradeJournal.killPoint("closed")
        UpgradeBarrier.clearAcks(settings.paths)
        return .closed
    }

    /// The committed pair failed validation (now `stuck`): run the stuck row
    /// of the recovery table once — re-verify against the journal (finish
    /// the commit) or restore the previous version from the kept backups.
    static func recoverMismatch(_ settings: Settings) -> (ok: Bool, text: String) {
        guard let stuck = UpgradeBarrier.current(settings.paths), stuck.state == .stuck else {
            return (false, "✖ " + pairMismatchReason + "; run `briglia upgrade --recover` again")
        }
        switch UpgradeJournal.recover(stuck, allowStuck: true, paths: settings.paths) {
        case .committed(let t):
            return closeAttempt(settings) == .pairMismatch
                ? (false, "✖ " + pairMismatchReason + "; reinstall Briglia with the installer, then run `briglia upgrade --recover`")
                : (true, "✔ " + t)
        case .cancelled(let t): return (true, "✔ " + pairMismatchReason + "; " + t)
        case .nothing(let t): return (true, t)
        case .closedCleanup: return (true, "✔ The previous update was already finished; leftovers removed.")
        case .stuck(let t), .malformed(let t): return (false, "✖ " + pairMismatchReason + "; " + t)
        }
    }

    // MARK: Recovery command (§6.5)

    /// `briglia upgrade --recover`: holds `upgrade.lock` (taken before any
    /// session check), validates the records and runs the table, including
    /// a stuck barrier. Returns the text for the user and a success flag.
    static func recoverCommand(_ settings: Settings = Settings()) -> (ok: Bool, text: String) {
        let lock: ProfileFileLock
        switch acquire(settings.paths, waitSeconds: 2) {
        case .success(let l): lock = l
        case .failure(let why): return (false, why.description)
        }
        defer { lock.release() }
        let now = Int(Date().timeIntervalSince1970)
        if settings.paths.root.path == UpgradeBarrier.Paths.live.root.path,
           UpgradeBarrier.current(settings.paths)?.intentID != nil || UpgradeIntentStore.live.read(now: now).value?.active?.decided == true {
            do {
                try reconcileDecision(settings, now: now, running: nil, allowStuck: true)
            } catch { return (false, UpgradeBarrier.stuckMessage) }
        }
        guard let barrier = UpgradeBarrier.current(settings.paths) else {
            guard case .absent = UpgradeBarrier.journal(settings.paths) else { return (false, UpgradeJournal.evidenceConflict) }
            return (true, "No update is in progress; nothing to recover.")
        }
        if barrier.id == "malformed" {
            return (false, "The update record is damaged (\(barrier.reason ?? "?")); nothing was changed. Files: \(settings.paths.barrier.path), \(settings.paths.journal.path)")
        }
        switch UpgradeJournal.recover(barrier, allowStuck: true, paths: settings.paths) {
        case .nothing(let t):
            switch closeAttempt(settings) {
            case .closed: return (true, "✔ The update was already finished; closed it.")
            case .pairMismatch: return recoverMismatch(settings)
            case .waiting: return (true, t)
            }
        case .cancelled(let t): return (true, "✔ " + t)
        case .committed(let t):
            if closeAttempt(settings) == .pairMismatch { return recoverMismatch(settings) }
            return (true, "✔ " + t)
        case .closedCleanup: return (true, "✔ The previous update was already finished; leftovers removed.")
        case .stuck(let t): return (false, "✖ " + t)
        case .malformed(let t): return (false, "✖ " + t)
        }
    }
}
