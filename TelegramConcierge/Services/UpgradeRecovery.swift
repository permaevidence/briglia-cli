import Foundation

extension UpgradeCoordinator {
    /// Caller owns upgrade.lock. Never replace a decision's barrier with
    /// another one, even if the previous coordinator died before journaling.
    static func reconcileDecision(_ settings: Settings, now: Int, running: UpgradeBarrier.ReleaseIdentity?,
                                  allowStuck: Bool = false, acceptingReplacement: Bool = false) throws {
        // Committed participants need only the barrier and installed pair
        // for restart. Intent storage is owned by the default assistant.
        if AssistantProfile.isExtra, UpgradeBarrier.current(settings.paths)?.state == .committed { return }
        let store = UpgradeIntentStore.live
        let snapshot: UpgradeIntentStore.Snapshot
        switch store.read(now: now) {
        case .absent: return
        case .value(let view): snapshot = view
        case .busy: throw UpgradeRefusal.busy
        case .notKnown: throw UpgradeRefusal.unreadable
        }
        guard let intent = snapshot.active, intent.decided else { return }
        let paths = settings.paths
        let exe = settings.executable
        let bundle = exe.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)
        let evidence = intent.evidence
        // An unrelated image cannot testify about the adopted installation.
        // Leave both the decision and its recovery material to that install.
        if let owner = UpgradeBarrier.current(paths)?.executable ?? evidence?.executable,
           owner != exe.path { throw UpgradeRefusal.stale }
        func reconcile() throws -> String {
            guard let evidence, evidence.executable == exe.path,
                  let selected = intent.selection.cli, selected == evidence.target, evidence.target.valid,
                  UpgradeGeneration.hex(evidence.pair.binarySHA256, length: 64),
                  UpgradeGeneration.hex(evidence.pair.bundleHash, length: 64),
                  var barrier = UpgradeBarrier.current(paths), barrier.id == intent.barrierID,
                  UUID(uuidString: barrier.id) != nil, barrier.intentID == intent.id,
                  barrier.targetSequence == evidence.target.sequence, barrier.targetVersion == evidence.target.version,
                  barrier.executable == evidence.executable, barrier.reason != UpgradeJournal.evidenceConflict else { return "unknown_outcome" }
            if !acceptingReplacement, barrier.state == .closed, barrier.reason == UpgradeJournal.repairReason {
                let receipt = try UpgradeJournal.finishRepair(barrier, paths)
                guard receipt.binarySHA256 == evidence.pair.binarySHA256, receipt.bundleHash == evidence.pair.bundleHash,
                      receipt.sequence == selected.sequence, receipt.version == selected.version else { return "unknown_outcome" }
                // A live participant may still be running the old image.
                return running?.sequence == selected.sequence && running?.version == selected.version ? "done" : "restart_pending"
            }
            let phase: UpgradeBarrier.Phase?
            switch UpgradeBarrier.journal(paths) {
            case .malformed: return "unknown_outcome"
            case .value(let j):
                guard UpgradeJournal.valid(j, for: barrier), j.new == evidence.pair,
                      j.old == intent.previousPair else { return "unknown_outcome" }
                if acceptingReplacement { return "awaiting_repair" }
                // A second interruption can leave only the bundle backup.
                // Keep a matching reinstall pending for signed acceptance,
                // even if its executable has the same bytes as the old one.
                if (barrier.state == .open || barrier.state == .stuck),
                   !FileManager.default.fileExists(atPath: j.backupBinary),
                   FileManager.default.fileExists(atPath: j.backupBundle) {
                    guard let placement = try? UpgradeService.placementLock(in: exe.deletingLastPathComponent(), timeout: 0)
                    else { throw UpgradeRefusal.busy }
                    defer { placement.release() }
                    if !UpgradeJournal.originalInPlace(j), UpgradeJournal.verifyPair(j, expect: j.new) {
                        barrier.state = .stuck
                        barrier.reason = UpgradeBarrier.repairMessage
                        try UpgradeBarrier.writeBarrier(barrier, paths)
                        return "awaiting_repair"
                    }
                }
                // After binary-aside an installer can supply the exact target
                // while BOTH the original staged file and backup survive.
                // Keep the decision pending for explicit signed acceptance.
                if (barrier.state == .open || barrier.state == .stuck), j.phase == .moving,
                   ["binary-aside", "bundle-aside", "binary-in"].contains(j.nextStep ?? ""),
                   FileManager.default.fileExists(atPath: j.stagedBinary),
                   FileManager.default.fileExists(atPath: j.backupBinary) {
                    // A daemon may have started while the installer still
                    // holds placement and has yet to put the bundle back.
                    guard let placement = try? UpgradeService.placementLock(in: exe.deletingLastPathComponent(), timeout: 0)
                    else { throw UpgradeRefusal.busy }
                    defer { placement.release() }
                    if UpgradeJournal.verifyPair(j, expect: j.new),
                       UpgradeBarrier.sha256(file: URL(fileURLWithPath: j.backupBinary)) == j.old.binarySHA256,
                       UpgradeBarrier.identity(binary: URL(fileURLWithPath: j.stagedBinary),
                                               bundle: URL(fileURLWithPath: j.stagedBundle)) == j.new {
                        barrier.state = .stuck
                        barrier.reason = UpgradeBarrier.repairMessage
                        try UpgradeBarrier.writeBarrier(barrier, paths)
                        return "awaiting_repair"
                    }
                }
                phase = j.phase
            case .absent: phase = nil
            }
            if phase == nil, barrier.state == .open || barrier.state == .stuck, intent.steps.first?.state == .installing {
                return "unknown_outcome"
            }
            // Signed acceptance owns placement. Preserve evidence until
            // the verified pair is recorded, without running a rollback.
            if acceptingReplacement { return "awaiting_repair" }
            if barrier.state == .open || (barrier.state == .stuck && allowStuck) {
                switch UpgradeJournal.recover(barrier, allowStuck: allowStuck, paths: paths) {
                case .stuck where intent.previousPair != nil && UpgradeBarrier.current(paths)?.rolledBack == intent.previousPair:
                    throw UpgradeRefusal.unreadable
                case .malformed, .stuck: return "unknown_outcome"
                default: break
                }
                guard let after = UpgradeBarrier.current(paths), after.id == barrier.id else { return "unknown_outcome" }
                barrier = after
            }
            guard let pair = UpgradeBarrier.identity(binary: exe, bundle: bundle) else { return "unknown_outcome" }
            if barrier.state == .cancelled, intent.steps.first?.state != .restartPending,
               pair == intent.previousPair, barrier.committedBinarySHA256 == nil,
               barrier.rolledBack == pair || (phase == nil && intent.steps.first?.state == .deciding) {
                guard UpgradeCoordinator.settlePrevious(settings) == nil else { throw UpgradeRefusal.unreadable }
                return barrier.rolledBack == pair && barrier.untouched != true ? "rollback" : "unplaced"
            }
            guard pair == evidence.pair, barrier.state != .stuck,
                  barrier.committedBinarySHA256 == pair.binarySHA256 ||
                    (intent.steps.first?.state == .restartPending && phase == nil && barrier.state == .cancelled),
                  phase == nil || phase == .verified || phase == .committed else { return "unknown_outcome" }
            guard let running else { return "restart_pending" }
            return running.sequence == selected.sequence && running.version == selected.version ? "done" : "unknown_outcome"
        }

