import Foundation

/// Counts startup work that reads the bundle or converges private runtimes
/// (MULTI_ASSISTANT_PLAN §6.2): an assistant is not ready to park while any
/// of it runs.
@MainActor
enum UpgradeReadiness {
    static var convergence = 0 { didSet { UpgradeWork.shared.changed() } }

    static func tracking(_ body: () async -> Void) async {
        convergence += 1
        defer { convergence -= 1 }
        await body()
    }
}

/// The assistant side of the upgrade barrier (§6.2–§6.4): a monitor task,
/// independent of the poll loop, watches `barrier.json`; at a restart-ready
/// point the assistant pauses admission (reversibly; never `stopPolling()`),
/// re-checks, and acks `parked`; on commit it restarts in place (same PID);
/// on cancel it resumes; a stuck barrier keeps it paused.
extension ConversationManager {
    /// nil = ready to park (§6.2). `initiating`: this process runs the
    /// `/upgrade` that opened the barrier (its handler is not a turn, and its
    /// own poll tick is the handler itself).
    func upgradeBusyReason(initiating: Bool, free: Bool = false) async -> String? {
        if activeRunId != nil || activeProcessingTask != nil || isTurnActive || roomInFlight != nil { return "a reply in progress" }
        if await BackgroundProcessRegistry.shared.runningBackgroundJobCount() > 0 { return "a background command" }
        if !(await SubagentBackgroundRegistry.shared.activeRunIds()).isEmpty { return "a background agent" }
        if !watcherChecksInFlight.isEmpty || !triageRunsInFlight.isEmpty { return "a watcher check" }
        if !maintenanceActivities.isEmpty || archiveRecoveryTask != nil { return "memory maintenance" }
        if backgroundPruneEngaged && backgroundPruneBlocksExit { return "a background prune" }
        if UpgradeReadiness.convergence > 0 { return "startup setup" }
        if managedBotCreationTask != nil || managedBotCreationOwed { return "a new assistant being created" }
        if pendingManagedRotation || managedRotationInProgress { return "a bot token change" }
        if assistantsMenuOperations > 0 { return "an assistant being changed from the menu" }
        if browserSettingsMutation || isRestoringMind || subscriptionLoginTask != nil
            || botSwitchCutoverInProgress { return "a settings change" }
        // Sign in with ChatGPT (SIWC plan §3.8 "Upgrade pause"): a pending
        // sign-in this process owns, an in-flight refresh settle, a revoke.
        if let reason = SIWCActivity.shared.busyReason() { return reason }
        // A settings commit or its reconciliation (plan B.4b: no "parked"
        // or exec while one is active).
        if settingsWriterStorage?.gate.isHeld == true || settingsApplyTask != nil { return "a settings change" }
        // Commands already inside the handler (terminal, app socket, Telegram);
        // the initiating /upgrade handler is itself one of them.
        // S2-12: the coordinated /upgrade runs as its own task, so no command
        // handler belongs to it any more.
        // A terminal/app /upgrade waits inside its handler for the coordinator
        // task (S3-7): that one handler is the update itself, not work.
        let ownHandler = (MemberEntry.isCoordinator || ordinaryUpgradeRunning)
            && (upgradeCoordinatorTask == nil ? initiating : upgradeHandlerAwaiting)
        if free {
            if settingsChangesStaged() || (settingsWriterStorage?.gate.queued ?? 0) > 0 { return "a settings change" }
            if upgradeIngress > 0 || browserSettingsAppIngress > 0 || ordinaryUpgradeRunning { return "a command" }
            if !pendingMidTurnMessages.isEmpty || !pendingAmbientTriggers.isEmpty || !pendingWatcherFireMessages.isEmpty
                || heldQueueFileProblem != nil || backgroundPruneJob != nil { return "queued work" }
        }
        if browserSettingsCommandIngress - (free ? upgradeQueryIngress : 0) > (ownHandler && !free ? 1 : 0) { return "a command" }
        if !parkedOutbound.isEmpty || parkedOutbound.isFlushing { return "a message waiting to be sent" }
        // Phone polish §1.3: read after every await above, so nothing parks
        // or execs while `enterFullMode` runs (the monitor parks right after
        // this returns nil, with no await in between).
        if runMode == .starting { return "startup setup" }
        if stalledConfirmUpdateId != nil { return "storage problems" }
        if admissionPaused && upgradePollingProducers { return "receiving a message" }
        if !initiating && ((!admissionPaused && browserSettingsPollIngress > 0) || browserSettingsAppIngress > 0) { return "receiving a message" }
        // (Experimental phone channel, stage S7: a phone's text does not
        // pass through the poll loop. One that is inside the assistant is
        // ingress like any other; nil without a phone link.)
        if (free ? phoneLink?.upgradeWorkBusy : phoneLink?.upgradeRequestsBusy) == true || phoneLink?.isHandingOver == true { return "receiving a message" }
        return nil
    }

