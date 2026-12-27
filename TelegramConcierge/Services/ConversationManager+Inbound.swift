import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
import OpenCombineDispatch
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
extension ConversationManager {
    
    // MARK: - Configuration
    
    func configure() async {
        // Seed provider profiles from pre-profile runtime slots (idempotent)
        // so /provider works immediately after an upgrade.
        do { try KeychainHelper.migrateProviderAccounts() }
        catch { FileHandle.standardError.write(Data("Provider account migration deferred. Check assistant settings.\n".utf8)) }
        ProviderProfiles.ensureMigrated()
        // Per-model OpenRouter hosts (v0.2.56): non-blocking; a busy store
        // just defers it (every pin/model mutation migrates first anyway).
        OpenRouterPinMap.ensureMigrated()
        // Phone polish §1.1/§1.2 (Part B): today's three provider rules, on
        // one settings snapshot. A readiness problem no longer stops the
        // start: it selects setup mode below (every other startup failure
        // still sets `error` as before).
        let providerSnapshot = KeychainHelper.loadSnapshot()
        let readinessProblem = ProviderReadiness.problem(stored: providerSnapshot)
        let apiKey = (providerSnapshot[KeychainHelper.openRouterApiKeyKey] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Get optional web search keys
        let serperKey = providerSnapshot[KeychainHelper.serperApiKeyKey] ?? ""
        let jinaKey = providerSnapshot[KeychainHelper.jinaApiKeyKey] ?? ""

        // Several assistants (§28.6): the name follows the registry, and an
        // interrupted token rotation is completed before Telegram starts.
        if CoordinationMode.multi { AssistantName.reconcile() }
        // The local directory is optional for chat. Errors are surfaced to
        // directory callers, without preventing an existing chat from starting.
        if AssistantProfile.isDefault {
            MachineDirectory.begin()
            _ = try? MachineDirectory().prepare(wait: 0)
        }
        await recoverManagedRotationIfNeeded()
        await updateTelegramChannelRegistration()

        // The in-app chat window is always routable. Text replies are no-ops
        // (history is the UI); media the agent explicitly sends is persisted
        // and appended to history so it shows in the window.
        channels[.app] = AppLocalChannel(
            onPhoto: { [weak self] data, caption, mimeType in
                await self?.appendAppChannelPhoto(data: data, caption: caption, mimeType: mimeType)
            },
            onDocument: { [weak self] data, filename, caption, _ in
                await self?.appendAppChannelDocument(data: data, filename: filename, caption: caption)
            }
        )

        await openRouterService.configure(apiKey: apiKey)
        
        // Always configure the tool executor: without a Serper key the web
        // tools still work (free search, keyless page reading — KEYLESS_WEB
        // plan A.9). With keys the values are exactly today's.
        await toolExecutor.configure(openRouterKey: apiKey, serperKey: serperKey, jinaKey: jinaKey)

        // Explicit archive reads use THIS archive service (live index,
        // retained children) — background archiving §4.4.
        await toolExecutor.setArchiveService(archiveService)

        // Wire the Agent (subagent) tool so it can drive its own LLM loop.
        await toolExecutor.configureOpenRouter(
            openRouterService,
            imagesDirectory: imagesDirectory,
            documentsDirectory: documentsDirectory
        )

        // Pin watcher-bound triage sessions against LRU eviction before any
        // session churn can happen this process lifetime.
        await ReminderService.shared.publishPinnedSessions()
        
        // Configure archive service. Pending recovery can call the model and must
        // not block startup; otherwise a stale archive failure prevents listening.
        await archiveService.configure(apiKey: apiKey)
        // The non-model part of the start ends here: the mode is decided
        // (phone polish §1.2), and in setup mode nothing below that can call
        // a model starts (the archive block, the email provider).
        decideRunModeAtStartup(problem: readinessProblem)
        if runMode == .full {
            await runArchiveStartBlock()
        }
        
        // Ambient inbox + calendar awareness, routed by the email/calendar
        // provider setting: gws (user's Gmail via the CLI), agentmail
        // (dedicated agent inbox via REST), or none (no polling, no context).
        // Both services retry + fail gracefully when unconfigured, so startup
        // never blocks on them. (Setup mode: recorded, not started.)
        if runMode == .full { startPoint("email") }
        await startEmailProvider()
        
        let imageSettings = KeychainHelper.loadSnapshot()
        await GeminiImageService.shared.configure(settings: imageSettings)
        await OpenAIImageService.shared.configure(settings: imageSettings)
        
        error = nil
    }

    func scheduleArchiveRecovery(defaultContext: ConversationArchiveService.SummarizationContext) {
        guard archiveRecoveryTask == nil else { return }
        // Phone polish §1.2: archive recovery can call a model.
        guard runMode != .setup else { return }
        // The intake stop (owner decision 2026-10-29): no producer starts
        // while a wipe / Mind import holds the restore gate. The context
        // built now may describe the history about to be replaced, so it is
        // rebuilt when the gate drops (endMindRestore). Never-multi installs
        // are unchanged.
        if isRestoringMind && Self.multiAssistantGateApplies {
            archiveRecoveryDeferredByRestoreGate = true
            return
        }
        let archiveService = self.archiveService
        Self.archiveRecoveriesScheduledForTesting += 1
        archiveRecoveryTask = Task { [weak self] in
            await archiveService.recoverPendingChunks(defaultContext: defaultContext)
            await MainActor.run {
                self?.archiveRecoveryTask = nil
                self?.scheduleSummaryRetentionIdlePass()
            }
        }
    }
    
    // MARK: - Polling Control
    
    /// Selftests: runs right after startup's configure(); counts how often
    /// startup recovery waited for the restore gate.
    nonisolated(unsafe) static var startupAfterConfigureForTesting: (() async -> Void)?
    /// Selftests only: holds a startup after `configure()` and the restore
    /// gate, before the first of its recovery passes.
    nonisolated(unsafe) static var startupBeforeRecoveryForTesting: (() async -> Void)?
    nonisolated(unsafe) static var startupRecoveryWaitsForTesting = 0
    /// Selftests: how often a startup waited at the intake stop (before
    /// configure) for the restore gate.
    nonisolated(unsafe) static var startupHeldBeforeConfigureForTesting = 0
    /// Selftests: archive recovery tasks actually created.
    nonisolated(unsafe) static var archiveRecoveriesScheduledForTesting = 0

    func startPolling() async {
        guard !replacementRecoveryHeld else { return }
        // Prevent duplicate polling tasks. The flag must be claimed BEFORE
        // the configure() await: launch fires two near-simultaneous callers
        // (the resume-on-launch task and the terminal session), and a guard
        // checked before a suspension point let both through — two live poll
        // loops, every incoming message fetched and processed twice. (That
        // long-standing duplication was misattributed to the HTTP transport;
        // the doubled getUpdates timelines were the two loops in lockstep.)
        guard !isPolling, !isStartingPolling else {
            print("[ConversationManager] Polling already running, ignoring duplicate start")
            return
        }
        isStartingPolling = true
        defer { isStartingPolling = false }

        // The intake stop (owner decision 2026-10-29; Codex stage-3
        // S3-R12-1): with several assistants, a startup that begins while a
        // /deleteuserdata wipe or Mind import holds the restore gate does
        // NOTHING until the gate drops — no settings migration, no
        // configure() (archive recovery, email poller, pinned sessions), no
        // crash recovery. Held here it is not "starting up" for the wipe's
        // busy check. A startup already past this point when the gate rises
        // is counted as in progress and refuses the wipe.
        if isRestoringMind && Self.multiAssistantGateApplies {
            startupHeldByRestoreGate = true
            while isRestoringMind && Self.multiAssistantGateApplies {
                Self.startupHeldBeforeConfigureForTesting += 1
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            startupHeldByRestoreGate = false
        }

        // gws / WhatsApp retirement (2026-10-24): settings and Briglia's own
        // leftovers, before configure() reads them.
        applyRetiredIntegrationsMigration()

        await configure()
        if let hook = Self.startupAfterConfigureForTesting { await hook() }

        guard error == nil else { return }

        isPolling = true
        shouldResumePollingOnLaunch = true
        statusMessage = "Polling for messages..."
        // D10: the one-time preset host for the model in use at upgrade
        // (detached; never blocks startup or a turn). Setup mode: started by
        // `enterFullMode` (phone polish §1.2).
        if runMode == .full {
            startPoint("upgradePreset")
            startUpgradePresetPass()
        }
        // Update-available notice (security plan v8 §5): detached, one
        // signed-manifest check every 6 h, never installs anything.
        startUpdateNoticeService()

        // Crash-recovery passes, in dependency order, before the first poll
        // tick: buffered attachments first (a recovered turn may reference
        // them), then mid-turn queue (already-acknowledged messages that
        // never reached history), then the active-turn marker (skipped when
        // the queue recovery just started a turn — the unanswered message is
        // part of that turn's context).
        // Several assistants (Codex stage-3 S3-R11-1): recovery below can
        // resume a turn; never while a /deleteuserdata wipe or Mind import
        // holds the restore gate (it ends with the operation). A startup
        // begun under the gate already waited at the top; this covers one
        // that was in configure() when the gate rose (the wipe refuses it as
        // "starting up"). Never-multi installs are unchanged.
        while isRestoringMind && Self.multiAssistantGateApplies {
            Self.startupRecoveryWaitsForTesting += 1
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let hook = Self.startupBeforeRecoveryForTesting { await hook() }
        // No turn may be copying files yet.
        if activeRunId == nil {
            for directory in [imagesDirectory, documentsDirectory] { SentFileCopy.removeUnfinished(in: directory) }
        }
        // Phone polish §1.2: in setup mode the recovery data is LOADED (so
        // that no setup-mode writer can replace it) and its execution waits
        // for `enterFullMode`, which runs the same passes in the same order.
        if runMode == .full {
            startPoint("attachments")
            restorePendingInboundBuffers()
        } else {
            restoreDeferredInboundBuffersForSetup()
        }
        // Startup stop pass (§3.9.3) BEFORE queue recovery and turn resume:
        // messages held by an earlier /stop reach history without being
        // answered, and a stopped turn is never resumed.
        applyPersistedStopMarker()
        if runMode == .full {
            startPoint("midTurnQueue")
            recoverPersistedMidTurnMessages()
        } else {
            loadMidTurnQueueForSetup()
        }
        midTurnQueueFileLeadsMemory = false
        if runMode == .full {
            runStartupRecoveryExecutions()
        }
        // Experimental phone channel: from here the phone's texts are
        // taken (they waited in the phone link's host until this line).
        startupRecoveryDone = true
        
        // Warm up Whisper only when local transcription is active.
        if currentVoiceTranscriptionProvider() == .local {
            Task {
                await WhisperKitService.shared.checkModelStatus()
            }
        }
        
        pollingTask = Task {
            while !Task.isCancelled && isPolling {
                do {
                    // While a Mind restore replaces the on-disk state, take in
                    // nothing: a turn started now would finish holding the old
                    // conversation and save it over the restored files.
                    // Channel messages stay queued server-side and are picked
                    // up on the first tick after the restore completes.
                    if (admissionPaused || standaloneTelegramUpgradeId != nil) && !isRestoringMind {
                        if isTelegramConfigured && stalledConfirmUpdateId == nil && !HostQuit.shared.accepted {
                            telegramIngress += 1
                            defer { telegramIngress -= 1 }
                            let batch = try await telegramService.getUpdates()
                            try await retainDuringUpgrade(batch)
                        }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        continue
                    }
                    if isRestoringMind {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        continue
                    }

                    // Settings waits for a tick already suspended in a channel
                    // fetch to finish before it can change runtime credentials.
                    browserSettingsPollIngress += 1
                    upgradePollingProducers = true
                    defer { browserSettingsPollIngress -= 1; upgradePollingProducers = false }

                    // Phone polish §1.3: in setup mode, a look for settings
                    // made ready outside a writer (debounced); the producers
                    // below are skipped until full mode (their queues kept).
                    let producersRun = runMode == .full
                    if runMode == .setup { setupModeLook() } else { fullModeReadinessLook() }

                    // Start deferred ambient turns (email arrivals that landed
                    // while a run was active) as soon as the agent is idle.
                    if producersRun { drainPendingAmbientTriggers() }

                    // Check for due reminders first
                    if producersRun { await checkDueReminders() }

                    // Surface harness-authored notices about newly created
                    // check-script reminders (the agent cannot suppress these).
                    // Notices are persisted and only removed after a confirmed
                    // send, so restarts and transient channel failures retry
                    // instead of losing the audit trail.
                    let creationNotices = await ReminderService.shared.pendingCreationNotices()
                    if !creationNotices.isEmpty {
                        var sentCount = 0
                        for notice in creationNotices {
                            do {
                                try await sendText(notice)
                                sentCount += 1
                            } catch {
                                break
                            }
                        }
                        if sentCount > 0 {
                            await ReminderService.shared.confirmCreationNoticesSent(count: sentCount)
                        }
                    }

                    // Nag the agent to clean the scratch dir if it's over threshold
                    if producersRun { await checkScratchDiskPressure() }

                    // Check for completed background bash processes
                    if producersRun { await checkBackgroundBashCompletions() }

                    // Retry pending tool charges and register the unknown
                    // spend of jobs lost in a restart (§3.6.3), before the
                    // completions they belong to are delivered.
                    // (Codex Part B R3) the charge ledger is not touched while
                    // the switch runs (its job pass settles charges too).
                    if beginSwitchSensitive() { settleToolCharges(); endSwitchSensitive() }

                    // Sign in with ChatGPT plan notices still queued (a failed
                    // send is retried; SIWC plan §5.1 item 6), once a minute.
                    if Date().timeIntervalSince(lastSIWCNoticeCheck) > 60 {
                        lastSIWCNoticeCheck = Date()
                        await deliverSIWCNotices()
                        await sendSIWCInvitationIfDue()
                    }

                    // Check for completed background subagents
                    if producersRun { await checkBackgroundSubagentCompletions() }

                    // Check for pending bash_manage watch matches (mid-stream output triggers)
                    if producersRun { await checkBashWatchMatches() }

                    if DebugTelemetry.shared.verbose {
                        DebugTelemetry.log(.pollTick, summary: "poll tick")
                    }

                    // Execute a confirmed /switchbot at this clean boundary:
                    // no getUpdates batch is in flight here, so every confirm
                    // for the OLD bot is already persisted under its own
                    // token hash before the swap.
                    await performPendingBotSwitchIfReady()
                    // Same-bot token rotation (§28.6 S4-P4), same boundary.
                    await performPendingManagedRotationIfReady()
                    await retryManagedRotationHoldIfDue()
                    // A claimed /newassistant creation that could not start
                    // earlier (a gate was up) starts once nothing blocks it.
                    if managedBotsActiveHere, managedBotCreationTask == nil { startManagedBotCreationIfPossible() }

                    if isTelegramConfigured {
                        guard !isRestoringMind else { continue }
                        // Hold through the fetch, any retained replay or
                        // paused handoff, buffer persistence and confirmation.
                        telegramIngress += 1
                        defer { telegramIngress -= 1 }
                        if let stalledId = stalledConfirmUpdateId {
                            // Durability stall: processed-but-unconfirmed
                            // updates exist and polling MUST pause — the
                            // offset of any getUpdates request is itself the
                            // acknowledgment, so one more fetch would confirm
                            // (and server-side delete) exactly the updates
                            // the skipped confirm was protecting. Retry the
                            // writes each tick; confirm and resume when they
                            // land. A crash while stalled re-delivers.
                            await retryDurabilityStall(stalledId)
                        } else {
                        upgradePollingProducers = false
                        let polled: [TelegramBotService.PolledUpdate]
                        let backlogEpoch = telegramBacklogEpoch
                        try await telegramService.requireReadableCursor()
                        let replay = await telegramService.retainedHead()
                        guard !isRestoringMind, backlogEpoch == telegramBacklogEpoch else { continue }
                        if let replay {
                            if admissionPaused { continue }
                            polled = [.init(updateId: replay.updateId, update: replay)]
                        } else {
                            polled = try await telegramService.getUpdates()
                            if admissionPaused {
                                try await retainDuringUpgrade(polled)
                                continue
                            }
                        }
                        upgradePollingProducers = true

                        // Confirm PER UPDATE, not per batch: each update is
                        // acknowledged (and the offset persisted) only after
                        // ITS processing put it into durable state — appended
                        // to conversation history or written to the persisted
                        // mid-turn queue. A batch-level confirm meant a crash
                        // (or /upgrade's exec-restart) after the first update
                        // of a batch permanently skipped the rest.
                        //
                        // Acknowledgment is also conditional on the durable
                        // writes succeeding: on a failed write the update —
                        // and the rest of the batch, since a higher confirm
                        // would implicitly cover it — stays unconfirmed and
                        // the loop enters the polling stall above. (The
                        // batch's remaining updates are still processed from
                        // memory; the stall id follows to the batch's end so
                        // the eventual confirm covers them all.)
                        var confirmBlocked = false
                        for (index, item) in polled.enumerated() {
                            if admissionPaused, !confirmBlocked, replay == nil {
                                try await retainDuringUpgrade(Array(polled[index...]))
                                break
                            }
                            inboundDurabilityFailure = false
                            if let update = item.update {
                                // (Experimental phone channel: with a phone
                                // link the answers to this update go to
                                // Telegram while it is handled; without one
                                // this is the call it always was.)
                                let work = !Self.upgradeExempt(update.message?.text ?? "")
                                if work { upgradeIngress += 1 }
                                if replay != nil && adaCLIVersion.hasSuffix("-dev") { replayForTesting?(update) }
                                await Self.$telegramWipeOwner.withValue(ObjectIdentifier(self)) {
                                    await Self.$replayingTelegramUpdate.withValue(replay != nil) {
                                        await processPolledUpdate(update)
                                    }
                                }
                                if work { upgradeIngress -= 1 }
                                // A restart can cancel an unfinished download.
                                // Leave that retained head for the next image.
                                if replay != nil && Task.isCancelled { break }
                            }
                            if backlogEpoch != telegramBacklogEpoch {
                                // A Telegram wipe intentionally discards the
                                // unprocessed tail of its own fresh batch too.
                                // Replay already has the higher durable cursor.
                                if replay == nil, let last = polled.last {
                                    await telegramService.confirmProcessed(updateId: last.updateId)
                                }
                                break
                            }
                            if !persistPendingInboundBuffers() {
                                inboundDurabilityFailure = true
                            }
                            if inboundDurabilityFailure { confirmBlocked = true }
                            if confirmBlocked {
                                stalledConfirmUpdateId = item.updateId
                                print("[ConversationManager] NOT confirming update \(item.updateId) — a durable write failed; polling pauses until writes recover")
                            } else {
                                await telegramService.confirmProcessed(updateId: item.updateId)
                                // End a fresh batch at the accepted command. The
                                // next poll (here or after exec) fetches its tail
                                // from the confirmed cursor. A replay already
                                // has its tail on disk behind a higher cursor.
                                if standaloneTelegramUpgradeId == item.updateId, replay == nil,
                                   index + 1 < polled.count, let last = polled.last {
                                    await telegramService.yieldFetchedTail(after: item.updateId, through: last.updateId)
                                    break
                                }
                            }
                        }
                        }
                    }

                    statusMessage = "Listening... (Last check: \(formattedTime()))"

                    // A tick succeeded — end any polling-degraded episode and
                    // redeliver replies parked by earlier send failures. The
                    // first-tick sweep also closes episodes persisted by a
                    // previous process (the counter resets on restart, so the
                    // threshold check alone would never fire for them).
                    if consecutivePollFailures >= Self.pollFailureAlertThreshold || !staleChannelEpisodeSwept {
                        staleChannelEpisodeSwept = true
                        Task { await MaintenanceAlertCenter.shared.reportSuccess(.channelPolling) }
                    }
                    consecutivePollFailures = 0
                    lastLoggedPollError = nil
                    await flushParkedOutbound()
                    await tellIfPhoneListUnreadable()

                    upgradePollingProducers = false
                    // Poll every 1 second
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    if !Task.isCancelled {
                        // Visible in the CLI terminal (statusMessage only
                        // reaches the app UI) — a silently failing poll loop
                        // is indistinguishable from a deaf agent. Deduped so
                        // a persistent failure prints once, not every 5s.
                        // Foreign (non-Telegram) errors could still render a
                        // request URL; scrub token shapes before printing.
                        let errText = TelegramBotService.redactBotTokens(in: "\(error)")
                        if errText != lastLoggedPollError {
                            lastLoggedPollError = errText
                            print("[ConversationManager] Poll tick failed: \(errText)")
                        }
                        statusMessage = "Error: \(error.localizedDescription)"
                        // Transient network errors self-heal and stay quiet, but a
                        // PERSISTENT failure (revoked bot token → 401 forever) used
                        // to be silent-forever: the status string lives only in the
                        // macOS UI, so a remote user just experienced a deaf agent.
                        // Alert once per threshold crossing; the alert center
                        // handles escalation and queues delivery if Telegram itself
                        // is the broken channel (flushes via another channel or
                        // once the network recovers).
                        consecutivePollFailures += 1
                        if consecutivePollFailures % Self.pollFailureAlertThreshold == 0 {
                            let errText = error.localizedDescription
                            let failures = consecutivePollFailures
                            Task {
                                await MaintenanceAlertCenter.shared.reportFailure(
                                    .channelPolling,
                                    error: "\(errText) (\(failures) consecutive failures)",
                                    deterministic: false
                                )
                            }
                        }
                        try? await Task.sleep(nanoseconds: 5_000_000_000) // 5 seconds before retry
                    }
                }
            }
        }
    }
    
    func stopPolling() {
        activeProcessingTask?.cancel()
        let hasCheckpointOwner = activeRunId.flatMap { activeTurnCheckpoints[$0]?.isEnvelope } == true
        if !hasCheckpointOwner { activeProcessingTask = nil; activeRunId = nil }
        turnActivity = nil
        Task { await toolExecutor.cancelAllRunningProcesses() }
        ToolExecutor.clearPendingToolOutputs()
        
        isPolling = false
        shouldResumePollingOnLaunch = false
        pollingTask?.cancel()
        pollingTask = nil
        statusMessage = "Stopped"
    }

    var shouldResumePollingOnLaunch: Bool {
        get {
            if Prefs.store.object(forKey: shouldResumePollingDefaultsKey) == nil {
                return true
            }
            return Prefs.store.bool(forKey: shouldResumePollingDefaultsKey)
        }
        set {
            Prefs.store.set(newValue, forKey: shouldResumePollingDefaultsKey)
        }
    }

    func hasRequiredPollingConfiguration() -> Bool {
        func stored(_ key: String) -> String {
            (KeychainHelper.load(key: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let telegramReady = !stored(KeychainHelper.telegramBotTokenKey).isEmpty
            && !stored(KeychainHelper.telegramChatIdKey).isEmpty
        // (Experimental phone channel: not widened to "Telegram or the
        // app". This decides only whether `init` starts polling by itself;
        // the terminal session and the daemon call `startPolling` in any
        // case, which is how an install with only the app runs.)
        guard telegramReady else { return false }

        // The LLM credential requirement depends on the chosen provider —
        // local servers need no key, OpenAI-compatible has its own key.
        switch LLMProvider.fromStoredValue(KeychainHelper.load(key: KeychainHelper.llmProviderKey)) {
        case .openRouter:
            return !stored(KeychainHelper.openRouterApiKeyKey).isEmpty
        case .openAICompatible:
            return !stored(KeychainHelper.openAICompatibleBaseURLKey).isEmpty
                && !stored(KeychainHelper.openAICompatibleModelKey).isEmpty
                && (!stored(KeychainHelper.openAICompatibleApiKeyKey).isEmpty
                    || ChatGPTRoute.isSIWCSelected(stored: KeychainHelper.loadSnapshot()))
        case .lmStudio:
            return !stored(KeychainHelper.lmStudioModelKey).isEmpty
        }
    }

    /// The transport-neutral inbound core. Route a normalized inbound item:
    /// start a turn when idle, or queue it for mid-turn delivery when one is
    /// already running. Queued messages are
    /// NOT appended to history here — they enter `messages` at the moment they
    /// are actually shown to the model (next tool-round boundary, or the
    /// follow-up turn launched when this one ends), so history order always
    /// matches what the model saw.
    ///
    /// Nothing here knows the transport: what the transport does at each
    /// point is an `InboundTransport` callback, and the returned
    /// `InboundAcceptance` says what became of the item. Telegram enters
    /// through `dispatchUserTurn` (ConversationManager+TelegramInbound.swift).
    func acceptInbound(_ item: InboundItem, via transport: InboundTransport) async -> InboundAcceptance {
        let outcome = acceptInbound(item, transport: transport)
        switch outcome {
        case .heldUntilHistoryLoads: await transport.heldUntilHistoryLoads(item.message)
        case .refused(.heldQueueUnreadable): await transport.refusedHeldQueueUnreadable()
        default: break
        }
        return outcome
    }

    // Only the notices above can suspend. A submit checks its destination
    // and enters this synchronous part in one main-actor turn.
    func acceptInbound(_ item: InboundItem, transport: InboundTransport) -> InboundAcceptance {
        let userMessage = item.message
        // An item under the carrier rule keeps its id across resends, and a
        // copy whose save was uncertain can come back from disk at a
        // restart: one that the queue or (readable) history already holds is
        // never taken a second time.
        if item.requireSavedCarrier,
           pendingMidTurnMessages.contains(where: { $0.id == userMessage.id })
            || (historyLoadFailure == nil && messages.contains(where: { $0.id == userMessage.id })) {
            return .alreadyStored
        }
        // Unreadable history (1a round 4): hold, never run. The message goes
        // to the durable mid-turn queue file — the update is then confirmed
        // like any queued message, so polling (and /status, /restart,
        // /deleteuserdata) keeps working. If even that write fails, the
        // update stays unconfirmed and the existing durability stall
        // re-delivers it after a restart. No history append, no marker.
        if historyLoadFailure != nil {
            guard holdInboundWhileHistoryUnreadable(userMessage) else {
                transport.notDurablyAccepted()
                if userMessage.submission != nil { return failedSubmission(userMessage) }
                // The hold rolled itself back; whether the queue file still
                // has the item is read back only for a transport without
                // re-delivery.
                return item.requireSavedCarrier ? outcomeAfterFailedQueueWrite(of: userMessage) : .saveUncertain
            }
            return .heldUntilHistoryLoads
        }
        // Unreadable held-message file with readable history (1a round 6):
        // the same refusal as round 5 — the update stays unconfirmed (the
        // existing durability stall re-delivers it after repair and a
        // restart); nothing reaches history, the queue file or a turn. One
        // explanation per process.
        if heldQueueFileProblem != nil {
            transport.notDurablyAccepted()
            return .refused(.heldQueueUnreadable)
        }
        // Phone polish §1.2: no usable AI provider (setup mode, and while
        // `enterFullMode` runs). Decided before any turn record or queue is
        // touched: the message is saved once, like any message, and gets
        // the fixed reply; nothing starts.
        if runMode != .full {
            return acceptInboundInSetupMode(item, via: transport)
        }
        if activeRunId != nil || activeProcessingTask != nil {
            // Under the carrier rule:
            // the queue file is not written from memory while it holds a
            // message that memory does not hold and history has not
            // committed (what an earlier process queued, before the
            // startup pass took it; or a file a failed startup save kept).
            // Nothing is stored; the sender asks again.
            if item.requireSavedCarrier, !queueFileIsInCustody() {
                transport.notDurablyAccepted()
                return .saveUncertain
            }
            pendingMidTurnMessages.append(userMessage)
            let persisted = persistPendingMidTurnQueue() || submissionLanded(userMessage, queued: true)
            if !persisted {
                // A transport without re-delivery (`requireSavedCarrier`):
                // the addition is taken back out, in memory and — because a
                // write can fail after it replaced the file — on disk. The
                // outcome is decided by reading the file back, not by the
                // rewrite's own result: only a verified rejection
                // (`.notSaved`) can never be consumed later; `.saveUncertain`
                // says the file may still hold the item.
                if item.requireSavedCarrier {
                    pendingMidTurnMessages.removeAll { $0.id == userMessage.id }
                    if userMessage.submission != nil { return failedSubmission(userMessage) }
                    persistPendingMidTurnQueue()
                    transport.notDurablyAccepted()
                    return outcomeAfterFailedQueueWrite(of: userMessage)
                }
                transport.notDurablyAccepted()
            }
            DebugTelemetry.log(
                .info,
                summary: "queued msg during active turn",
                detail: String(userMessage.content.prefix(200))
            )
            // Mid-turn early wake (§3.1, §3.8): mint the generation and fire
            // the wake after the append and persist. No text acknowledgement
            // (owner decision): the transport's silent acknowledgement (a 👀
            // reaction on Telegram, one attempt, errors ignored, never parked).
            noteMidTurnEnqueued(userMessage)
            transport.queuedForRunningTurn(userMessage)
            statusMessage = "Message queued for in-flight turn"
            return .queuedForRunningTurn(saved: persisted)
        }

        // (Experimental phone channel, S7 correction round 4: a phone's
        // message is taken only once the turn it starts has its record on
        // disk, the message in it. If that cannot be written, nothing is
        // stored: `not_saved`, and the phone sends it again.)
        var committed: TurnRecordCommit?
        if Self.requiresSavedTransfer(userMessage) {
            let commit = commitTurnRecord(trigger: userMessage)
            if commit == .refused {
                if Self.isPhoneCarrier(userMessage) { phoneLink?.noteMarkerFailure() }
                transport.notDurablyAccepted()
                return .notSaved
            }
            committed = commit
        }
        messages.append(userMessage)
        let saved = saveConversation() || submissionLanded(userMessage, queued: false)
        if !saved {
            // `requireSavedCarrier`: no turn starts on an unsaved message.
            // It is taken back out of memory and, with a second save, out
            // of the file the failed write may already have replaced; the
            // outcome is decided by reading the file back.
            if item.requireSavedCarrier {
                messages.removeAll { $0.id == userMessage.id }
                if userMessage.submission != nil { return failedSubmission(userMessage) }
                saveConversation()
                transport.notDurablyAccepted()
                return outcomeAfterFailedSave(storedIds: Self.storedMessageIds(at: conversationFileURL), of: userMessage)
            }
            transport.notDurablyAccepted()
        }

        statusMessage = "Generating response..."
        noteRoomHumanInput(userMessage)
        startActiveProcessing(for: userMessage, record: committed)
        return .startedTurn(saved: saved)
    }

    /// After a failed save with the carrier rule on: `.notSaved` only when
    /// the store's file was read back (or does not exist) and does not hold
    /// the item; a file that holds it, or cannot be read, is `.saveUncertain`.
    func outcomeAfterFailedSave(storedIds: Set<UUID>?, of message: Message) -> InboundAcceptance {
        guard let storedIds else { return .saveUncertain }
        return storedIds.contains(message.id) ? .saveUncertain : .notSaved
    }

    private func outcomeAfterFailedQueueWrite(of message: Message) -> InboundAcceptance {
        outcomeAfterFailedSave(storedIds: Self.storedMessageIds(at: pendingMidTurnFileURL), of: message)
    }

    /// The ids of the messages a store's file holds right now: empty when
    /// the file does not exist, nil when it exists and cannot be read or
    /// decoded. Reads only; the ids are all it decodes.
    static func storedMessageIds(at url: URL) -> Set<UUID>? {
        struct Stored: Decodable { let id: UUID }
        var st = stat()
        if lstat(url.path, &st) != 0 { return errno == ENOENT ? [] : nil }
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([Stored].self, from: data) else { return nil }
        return Set(stored.map(\.id))
    }

    /// Transcribe an inbound voice note that the transport has already
    /// stored at `audioURL`, with the provider the caller resolved before it
    /// fetched the file. Transport-neutral: a failure comes back as the
    /// notice the sender must be told; sending it is the transport's.
    func transcribeInboundVoice(at audioURL: URL, provider transcriptionProvider: VoiceTranscriptionProvider) async -> InboundVoiceResult {
        let transcription: String?
        var transcriptionFailureReason: String?
        switch transcriptionProvider {
        case .openAI:
            let transcriptionRoute = MediaRouting.transcription
            let apiKey = transcriptionRoute.key
            guard !apiKey.isEmpty else {
                self.error = "No key for voice transcription. Add an OpenRouter or OpenAI key in briglia menu (Voice & images)."
                statusMessage = "No voice transcription key"
                return .failed(notice: "⚠️ I couldn't process your voice message: no key for voice transcription is set up (add an OpenRouter or OpenAI key in briglia menu, Voice & images). Type the message as text, or add a key.")
            }
            do {
                transcription = try await OpenAITranscriptionService.shared.transcribeAudioFile(url: audioURL, apiKey: apiKey, prompt: TranscriptionVocabulary.chatHint(), endpoint: .init(transcriptionRoute))
            } catch {
                transcription = nil
                transcriptionFailureReason = error.localizedDescription
            }
        case .local:
            guard WhisperKitService.shared.isModelReady else {
                self.error = "Voice model not ready. Please download it in Settings."
                statusMessage = "Voice model not ready"
                return .failed(notice: "⚠️ I couldn't process your voice message: local transcription isn't available in Briglia CLI — switch to OpenAI transcription (run `briglia setup`, step 2), or type the message as text.")
            }
            transcription = await WhisperKitService.shared.transcribeAudioFile(url: audioURL)
        }

        if let transcription {
            return .transcribed(transcription)
        } else {
            self.error = "Failed to transcribe audio"
            statusMessage = "Transcription failed"
            return .failed(notice: "⚠️ I couldn't transcribe your voice message (\(transcriptionFailureReason ?? "transcription failed")). Try again, or type it as text.")
        }
    }

    /// Hold an inbound message while history is unreadable: append to the
    /// mid-turn queue and mirror it to disk (the queue file is kept, and only
    /// recovered, once history loads — `recoverPersistedMidTurnMessages`).
    /// No wake is fired (there is no run), nothing touches history or the
    /// active-turn marker. Returns false (and rolls back) if the mirror
    /// write fails.
    func holdInboundWhileHistoryUnreadable(_ message: Message) -> Bool {
        // The queue file may hold messages acknowledged by an earlier
        // process: merge it first, and never replace a file that cannot be
        // read (the caller then refuses / leaves the update unconfirmed).
        guard hydrateHeldQueueFromDisk() else {
            print("[ConversationManager] Refusing to hold a new message: the held-message queue file can't be read (\(heldQueueFileProblem ?? "unknown")) — it is kept as is")
            return false
        }
        if pendingMidTurnMessages.contains(where: { $0.id == message.id }) { return true }
        let before = pendingMidTurnMessages
        pendingMidTurnMessages.append(message)
        guard persistPendingMidTurnQueue() || submissionLanded(message, queued: true) else {
            // Atomic write: the file still holds `before` unless the
            // failure came after the rename — rewrite it to be sure. Every
            // earlier entry stays in memory and on disk.
            pendingMidTurnMessages = before
            if message.submission == nil { _ = persistPendingMidTurnQueue() }
            return false
        }
        print("[ConversationManager] Held inbound message (history unreadable) — \(pendingMidTurnMessages.count) waiting for history to load")
        statusMessage = "Message held — conversation history can't be read"
        return true
    }

    /// Result-only callers have no room calls or active request view.
    @discardableResult
    func deliverMidTurnMessages(into results: inout [ToolResultMessage],
                                backgroundStatus: HarnessBackgroundStatus? = nil) -> UInt64? {
        var history: [Message] = []
        return deliverMidTurnMessages(into: &results, calls: [], requestHistory: &history,
                                     backgroundStatus: backgroundStatus)
    }

    /// Drain queued mid-turn user messages before the next LLM call. The
    /// drained messages are appended to conversation history at this moment —
    /// they land just before the turn's final assistant message, matching what
    /// the model actually saw. Attachments can't ride inline mid-turn, so the
    /// envelope lists their absolute paths for read_file.
    /// Returns the highest wake generation whose message reached durable
    /// history in this drain (the caller consumes the wake up to it), or nil
    /// when nothing was delivered.
    func deliverMidTurnMessages(into results: inout [ToolResultMessage], calls: [ToolCall],
                                requestHistory: inout [Message],
                                backgroundStatus: HarnessBackgroundStatus?) -> UInt64? {
        guard !pendingMidTurnMessages.isEmpty, let host = results.last?.toolCallId else { return nil }
        guard !pendingMidTurnMessages.contains(where: { $0.roomDelivery != nil }) else { return nil }
        let queued = pendingMidTurnMessages
        let delivered: Bool
        if MidTurnDelivery.typedAnnotationsEnabled {
            delivered = deliverMidTurnMessagesTyped(into: &results, backgroundStatus: backgroundStatus)
        } else {
            // A room call can disappear from the very next request. Decide
            // by the host call's identity while we still have the real queue,
            // independent of peer presence or anything in the result text.
            let roomHost = calls.contains { $0.id == host && $0.function.name == "room" }
            delivered = deliverMidTurnMessagesLegacy(into: &results, roomHost: roomHost,
                                                       requestHistory: &requestHistory, backgroundStatus: backgroundStatus)
        }
        guard delivered else { return nil }
        return noteAppendedToHistory(queued)
    }

    /// Typed mid-turn delivery: peek the queue, build a
    /// validated batch annotation with a fresh per-delivery nonce, and only
    /// then commit — append history (id-deduplicated for redelivery after an
    /// aborted request), clear the queue, attach the annotation to the final
    /// tool result. Construction failure (RNG, validation) fails closed: no
    /// annotation is emitted and the messages stay queued for a later
    /// boundary. The marker itself is rendered exclusively at the provider
    /// serialization boundary — never appended to `content`.
    @discardableResult
    private func deliverMidTurnMessagesTyped(into results: inout [ToolResultMessage],
                                             backgroundStatus: HarnessBackgroundStatus? = nil) -> Bool {
        let drained = pendingMidTurnMessages  // peek — do not clear yet

        guard let built = MidTurnDrainSupport.buildBatchAnnotation(
            for: drained,
            imagesDirectory: imagesDirectory,
            documentsDirectory: documentsDirectory
        ) else {
            statusMessage = "Mid-turn delivery deferred (will retry at the next boundary)"
            return false  // fail closed: queue and its durable mirror stay untouched
        }
        // The wake note (§3.11): harness status of work still running,
        // rendered after and outside the direct-user block.
        let annotation = built.withBackgroundStatus(backgroundStatus)
        // (Experimental phone channel, S7 correction round 3, Codex R4:
        // the phone messages of the batch join the turn's record before
        // they are delivered; when the marker cannot record them the batch
        // stays queued for a later boundary.)
        guard recordJoiningPhoneQuestions(drained) else {
            statusMessage = "Mid-turn delivery deferred (the turn's record could not be saved)"
            return false
        }

        pendingMidTurnMessages.removeAll()
        defer { persistPendingMidTurnQueue() }  // after saveConversation below

        for message in drained {
            // Id-dedup: a batch requeued after an aborted request already has
            // its history copy from the first attempt.
            if !messages.contains(where: { $0.id == message.id }) {
                messages.append(message)
            }
            if let origin = message.originChannel {
                lastMidTurnUserAddress = origin
            }
            DebugTelemetry.log(
                .info,
                summary: "delivered mid-turn msg to model (typed annotation)",
                detail: String(message.content.prefix(200))
            )
        }
        guard saveConversation() else {
            pendingMidTurnMessages = drained + pendingMidTurnMessages
            statusMessage = "Mid-turn history could not be saved; delivery remains pending"
            return false
        }

        results[results.count - 1].harnessAnnotations.append(annotation)
        inFlightMidTurnBatch = InFlightMidTurnBatch(nonce: annotation.deliveryNonce, messages: drained)
        return true
    }

    /// Legacy delivery — reachable only through the rollback flag
    /// (BRIGLIA_MIDTURN_TYPED_ANNOTATIONS=0 / ada.midturnLegacyDelivery). Restores
    /// the weaker static-marker behavior documented in the plan's Phase D.
    @discardableResult
    private func deliverMidTurnMessagesLegacy(into results: inout [ToolResultMessage], roomHost: Bool,
                                              requestHistory: inout [Message],
                                              backgroundStatus: HarnessBackgroundStatus?) -> Bool {
        let drained = pendingMidTurnMessages
        // (S7 correction round 3: as in the typed delivery.)
        guard recordJoiningPhoneQuestions(drained) else {
            statusMessage = "Mid-turn delivery deferred (the turn's record could not be saved)"
            return false
        }
        pendingMidTurnMessages.removeAll()
        defer { persistPendingMidTurnQueue() }  // after saveConversation below

        for message in drained {
            if !messages.contains(where: { $0.id == message.id }) {
                messages.append(message)
            }
            if let origin = message.originChannel {
                lastMidTurnUserAddress = origin
            }
            DebugTelemetry.log(
                .info,
                summary: "delivered mid-turn msg to model (legacy)",
                detail: String(message.content.prefix(200))
            )
        }
        let saved = saveConversation()
        // Experimental phone channel: a batch with a phone's message is
        // not delivered on a history save that failed; it goes back into
        // the queue, as in the typed drain (its file is rewritten with it
        // by the deferred mirror above). Other batches: as before.
        if !saved, Self.holdsSavedCarrier(drained) {
            pendingMidTurnMessages = drained + pendingMidTurnMessages
            return false
        }

        var blocks: [String] = []
        for message in drained {
            var body = message.content
            let attachmentPaths =
                message.imageFileNames.map { imagesDirectory.appendingPathComponent($0).path }
                + message.documentFileNames.map { documentsDirectory.appendingPathComponent($0).path }
                + message.referencedImageFileNames.map { imagesDirectory.appendingPathComponent($0).path }
                + message.referencedDocumentFileNames.map { documentsDirectory.appendingPathComponent($0).path }
            if !attachmentPaths.isEmpty {
                body += "\n[Attached files (use read_file to view): \(attachmentPaths.joined(separator: ", "))]"
            }
            if roomHost {
                // Request-only, path-only copy. Keep the original in history
                // and leave the room result free of any human echo.
                guard !requestHistory.contains(where: { $0.id == message.id }) else { continue }
                requestHistory.append(Message(id: message.id, role: message.role, content: MarkerNeutralizer.escape(body),
                                              timestamp: message.timestamp, kind: message.kind))
            } else {
                blocks.append("""
                [USER MESSAGE — arrived while you were working. This is the user speaking, with the same authority as any chat message. Factor it into the current task — adjust course if it asks you to, and make sure your final reply addresses it. If it needs an answer before your work completes, reply right away with the mid_turn_message_user tool.]
                \(body)
                """)
            }
        }

        if let backgroundStatus, backgroundStatus.isValid {
            blocks.append(HarnessAnnotationRenderer.renderBackgroundStatus(backgroundStatus))
        }
        if !blocks.isEmpty {
            results[results.count - 1].content += "\n\n" + blocks.joined(separator: "\n\n")
        }
        noteJoinedUser(drained)
        return true
    }
}