        let result = try reconcile()
        if result == "awaiting_repair" { return }
        if result == "unknown_outcome", var barrier = UpgradeBarrier.current(paths),
           barrier.intentID == intent.id, barrier.state == .open {
            barrier.state = .stuck
            barrier.reason = UpgradeJournal.evidenceConflict
            try UpgradeBarrier.writeBarrier(barrier, paths)
        }
        // Participants recover the pair under upgrade.lock. Only the
        // default assistant writes the intent, on its next entry if absent.
        guard AssistantProfile.isDefault else { return }
        try store.transaction(now: now) { files, view in
            guard var record = view.active, record.id == intent.id, record.generation == intent.generation,
                  record.barrierID == intent.barrierID, record.decided else { throw UpgradeRefusal.stale }
            switch result {
            case "done": record.finish(.done, code: result, now: now)
            case "restart_pending": record.steps[0].state = .restartPending
            case "unplaced" where record.automatic == true:
                record.barrierID = nil
                record.previousPair = nil
                record.notStarted(now)
            case "rollback", "unplaced":
                record.stopped("stuck_recovery", now: now, rollback: true)
                _ = record.authorize(now: now)
            default: record.finish(.failed, code: "unknown_outcome", now: now)
            }
            try files.save(record)
        }
    }

    /// Check only after acquiring the coordinator lease, including on the
    /// standalone path. An unreadable intent cannot be treated as absence.
    static func ordinaryAdmission(now: Int, capture: (UpgradeGeneration) -> Void = { _ in }) throws -> Bool {
        switch UpgradeIntentStore.live.read(now: now) {
        case .absent: return true
        case .value(let view):
            capture(view.epoch)
            return view.active == nil
        case .busy: throw UpgradeRefusal.busy
        case .notKnown: throw UpgradeRefusal.unreadable
        }
    }

    /// The lock and the admission of an update just asked for, as one step
    /// to be tried again while either is busy: between two tries it holds
    /// nothing. Nil when an update already runs.
    static func ordinaryStart(now: Int, capture: (UpgradeGeneration) -> Void = { _ in }) throws -> ProfileFileLock? {
        let lock = try acquire().get()
        var admitted = false
        defer { if !admitted { lock.release() } }
        admitted = try ordinaryAdmission(now: now, capture: capture)
        return admitted ? lock : nil
    }
}