    /// While parked, only paired controls run. Preserve every ordinary
    /// update in poll order in the same durable record as the cursor.
    func retainDuringUpgrade(_ batch: [TelegramBotService.PolledUpdate]) async throws {
        guard let last = batch.last else { return }
        telegramIngress += 1
        defer { telegramIngress -= 1 }
        var keep: [TelegramUpdate] = []
        for item in batch {
            guard let update = item.update else { continue }
            if let query = update.callbackQuery {
                guard update.message == nil, !query.from.isBot, let menu = query.message,
                      TelegramPairing.acceptsPolledMessage(chatId: menu.chat.id, chatType: menu.chat.type,
                          fromId: query.from.id, pairedChatId: pairedChatId),
                      !menu.containsSignInPaste, !CallbackPaste.looksLikeCallback(query.data ?? "") else { continue }
                if menu.containsBotCredential || TelegramMessage.botCredential(query.data) {
                    await declinePausedCredential()
                    continue
                }
                keep.append(update)
                continue
            }
            guard let message = update.message,
                  TelegramPairing.acceptsPolledMessage(chatId: message.chat.id, chatType: message.chat.type,
                      fromId: message.from?.id, pairedChatId: pairedChatId), message.from?.isBot != true else { continue }
            if let paste = message.signInPaste {
                await inTelegramReplyScope {
                    await self.interceptSIWCPaste(paste, chatId: message.chat.id, messageId: message.messageId)
                }
                continue
            }
            guard !message.containsSignInPaste else { continue }
            if message.containsBotCredential {
                await declinePausedCredential()
                continue
            }
            guard let line = message.text, Self.pausedControl(line) else {
                keep.append(update)
                continue
            }
            await inTelegramReplyScope { _ = await self.handleControlCommandIfNeeded(line) }
        }
        try await telegramService.retainPaused(keep, through: last.updateId)
    }

    private func declinePausedCredential() async {
        await inTelegramReplyScope {
            try? await self.sendText("I couldn't save that message during the update. Please retry /switchbot after the update, without quoting a token.", to: self.telegramAddress)
        }
    }

