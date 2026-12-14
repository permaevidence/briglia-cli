import Foundation

extension UpgradeCoordinator {
    /// Caller owns upgrade.lock. Never replace a decision's barrier with
    /// another one, even if the previous coordinator died before journaling.
    static func reconcileDecision(_ settings: Settings, now: Int, running: UpgradeBarrier.ReleaseIdentity?,
                                  allowStuck: Bool = false) throws {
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
        func reconcile() -> String {
            guard let evidence, evidence.executable == exe.path,
                  let selected = intent.selection.cli, selected == evidence.target, evidence.target.valid,
                  UpgradeGeneration.hex(evidence.pair.binarySHA256, length: 64),
                  UpgradeGeneration.hex(evidence.pair.bundleHash, length: 64),
                  var barrier = UpgradeBarrier.current(paths), barrier.id == intent.barrierID,
                  UUID(uuidString: barrier.id) != nil, barrier.intentID == intent.id,
                  barrier.targetSequence == evidence.target.sequence, barrier.targetVersion == evidence.target.version,
                  barrier.executable == evidence.executable else { return "unknown_outcome" }
            let phase: UpgradeBarrier.Phase?
            switch UpgradeBarrier.journal(paths) {
            case .malformed: return "unknown_outcome"
            case .value(let j):
                guard UpgradeJournal.valid(j, for: barrier), j.new == evidence.pair,
                      j.old == intent.previousPair else { return "unknown_outcome" }
                phase = j.phase
            case .absent: phase = nil
            }
            if phase == nil, barrier.state == .open, intent.steps.first?.state == .installing {
                return "unknown_outcome"
            }
            if barrier.state == .open || (barrier.state == .stuck && allowStuck) {
                switch UpgradeJournal.recover(barrier, allowStuck: allowStuck, paths: paths) {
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
                return "rollback"
            }
            guard pair == evidence.pair, barrier.state != .stuck,
                  barrier.committedBinarySHA256 == pair.binarySHA256 ||
                    (intent.steps.first?.state == .restartPending && phase == nil && barrier.state == .cancelled),
                  phase == nil || phase == .verified || phase == .committed else { return "unknown_outcome" }
            guard let running else { return "restart_pending" }
            return running.sequence == selected.sequence && running.version == selected.version ? "done" : "unknown_outcome"
        }

        let result = reconcile()
        if result == "unknown_outcome", var barrier = UpgradeBarrier.current(paths),
           barrier.intentID == intent.id, barrier.state == .open {
            barrier.state = .stuck
            barrier.reason = UpgradeJournal.evidenceConflict
            try UpgradeBarrier.writeBarrier(barrier, paths)
        }
        try store.transaction(now: now) { files, view in
            guard var record = view.active, record.id == intent.id, record.generation == intent.generation,
                  record.barrierID == intent.barrierID, record.decided else { throw UpgradeRefusal.stale }
            switch result {
            case "done": record.finish(.done, code: result, now: now)
            case "restart_pending": record.steps[0].state = .restartPending
            case "rollback":
                record.stopped("stuck_recovery", now: now, rollback: true)
                _ = record.authorize(now: now)
            default: record.finish(.failed, code: "unknown_outcome", now: now)
            }
            try files.save(record)
        }
    }

    /// Check only after acquiring the coordinator lease, including on the
    /// standalone path. An unreadable intent cannot be treated as absence.
    static func ordinaryAdmission(now: Int) throws -> Bool {
        switch UpgradeIntentStore.live.read(now: now) {
        case .absent: return true
        case .value(let view): return view.active == nil
        case .busy: throw UpgradeRefusal.busy
        case .notKnown: throw UpgradeRefusal.unreadable
        }
    }
}

extension MemberEntry {
    /// A solo session has no monitor to recover a dead coordinator. Shared
    /// admission excludes the deciding→placed interval. Recheck the running
    /// image after recovery, before opening any bundle resource.
    static func recoverBeforeEntry(role: Role) {
        let solo = !CoordinationMode.active
        let paths = UpgradeBarrier.Paths.live
        let now = Int(Date().timeIntervalSince1970)
        let running = UpgradeBarrier.ReleaseIdentity(version: adaCLIVersion, sequence: ReleaseSequence.compiled)
        let barrier = UpgradeBarrier.current()
        let decision = UpgradeIntentStore.live.read(now: now).value?.active?.decided == true
        let orphaned: Bool
        if solo, barrier == nil, case .absent = UpgradeBarrier.journal(paths) { orphaned = false }
        else { orphaned = solo && barrier == nil }
        if decision || orphaned || (solo && barrier?.isActive == true) {
            if case .success(let lock) = UpgradeCoordinator.acquire() {
                defer { lock.release() }
                let settings = UpgradeCoordinator.Settings()
                if decision || barrier?.intentID != nil {
                    do { try UpgradeCoordinator.reconcileDecision(settings, now: now, running: running) }
                    catch { if barrier?.isActive == true { fail(UpgradeBarrier.stuckMessage, code: 75) } }
                }
                if solo, let refusal = UpgradeCoordinator.settlePrevious(settings) { fail(refusal, code: 75) }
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
        let lock = try acquire().get()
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
        let merged = try ReleaseTrustStore.store(sequence, domain: ReleasePolicy.effective.trustDomain)
        guard merged == sequence else { throw UpgradeJournal.Failure("The replacement is below the trust floor.") }
        let record = UpgradeBarrier.Installed(version: version, sequence: sequence, executable: exe.path,
                                               binarySHA256: verified.binarySHA256, bundleHash: verified.bundleHash)
        try UpgradeBarrier.writeFile(record, to: paths.installed)
        if var barrier = prior {
            barrier.state = .closed
            barrier.rolledBack = nil
            barrier.reason = "independent installer repair"
            barrier.committedBinarySHA256 = verified.binarySHA256
            try UpgradeBarrier.writeBarrier(barrier, paths)
        }
        try UpgradeFiles.remove(paths.journal)
        try reconcileDecision(settings, now: clock(), running: identity)
    }
}