extension MemberEntry {
    /// A solo session has no monitor to recover a dead coordinator. Shared
    /// admission excludes the deciding→placed interval. Recheck the running
    /// image after recovery, before opening any bundle resource.
    static func recoverBeforeEntry(role: Role, settings: UpgradeCoordinator.Settings = .init()) {
        let solo = !CoordinationMode.active
        let paths = UpgradeBarrier.Paths.live
        let now = Int(Date().timeIntervalSince1970)
        let running = UpgradeBarrier.ReleaseIdentity(version: adaCLIVersion, sequence: ReleaseSequence.compiled)
        let barrier = UpgradeBarrier.current()
        let decision = UpgradeIntentStore.live.read(now: now).value?.active?.decided == true
        let orphaned: Bool
        if solo, barrier == nil, case .absent = UpgradeBarrier.journal(paths) { orphaned = false }
        else { orphaned = solo && barrier == nil }
        let interruptedRepair: Bool
        if barrier?.state == .closed, barrier?.reason == UpgradeJournal.repairReason,
           barrier?.executable == settings.executable.path {
            if case .absent = UpgradeBarrier.journal(paths) { interruptedRepair = false }
            else { interruptedRepair = true }
        } else { interruptedRepair = false }
        if decision || interruptedRepair || orphaned || (solo && barrier?.isActive == true) {
            if case .success(let lock) = UpgradeCoordinator.acquire() {
                defer { lock.release() }
                if decision || barrier?.intentID != nil {
                    do { try UpgradeCoordinator.reconcileDecision(settings, now: now, running: running) }
                    catch { if barrier?.isActive == true { fail(UpgradeBarrier.stuckMessage, code: 75) } }
                }
                if solo || interruptedRepair, let refusal = UpgradeCoordinator.settlePrevious(settings) { fail(refusal, code: 75) }
            } else if solo, barrier?.isActive == true || orphaned {
                fail(UpgradeBarrier.updatingMessage, code: 75)
            }
        }
        if let restored = UpgradeBarrier.current(paths), restored.rolledBack != nil,
           restored.executable == UpgradeService.executableURL.path, role == .assistant(kind: "daemon"),
           let identity = UpgradeBarrier.releaseIdentity(of: UpgradeService.executableURL),
           identity.sequence != running.sequence || identity.version != running.version {
            fail("Restart the daemon with the restored Briglia release.", code: 75)
        }
        if solo || UpgradeBarrier.current(paths)?.rolledBack != nil {
            UpgradeBarrier.reexecIfOlder(paths, runningSequence: running.sequence)
        }
    }
}