    func drainUpgradeIngress(includingTelegram: Bool = false) async {
        let deadline = ProcessInfo.processInfo.systemUptime + 35
        while upgradePollingProducers || browserSettingsAppIngress > 0 || phoneLink?.upgradeRequestsBusy == true
                || (includingTelegram && telegramIngress > 0) {
            guard !upgradeWorkerClosing, !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func pauseAdmission() {
        admissionPaused = true
        // Settings admission closes with it (plan B.4b): queued writers are
        // refused at once, a write-free wait is cancelled.
        // The pending-apply task is NOT cancelled directly (Codex R1-5): the
        // gate cancels only its write-free waits; a durable apply finishes.
        settingsWriterStorage?.gate.closeAdmission(reason: Self.updatingRefusal)
    }
    func resumeAdmission() {
        guard !upgradeWorkerClosing, !HostQuit.shared.accepted else { return }
        admissionPaused = false
        if settingsWriterStorage?.gate.admissionClosedReason == Self.updatingRefusal { settingsWriterStorage?.gate.reopenAdmission() }
        kickSettingsApply()
    }

    static let updatingRefusal = "Briglia is updating — try again in a minute."

    func startUpgradeMonitor(poll: TimeInterval = 2, joining: MemberLease? = nil) {
        guard !upgradeWorkerClosing, let lease = MemberEntry.current, lease.sidecar.role == "assistant",
              CoordinationMode.active || joining === lease,
              upgradeMonitorTask == nil else { return }
        UpgradeWork.shared.joinMachine()
        upgradeMonitorTask = upgradeShutdown.task { [weak self] in
            var passes = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
                guard let self, !self.upgradeWorkerClosing, !Task.isCancelled else { return }
                // First enrollment installs this monitor before publishing.
                // No barrier can open until its admission locks are released.
                if joining != nil && self.enrollmentPending { continue }
                await self.upgradeMonitorTick(lease: lease)
                #if os(macOS)
                if AssistantProfile.isExtra { await self.tellWhenNothingRuns() }
                #endif
                passes += 1
                if passes % 30 == 0, !self.upgradeWorkerClosing { ExtrasBoot.reconcile(watching: true) }
            }
        }
    }

    #if os(macOS)
    /// Before an automatic update the first assistant asks itself whether anything runs. It can only read the others, so
    /// each of them answers the same question for it.
    private func tellWhenNothingRuns() async {
        guard let work = UpgradeWork.shared.free, await upgradeBusyReason(initiating: true, free: true) == nil,
              UpgradeWork.shared.free == work else { return directoryActivity.nothingRuns(at: nil) }
        directoryActivity.nothingRuns(at: work)
    }
    #endif

    func upgradeMonitorTick(lease: MemberLease, paths: UpgradeBarrier.Paths = .live) async {
        guard !upgradeWorkerClosing else { return }
        guard let barrier = UpgradeBarrier.current(paths), barrier.isActive else {
            if let parked = upgradeParkedFor {
                let settled = UpgradeBarrier.current(paths)
                guard settled?.isActive != true else { return }
                if settled?.state == .closed {
                    var settings = UpgradeCoordinator.Settings(paths: paths)
                    if adaCLIVersion.hasSuffix("-dev"), let exe = upgradeExecutableForTesting { settings.executable = exe }
                    await observeUpgradeRepair(settings, blockedID: settled?.replacement == nil ? parked : settled?.id,
                                               member: lease)
                    return
                }
                // A vanished barrier without any journal is a plain
                // release. An orphan journal still needs signed repair.
                if settled == nil {
                    guard case .absent = UpgradeBarrier.journal(paths) else { return }
                }
                upgradeParkedFor = nil
                resumeAdmission()
            }
            // An assistant that did not come back after the update: one
            // notice per closed barrier (after the grace, re-checked).
            if let notice = MissedRestartNotices.pending(me: AssistantProfile.selectedName, paths: paths) {
                print("[upgrade] \(notice)")
                await announceMissedRestart(notice)
            }
            return
        }
        // A dead coordinator (open/committed and `upgrade.lock` free): the
        // first assistant to get the lock owns recovery or closure (§6.5).
        if !MemberEntry.isCoordinator, barrier.state == .open || barrier.state == .committed,
           case .acquired(let lock) = UpgradeFiles.take(paths.lock) {
            defer { lock.release() }
            if barrier.intentID != nil {
                do { try UpgradeCoordinator.reconcileDecision(.init(paths: paths), now: upgradeClock(), running: nil) }
                catch { return }
            }
            if let again = UpgradeBarrier.current(paths), again.id == barrier.id {
                if again.state == .open {
                    let outcome = UpgradeJournal.recover(again, allowStuck: false, paths: paths)
                    print("[upgrade] recovered an interrupted update: \(outcome)")
                    return
                }
                if again.state == .committed, UpgradeCoordinator.closeIfPossible(.init(paths: paths), holdingLock: true) {
                    return
                }
            }
        }
        switch barrier.state {
        case .open:
            func readiness(initiating: Bool) async -> String? {
                guard barrier.intentID != nil else { return await upgradeBusyReason(initiating: initiating) }
                guard let work = UpgradeWork.shared.free else { return "waiting for 120 idle seconds" }
                if let why = await upgradeBusyReason(initiating: true, free: true) { return why }
                return UpgradeWork.shared.free == work ? nil : "work changed"
            }
            if upgradeParkedFor == barrier.id {
                // Re-evaluated every tick: `parked` must stay true, not cached
                // (Codex stage-2 R2). Admission stays closed either way.
                if let reason = await readiness(initiating: true) {
                    ackUpgrade(barrier, lease: lease, state: .busy, reason: reason, paths: paths)
                } else {
                    ackUpgrade(barrier, lease: lease, state: .parked, reason: nil, paths: paths)
                }
                return
            }
            // S2-12: the coordinating assistant keeps answering (/status,
            // /stop, /upgrade cancel) until every other participant parked;
            // only then does it park itself like a follower.
            let detachedCoordinator = MemberEntry.isCoordinator && (upgradeCoordinatorTask != nil || barrier.intentID != nil)
            if detachedCoordinator, !Self.othersParked(barrier, lease: lease, paths: paths) { return }
            let initiating = MemberEntry.isCoordinator && !detachedCoordinator
            // Before pausing, a poll tick in progress is normal (the loop is
            // always inside one): only work counts. Ingress is checked after
            // the pause, once the current tick drained.
            if let reason = await readiness(initiating: true) {
                ackUpgrade(barrier, lease: lease, state: .busy, reason: reason, paths: paths)
                return
            }
            guard !upgradeWorkerClosing else { return }
            pauseAdmission()
            if !initiating {
                // Existing producers finish. A returning fetch follows the
                // paused path, so it need not hold up the park.
                await drainUpgradeIngress()
            }
            if let reason = await readiness(initiating: initiating) {
                resumeAdmission()
                ackUpgrade(barrier, lease: lease, state: .busy, reason: reason, paths: paths)
                return
            }
            guard !upgradeWorkerClosing else { return }
            upgradeParkedFor = barrier.id
            ackUpgrade(barrier, lease: lease, state: .parked, reason: nil, paths: paths)
            print("[upgrade] parked for the update to \(barrier.targetVersion)")
        case .committed:
            // The initiator execs itself. Followers restart here, preserving
            // only the cursor already confirmed by the polling owner.
            guard !MemberEntry.isCoordinator, upgradeParkedFor == barrier.id
                    || (barrier.participants?.contains { $0.lease == lease.uuid } ?? false) else { return }
            // Exec only into the committed pair (Codex stage-2 R1 Q1): a disk
            // that no longer matches the commit keeps this assistant parked.
            guard UpgradeBarrier.committedPairOnDisk(barrier, paths: paths) else {
                if upgradeParkedFor == nil { upgradeParkedFor = barrier.id; pauseAdmission() }
                print("[upgrade] the installed files do not match the committed update; staying paused")
                return
            }
            UpgradeService.writeRestartMarker(version: barrier.targetVersion, kind: .upgrade,
                                              barrierId: barrier.id, oldLease: lease.uuid, intentID: barrier.intentID)
            saveConversation()
            await telegramService.persistOffsetNow()
            print("[upgrade] restarting into \(barrier.targetVersion)")
            await settlePhoneLinkBeforeExec()
            UpgradeService.restartNow()
        case .stuck:
            if upgradeParkedFor == nil {
                upgradeParkedFor = barrier.id
                pauseAdmission()
                print("[upgrade] \(UpgradeBarrier.stuckMessage)")
            }
        default:
            break
        }
    }

    /// Every participant other than `lease` acked `parked` for `barrier`.
    static func othersParked(_ barrier: UpgradeBarrier.Record, lease: MemberLease, paths: UpgradeBarrier.Paths) -> Bool {
        guard let participants = barrier.participants else { return false }
        return participants.filter { $0.lease != lease.uuid }.allSatisfy { p in
            let ack = UpgradeBarrier.readAck(p.lease, paths)
            return ack?.barrierId == barrier.id && ack?.incarnation == p.incarnation && ack?.state == .parked
        }
    }

    private func ackUpgrade(_ barrier: UpgradeBarrier.Record, lease: MemberLease, state: UpgradeBarrier.AckState,
                            reason: String?, paths: UpgradeBarrier.Paths) {
        guard !upgradeWorkerClosing else { return }
        UpgradeBarrier.writeAck(.init(barrierId: barrier.id, incarnation: lease.sidecar.incarnation, state: state,
                                      reason: reason, releaseSequence: ReleaseSequence.compiled),
                                lease: lease.uuid, paths)
    }

    /// Startup after an upgrade restart: ack `restarted` under the OLD lease
    /// uuid (the closure predicate keys on it), then try to close.
    static func acknowledgeUpgradeRestart(barrierId: String, oldLease: String, paths: UpgradeBarrier.Paths = .live) {
        guard let lease = MemberEntry.current else { return }
        UpgradeBarrier.writeAck(.init(barrierId: barrierId, incarnation: lease.sidecar.incarnation, state: .restarted,
                                      reason: nil, releaseSequence: ReleaseSequence.compiled),
                                lease: oldLease, paths)
        UpgradeCoordinator.closeIfPossible(.init(paths: paths), holdingLock: false)
    }
}
