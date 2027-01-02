import Foundation

extension ConversationManager {
    nonisolated static func upgradeWords(_ line: String) -> [String] {
        var words = line.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if let first = words.first { words[0] = String(first.prefix { $0 != "@" }) }
        return words
    }

    nonisolated static func pausedControl(_ line: String) -> Bool {
        let words = upgradeWords(line)
        return words == ["/status"] || words == ["/stop"] || words == ["/upgrade", "status"]
            || (words.prefix(2) == ["/upgrade", "cancel"] && words.count <= 3)
    }

    nonisolated static func upgradeExempt(_ line: String) -> Bool {
        let words = upgradeWords(line)
        return words == ["/status"] || words == ["/upgrade"] || words == ["/upgrade", "status"]
            || words.prefix(2) == ["/upgrade", "get"] || words.prefix(2) == ["/upgrade", "all"]
    }

    func scheduleUpgradeExecution(_ expected: UpgradeIntent) {
        guard ownsUpgradeWork, upgradeExecution == nil, upgradeRepairTask == nil else { return }
        upgradeExecution = upgradeShutdown.task { [weak self] in
            guard let self else { return }
            defer {
                self.upgradeExecution = nil
                self.resumeUpgradeIntent()
            }
            do { try await self.executeUpgrade(expected) }
            catch { /* lock contention or uncertain write: reread under the coordinator lease */ }
            guard !Task.isCancelled, self.ownsUpgradeWork else { return }
            if UpgradeIntentStore.live.read(now: self.upgradeClock()).value?.active?.id == expected.id {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func readyForUpgrade(_ generation: UInt64) async -> Bool {
        guard ownsUpgradeWork, !HostQuit.shared.accepted, !Task.isCancelled,
              UpgradeWork.shared.free == generation,
              await upgradeBusyReason(initiating: true, free: true) == nil else { return false }
        return UpgradeWork.shared.free == generation && ownsUpgradeWork && !Task.isCancelled && !HostQuit.shared.accepted
    }

    /// Before one that nobody asked for is taken, and before its app part is allowed: nobody has anything to do, the other
    /// assistants included, looked at now. What can't be read counts as work. No other request depends on it. The work
    /// generation of the look comes back, so that the decision can see whether anything has begun since.
    func everyoneIsFree(for type: String, _ object: [String: Any]) async -> UInt64? {
        switch type {
        case "upgrade_request" where object["automatic"] != nil: break
        case "upgrade_authorize":
            guard let active = UpgradeIntentStore.live.read(now: upgradeClock()).value?.active, active.automatic == true,
                  active.transactionID == nil else { return nil }
        default: return nil
        }
        guard let work = UpgradeWork.shared.free, await readyForUpgrade(work) else { return nil }
        #if os(macOS)
        if CoordinationMode.active, await !HostDisplayActivity.othersAreFree(self, at: work) { return nil }
        #endif
        return UpgradeWork.shared.free == work ? work : nil
    }

    func discardUpgradeStaging() {
        if let tmp = upgradeStaging?.1.tempDirectory { try? FileManager.default.removeItem(at: tmp) }
        upgradeStaging = nil
    }

    func executeUpgrade(_ expected: UpgradeIntent) async throws {
        guard expected.cliReady, ownsUpgradeWork, !ordinaryUpgradeRunning, !HostQuit.shared.accepted else { return }
        let store = UpgradeIntentStore.live
        func change(_ body: (inout UpgradeIntent, Int) -> Void) throws -> Bool {
            let at = upgradeClock()
            return try store.transaction(now: at) { files, view in
                guard var current = view.active, current.id == expected.id, current.generation == expected.generation,
                      current.cliReady, !current.pending, !current.decided else { return false }
                let previous = current.grants.map(\.steps)
                let valid = current.authorize(now: at)
                if valid {
                    body(&current, at)
                } else if current.active {
                    current.stopped("busy_return", now: at)
                }
                if !current.active || previous != current.grants.map(\.steps) || current.steps[0].state != view.active?.steps.first?.state
                    || current.retryAt != view.active?.retryAt {
                    try files.save(current)
                }
                return valid && current.active
            }
        }
        let lock: ProfileFileLock
        switch UpgradeCoordinator.acquire() {
        case .success(let held): lock = held
        case .failure(let failure):
            guard !expected.decided else { return }
            if failure.reason == .busy {
                // Another update holds the lock. One that nobody asked for doesn't wait for it past its time.
                if expected.automatic == true { _ = try change { _, _ in } }
                return
            }
            try UpgradeIntentStore.live.transaction(now: upgradeClock()) { files, view in
                guard var current = view.active, current.id == expected.id, current.cliReady, !current.decided else { return }
                current.stopped(failure.reason.rawValue, now: upgradeClock())
                try files.save(current)
            }
            return
        }
        defer { lock.release() }
        var settings = UpgradeCoordinator.Settings()
        if adaCLIVersion.hasSuffix("-dev"), let exe = upgradeExecutableForTesting { settings.executable = exe }
        let now = upgradeClock()
        if expected.decided {
            defer {
                if let current = UpgradeBarrier.current() {
                    if current.state == .stuck {
                        waitForUpgradeRepair(settings)
                    } else if current.state == .closed, current.id == expected.barrierID,
                              let replacement = current.replacement,
                              replacement.sequence != ReleaseSequence.compiled || replacement.version != adaCLIVersion {
                        waitForUpgradeRepair(settings)
                    }
                } else {
                    switch UpgradeBarrier.journal() {
                    case .absent: break
                    case .value, .malformed: waitForUpgradeRepair(settings)
                    }
                }
            }
            try UpgradeCoordinator.reconcileDecision(settings, now: now,
                running: .init(version: adaCLIVersion, sequence: ReleaseSequence.compiled))
            return
        }
        func end(_ code: String) throws {
            _ = try change { $0.stopped(code, now: $1) }
            if code != "busy_return" { discardUpgradeStaging() }
        }
        /// For one that nobody asked for: nothing was replaced, and it isn't tried again from here.
        func drop() throws {
            _ = try change { $0.notStarted($1) }
            discardUpgradeStaging()
        }
        if expected.steps.first?.state != .waiting {
            // Interrupted before the decision.
            if expected.automatic == true { try drop() } else { try end("busy_return") }
            return
        }
        guard try change({ _, _ in }), (expected.retryAt ?? 0) <= now else { return }
        let settled = await Task.detached { [settings] in UpgradeCoordinator.settlePrevious(settings) }.value
        guard ownsUpgradeWork, !Task.isCancelled else { return }
        if settled != nil {
            // Only a committed barrier can be waiting on restart acknowledgements.
            if UpgradeBarrier.current(settings.paths)?.state != .committed {
                waitForUpgradeRepair(settings)
                try end("stuck_recovery")
            }
            return
        }
        let solo = !CoordinationMode.active
        let permitted = { expected.automatic != true || HostUpdates.shared.permitted(expected.id) }
        guard solo || (MemberEntry.current?.held == true && upgradeMonitorTask?.isCancelled == false),
              !admissionPaused, permitted(), let work = UpgradeWork.shared.free, await readyForUpgrade(work) else { return }
        guard try change({ record, at in record.steps[0].state = .checking; record.updated = at }) else { return }
        UpgradeJournal.killPoint("checking")
        func checkpoint() async throws -> Bool {
            guard await readyForUpgrade(work), permitted(), solo != CoordinationMode.active else {
                if ownsUpgradeWork { try end("busy_return") }
                return false
            }
            return try change { _, _ in }
        }
        func failed(_ code: String) async throws {
            guard expected.automatic == true else {
                if try await checkpoint() { try end(code) }
                return
            }
            // The failure counts, also when somebody began to work, its time ran out or the Mac app went meanwhile, and
            // however long the store is busy: otherwise it would try again.
            while ownsUpgradeWork, !Task.isCancelled {
                let at = upgradeClock()
                do {
                    try store.transaction(now: at) { files, view in
                        guard var current = view.active, current.id == expected.id, current.generation == expected.generation,
                              current.automatic == true, !current.decided else { return }
                        current.stopped(code, now: at)
                        try files.save(current)
                    }
                    return discardUpgradeStaging()
                } catch UpgradeRefusal.busy { try await Task.sleep(nanoseconds: 250_000_000) }
            }
        }
        let manifest: ReleaseSigning.Manifest
        do {
            if adaCLIVersion.hasSuffix("-dev"), let fetch = Self.upgradeFetchForTesting { manifest = try await fetch() }
            else { manifest = try await UpgradeService.fetchVerifiedManifest() }
        } catch {
            try await failed(error is ReleaseVerifyError ? "manifest_invalid" : "offline")
            return
        }
        // What came back is judged first, whoever began to work meanwhile.
        if let reason = UpgradeService.hostRefusal(manifest) { try await failed(reason); return }
        let trust = ReleaseTrustStore.floor(at: ReleaseTrustStore.fileURL, for: ReleasePolicy.effective.trustDomain)
        guard trust.unreadableReason == nil else { try await failed("trust_refused"); return }
        let observation = UpgradeObservation.verified(manifest, now: upgradeClock(), floor: trust.sequence)
        tellNotices(observation)
        if let failure = observation.failure { try await failed(failure); return }
        guard !observation.noBuild, let platform = UpgradeService.platformKey else { try await failed("no_build"); return }
        guard let target = observation.selection.cli, expected.selection.cli == target,
              case .available(let update) = UpgradeService.decide(manifest: manifest, installedVersion: adaCLIVersion,
                ownSequence: adaCLIReleaseSequence, persistedSequence: trust.sequence, platform: platform)
        else { try await failed("superseded"); return }
        // Judged again with this answer's own clock: this computer's may have jumped ahead since the last look.
        if expected.automatic == true,
           observation.seen(since: [UpgradeObservation.current(store.read(now: upgradeClock()).value, now: upgradeClock())])
            .automaticAt.map({ $0 <= upgradeClock() }) != true { try drop(); return }
        guard try await checkpoint() else { return }
        guard FileManager.default.isWritableFile(atPath: settings.executable.deletingLastPathComponent().path)
        else { try end("unwritable"); return }
        let staged: StagedUpgrade
        let stagedPair: UpgradeBarrier.Identity
        if let cached = upgradeStaging, cached.0 == target {
            staged = cached.1
            stagedPair = cached.2
        } else {
            discardUpgradeStaging()
            let download = "⬇ Updating \(adaCLIVersion) → \(update.version)…"
            let pause = " every assistant on this computer pauses at a quiet moment first (up to 10 minutes). /status shows who is still busy; /upgrade cancel stops waiting."
            sendPhoneCLIProgress(solo ? download : download + pause, for: expected)
            do { (staged, stagedPair) = try await Self.stageCandidate(update) }
            catch {
                try await failed(error is UpgradeService.UpgradeError ? "manifest_invalid" : "offline")
                return
            }
            upgradeStaging = (target, staged, stagedPair)
        }
        guard try await checkpoint() else { return }
        if adaCLIVersion.hasSuffix("-dev") { await upgradeEventForTesting?("probe") }
        let accepted = await Task.detached { () -> UpgradeBarrier.Identity? in
            guard staged.sequence == target.sequence, staged.version == target.version,
                  UpgradeBarrier.identity(binary: staged.binary, bundle: staged.bundle) == stagedPair,
                  let identity = UpgradeBarrier.releaseIdentity(of: staged.binary),
                  identity.version == target.version, identity.sequence == target.sequence,
                  UpgradeJournal.probeInstalled(staged.binary, barrierId: ""),
                  let pair = UpgradeBarrier.identity(binary: staged.binary, bundle: staged.bundle),
                  pair == stagedPair, pair.bundleHash != "absent" else { return nil }
            return pair
        }.value
        guard let accepted else { try await failed("manifest_invalid"); return }
        guard try await checkpoint() else { return }
        let evidence = UpgradeIntent.Evidence(target: target, pair: accepted, executable: settings.executable.path)
        guard try change({ record, at in
            record.evidence = evidence
            record.steps[0].state = .accepted
            record.updated = at
        }) else { return }
        UpgradeJournal.killPoint("accepted")
        if adaCLIVersion.hasSuffix("-dev") { await upgradeEventForTesting?("accepted") }
        guard try await checkpoint() else { return }
        settings.solo = solo
        defer {
            upgradeWaitingFor = []
            if UpgradeBarrier.current()?.state == .stuck { waitForUpgradeRepair(settings) }
            else if solo || upgradeParkedFor != nil { upgradeParkedFor = nil; resumeAdmission() }
        }
        if solo {
            settings.unleased = { [] }
            pauseAdmission()
            await drainUpgradeIngress()
            guard try await checkpoint() else { return }
        }
        guard ownsUpgradeWork, !Task.isCancelled else { return }
        let cancellation = UpgradeCancelFlag()
        publicationCancellation = cancellation
        defer { publicationCancellation = nil }
        if adaCLIVersion.hasSuffix("-dev"), let scan = unleasedForTesting { settings.unleased = scan }
        let publication = IntentPublication(id: expected.id, generation: expected.generation, work: work,
                                             evidence: evidence, manifest: manifest, cancellation: cancellation, clock: upgradeClock)
        settings.publication = publication
        settings.ready = { @MainActor [weak self] in
            guard let self else { return false }
            if adaCLIVersion.hasSuffix("-dev") { await self.upgradeEventForTesting?("ready") }
            guard solo || (MemberEntry.current?.held == true && self.upgradeMonitorTask?.isCancelled == false) else { return false }
            return await self.readyForUpgrade(work) && permitted()
        }
        settings.onWaiting = { [weak self] names in
            Task { @MainActor in self?.upgradeWaitingFor = names }
        }
        settings.progress = { [weak self] line in
            Task { @MainActor in
                guard let self, self.ownsUpgradeWork, !HostQuit.shared.accepted,
                      let current = store.read(now: self.upgradeClock()).value?.active,
                      current.id == expected.id, current.generation == expected.generation,
                      !current.decided, current.cliReady else { return }
                let delivery = self.upgradeShutdown.begin()
                defer { self.upgradeShutdown.finish(delivery) }
                await self.sendUpgradeProgress(line, for: current, step: .cli)
            }
        }
        let outcome = await UpgradeCoordinator.run(staged: staged, settings: settings, holding: lock) { [self] barrier in
            await restartForIntent(barrier, committed: expected, solo: solo)
        }
        switch outcome {
        case .committed: break
        case .stuck:
            if store.read(now: upgradeClock()).value?.active?.decided == true {
                try UpgradeCoordinator.reconcileDecision(settings, now: upgradeClock(), running: nil)
            } else { try end("stuck_recovery") }
        case .publicationFailed(let reason):
            if store.read(now: upgradeClock()).value?.active?.decided == true {
                try UpgradeCoordinator.reconcileDecision(settings, now: upgradeClock(), running: nil)
            } else if reason == .recovery, expected.automatic == true {
                // Something earlier is still unfinished. Nothing of this one was put in place.
                try drop()
            } else if reason == .recovery {
                _ = try change { $0.stopped(reason.rawValue, now: $1, rollback: true) }
            } else { try end(reason.rawValue) }
        case .cancelled, .refused:
            // A failure after the decision always goes through recovery.
            if store.read(now: upgradeClock()).value?.active?.decided == true {
                try UpgradeCoordinator.reconcileDecision(settings, now: upgradeClock(), running: nil)
            } else { try end("unwritable") }
        }
    }

    /// Hash before handing the downloaded files back to the main actor.
    /// A busy return may keep this pair, including its original hashes.
    nonisolated private static func stageCandidate(_ update: UpgradeService.Update) async throws -> (StagedUpgrade, UpgradeBarrier.Identity) {
        let staged = try await UpgradeService.downloadAndStage(update) { _ in }
        guard let pair = UpgradeBarrier.identity(binary: staged.binary, bundle: staged.bundle), pair.bundleHash != "absent" else {
            if let tmp = staged.tempDirectory { try? FileManager.default.removeItem(at: tmp) }
            throw UpgradeService.UpgradeError(message: "The downloaded pair is unreadable.")
        }
        return (staged, pair)
    }

    // A solo manager has no monitor. An orphan journal has no barrier
    // for a monitor to watch either. Signed acceptance supplies a receipt
    // in both cases, even if it dies before retiring the journal.
    func waitForUpgradeRepair(_ settings: UpgradeCoordinator.Settings) {
        guard !upgradeWorkerClosing else { return }
        pauseAdmission()
        let blocked = UpgradeBarrier.current(settings.paths)
        if CoordinationMode.active, let blocked, blocked.isActive || upgradeParkedFor == blocked.id {
            upgradeParkedFor = blocked.id
            return
        }
        guard upgradeRepairTask == nil else { return }
        upgradeRepairTask = upgradeShutdown.task { [weak self] in
            defer { self?.upgradeRepairTask = nil }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.ownsUpgradeWork, !HostQuit.shared.accepted, !Task.isCancelled else { return }
                await self.observeUpgradeRepair(settings, blockedID: blocked?.id)
            }
        }
    }

    func observeUpgradeRepair(_ settings: UpgradeCoordinator.Settings, blockedID: String?, member: MemberLease? = nil) async {
        let paths = settings.paths
        guard let current = UpgradeBarrier.current(paths), !current.isActive,
              blockedID == current.id || (blockedID == nil && current.replacement != nil),
              current.executable == settings.executable.path || (member != nil && current.replacement != nil) else { return }
        // Paused polling skips its normal automatic retry.
        await flushParkedOutbound()
        guard await upgradeBusyReason(initiating: true) == nil,
              admissionPaused, !upgradeWorkerClosing, !HostQuit.shared.accepted, !Task.isCancelled,
              case .success(let lock) = UpgradeCoordinator.acquire(paths) else { return }
        defer { lock.release() }
        guard UpgradeBarrier.current(paths) == current else { return }
        var target = settings
        let different = current.executable != settings.executable.path
        if different {
            // Only our own parked member may follow a signed repair across
            // installations. A host owns its launch path, even if a repair
            // journal still awaits cleanup by the shared installation.
            guard CoordinationMode.active, let member, member === MemberEntry.current, member.held,
                  member.sidecar.role == "assistant", member.sidecar.profile == AssistantProfile.selectedName,
                  upgradeParkedFor != nil, current.state == .closed, current.reason == UpgradeJournal.repairReason,
                  let receipt = current.replacement, current.executable == receipt.executable,
                  receipt.binarySHA256 == current.committedBinarySHA256, receipt.bundleHash != "absent",
                  current.rolledBack == nil, case .value(let recorded) = UpgradeBarrier.readFile(paths.installed, as: UpgradeBarrier.Installed.self),
                  recorded == receipt else { return }
            if HostContext.isHosted {
                discardUpgradeStaging()
                saveConversation()
                await telegramService.persistOffsetNow()
                await settlePhoneLinkBeforeExec()
                TerminalSession.shutdownChildProcesses()
                let message = "Briglia was repaired in another installation. Select the repaired installation in the app and restart this assistant. / "
                    + "Briglia è stato riparato in un'altra installazione. Seleziona l'installazione riparata nell'app e riavvia questo assistente."
                FileHandle.standardError.write(Data(("✖ " + message + "\n").utf8))
                HostExitRecord.write(.startFailed, detail: message)
                exit(75)
            }
            target.executable = URL(fileURLWithPath: receipt.executable)
        }
        guard UpgradeCoordinator.settlePrevious(target) == nil else { return }
        let exe = target.executable
        let dir = exe.deletingLastPathComponent()
        guard let placement = try? UpgradeService.placementLock(in: dir, timeout: 0) else { return }
        defer { placement.release() }
        guard UpgradeBarrier.current(paths) == current, case .absent = UpgradeBarrier.journal(paths),
              let pair = UpgradeBarrier.identity(binary: exe, bundle: dir.appendingPathComponent(BundleCheck.bundleName)) else { return }
        // Check the shared pair against the receipt before executing even
        // its release probe. Revalidate installed.json after the probe.
        if different, let receipt = current.replacement {
            guard pair.binarySHA256 == receipt.binarySHA256, pair.bundleHash == receipt.bundleHash else { return }
        }
        guard let image = UpgradeBarrier.releaseIdentity(of: exe) else { return }
        if current.state == .closed {
            guard let installed = UpgradeBarrier.validatedInstalled(paths, executable: exe),
                  installed.sequence == image.sequence, installed.version == image.version,
                  current.committedBinarySHA256 == pair.binarySHA256,
                  current.replacement == nil || current.replacement == installed else { return }
        } else if current.state != .cancelled || current.rolledBack != pair { return }
        await UpgradeService.$sharedRepairExecutable.withValue(different ? exe : nil) {
            await restartForIntent(current, repaired: true)
        }
    }

    private func restartForIntent(_ barrier: UpgradeBarrier.Record, repaired: Bool = false,
                                  committed: UpgradeIntent? = nil, solo: Bool = false) async {
        discardUpgradeStaging()
        if !repaired {
            UpgradeService.writeRestartMarker(version: barrier.targetVersion, barrierId: barrier.id,
                                              oldLease: MemberEntry.current?.uuid, intentID: barrier.intentID)
            // The coordinator's asynchronous waiting callback is pre-decision
            // only. Enqueue committed progress in order before draining the link.
            if let committed, barrier.intentID == committed.id {
                if !solo {
                    sendPhoneCLIProgress("✔ Installed \(barrier.targetVersion).", for: committed, barrierID: barrier.id)
                }
                sendPhoneCLIProgress("✅ \(barrier.targetVersion) installed — restarting now. I'll confirm when I'm back online.",
                                     for: committed, barrierID: barrier.id)
            }
        }
        saveConversation()
        await telegramService.persistOffsetNow()
        await settlePhoneLinkBeforeExec()
        UpgradeService.restartNow()
    }
}