extension UpgradeCoordinator {
    /// Explicit repair after reinstall. Never use a journal as the source
    /// of the replacement's identity or of a path to remove in this mode.
    static func acceptReinstall() async throws {
        let lock = try acquire(waitSeconds: 2).get()
        defer { lock.release() }
        let manifest = try await UpgradeService.fetchVerifiedManifest()
        guard let platform = UpgradeService.platformKey, let artifact = manifest.platforms[platform],
              UpgradeService.hostRefusal(manifest) == nil,
              manifest.version == adaCLIVersion, manifest.sequence == adaCLIReleaseSequence else {
            throw UpgradeJournal.Failure("Reinstall the current signed Briglia release first.")
        }
        let update = UpgradeService.Update(version: manifest.version, sequence: manifest.sequence,
                                            url: artifact.url, sha256: artifact.sha256, size: artifact.size)
        let staged = try await UpgradeService.downloadAndStage(update) { print($0) }
        defer { if let tmp = staged.tempDirectory { try? FileManager.default.removeItem(at: tmp) } }
        guard let verified = UpgradeBarrier.identity(binary: staged.binary, bundle: staged.bundle),
              verified.bundleHash != "absent", lock.verifyName() else { throw UpgradeRefusal.unreadable }
        try acceptVerifiedReplacement(verified, settings: Settings(), version: manifest.version, sequence: manifest.sequence)
        print("Verified the reinstalled build and retired the interrupted update.")
    }

    static func acceptVerifiedReplacement(_ verified: UpgradeBarrier.Identity, settings: Settings,
                                          version: String, sequence: Int,
                                          clock: () -> Int = { Int(Date().timeIntervalSince1970) }) throws {
        let exe = settings.executable
        let paths = settings.paths
        let bundle = exe.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)
        guard let placement = try UpgradeService.placementLock(in: exe.deletingLastPathComponent()) else {
            throw UpgradeRefusal.busy
        }
        defer { placement.release() }
        guard UpgradeBarrier.identity(binary: exe, bundle: bundle) == verified,
              let identity = UpgradeBarrier.releaseIdentity(of: exe), identity.sequence == sequence, identity.version == version else {
            throw UpgradeJournal.Failure("The installed pair does not match the signed release or the interrupted installation.")
        }
        let prior = UpgradeBarrier.current(paths)
        guard prior?.executable == nil || prior?.executable == exe.path else { throw UpgradeRefusal.stale }
        if prior == nil, case .absent = UpgradeBarrier.journal(paths) {
            throw UpgradeJournal.Failure("No interrupted update was found.")
        }
        let now = clock()
        // Resolve conflicting evidence before retiring it. A matching gap
        // remains pending until the signed replacement is recorded below.
        if prior?.intentID != nil {
            guard AssistantProfile.isDefault else { throw UpgradeRefusal.revoked }
            try reconcileDecision(settings, now: now, running: nil, acceptingReplacement: true)
        }
        let merged = try ReleaseTrustStore.store(sequence, domain: ReleasePolicy.effective.trustDomain)
        guard merged == sequence else { throw UpgradeJournal.Failure("The replacement is below the trust floor.") }
        let record = UpgradeBarrier.Installed(version: version, sequence: sequence, executable: exe.path,
                                               binarySHA256: verified.binarySHA256, bundleHash: verified.bundleHash)
        try UpgradeBarrier.writeFile(record, to: paths.installed)
        // An orphan journal needs a receipt too. Its contents cannot
        // supply a trusted id, executable or target.
        var barrier = prior ?? UpgradeBarrier.Record(
            id: UUID().uuidString.lowercased(), state: .closed, targetVersion: version, targetSequence: sequence,
            openedAt: Date(), coordinator: .init(lease: "", pid: getpid(), processStartTime: ProcessIdentity.selfStartTime),
            participants: nil, committedBinarySHA256: nil, reason: nil)
        barrier.executable = exe.path
        barrier.state = .closed
        barrier.rolledBack = nil
        barrier.untouched = nil
        barrier.reason = UpgradeJournal.repairReason
        barrier.committedBinarySHA256 = verified.binarySHA256
        barrier.replacement = record
        barrier.replacementJournalSHA256 = try UpgradeJournal.repairJournalDigest(paths)
        try UpgradeBarrier.writeBarrier(barrier, paths)
        UpgradeJournal.killPoint("repair-closed")
        UpgradeBarrier.tookIn(sequence, paths)
        try UpgradeJournal.removeRepairJournal(paths)
        placement.release()
        try reconcileDecision(settings, now: now, running: identity)
    }
}
