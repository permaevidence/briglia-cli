import Foundation

// Phone polish plan v9, Part B (§1.2–§1.6): a Briglia that starts with no
// usable main AI provider runs in setup mode. Telegram, the app socket, the
// phone link, the settings owner and the slash commands run; nothing that
// can call a model starts, and crash-recovery data is loaded but not
// executed. Once a provider is set (a settings commit, or a hand edit seen
// by the poll loop twice), `enterFullMode` runs the skipped steps once, in
// the order of a normal boot, in this same process.
extension ConversationManager {
    /// Selftests: every mode change.
    nonisolated(unsafe) static var runModeChangeForTesting: ((RunMode) -> Void)?
    /// Selftests: each start point that setup mode skips, named, when it is
    /// reached (the full start and `enterFullMode` name the same points).
    nonisolated(unsafe) static var startPointForTesting: ((String) -> Void)?
    /// Selftests: holds `enterFullMode` after it claimed `.starting`, at the
    /// named step ("refresh", "archive", "email", "recovery").
    nonisolated(unsafe) static var fullModeHoldForTesting: ((String) async -> Void)?
    /// Selftests: the setup replies sent (any channel).
    nonisolated(unsafe) static var setupRepliesForTesting = 0

    func startPoint(_ name: String) { Self.startPointForTesting?(name) }

    // MARK: The decision (§1.2)

    /// Startup's `configure()` confirms the mode once, after its non-model
    /// part, from the readiness it read on one snapshot: a setup-mode `init`
    /// becomes full if a provider appeared; a full `init` stays full even if
    /// readiness was lost since (no full → setup transition, §1.4). Later
    /// `configure()` calls (polling restarted in this process) keep the mode.
    func decideRunModeAtStartup(problem: String?) {
        guard !runModeDecidedAtStartup else { return }
        runModeDecidedAtStartup = true
        if let problem, runMode == .full {
            // `init` found the settings ready and ran its job pass (which may
            // hold a taken wake in memory); they stopped being ready in the
            // moment since. No full → setup transition (§1.4, Codex Part B
            // R1-2): this is the disclosed hand-edit case. The start stays
            // full, recovery runs, the backstop refuses new model requests,
            // and /status and doctor say to restart Briglia.
            print("[ConversationManager] ⚠ The AI provider settings stopped being usable during startup (\(problem)); continuing in full mode. Restart Briglia to set one up (it starts in setup mode).")
        } else if let problem {
            print(SetupModeText.startupLine)
            print("[ConversationManager] Setup mode: \(problem)")
        } else if runMode == .setup {
            // `init` found no provider and one is set now, before anything
            // started: an ordinary full start (its job pass runs in
            // startPolling as always).
            runMode = .full
        }
        runModeFileEnabled = true
        RunModeFile.write(runMode)
        ProviderReadiness.armAlerts(runMode == .full)
    }

    /// The model-capable archive block of `configure()`, as a whole: the
    /// summary read (which can run historical meta-summary maintenance) and
    /// archive recovery.
    func runArchiveStartBlock() async {
        startPoint("archiveBlock")
        let recoveryChunkSummaries = await archiveService.getPromptSummaryItems(recentConsolidatedCount: 5)
        let recoveryContext = buildSummarizationContext(
            chunkSummaries: recoveryChunkSummaries,
            currentMessages: messages
        )
        scheduleArchiveRecovery(defaultContext: recoveryContext)
    }

    /// The crash-recovery executions, in boot order, after the attachment
    /// and mid-turn queue passes: ambient triggers, the job pass, the
    /// recovered wake, the interrupted turn.
    func runStartupRecoveryExecutions() {
        startPoint("ambientTriggers")
        recoverPersistedAmbientTriggers()
        // Recovered crash-record notices that wake (§3.10.4) start their turn
        // here; a resume below then finds the run active and only clears
        // its marker (the unanswered trigger is in this turn's context).
        startPoint("jobReconcile")
        reconcileJobRecords()
        startPoint("wake")
        if let trigger = recoveredWakeTrigger, activeRunId == nil, activeProcessingTask == nil, !stopIntent.isUnknown {
            recoveredWakeTrigger = nil
            statusMessage = "Processing background task completion..."
            startActiveProcessing(for: trigger)
        }
        startPoint("resume")
        resumeInterruptedActiveTurnIfNeeded()
    }

    // MARK: Recovery data, loaded not executed (§1.2)

    /// Setup mode: the buffers a crashed process left are kept apart (never
    /// attached to a setup exchange) and written back unchanged.
    func restoreDeferredInboundBuffersForSetup() {
        guard let data = try? Data(contentsOf: pendingAttachmentsFileURL),
              let state = try? JSONDecoder().decode(PendingInboundBuffers.self, from: data),
              !state.isEmpty else { return }
        setupDeferredInbound = state
        let count = state.images.count + state.documents.count + state.referencedImages.count + state.referencedDocuments.count
        print("[ConversationManager] Setup mode: kept \(count) buffered attachment(s) / pending context for when a provider is set")
    }

    /// `enterFullMode`: the kept buffers go back in front of the ordinary
    /// ones (they are older), and the file is written from memory.
    func mergeDeferredInboundBuffers() {
        guard let deferred = setupDeferredInbound else { return }
        setupDeferredInbound = nil
        pendingImages = deferred.images.map { (fileName: $0.fileName, fileSize: $0.fileSize) } + pendingImages
        pendingDocuments = deferred.documents.map { (fileName: $0.fileName, fileSize: $0.fileSize) } + pendingDocuments
        pendingReferencedImages = deferred.referencedImages.map { (fileName: $0.fileName, fileSize: $0.fileSize) } + pendingReferencedImages
        pendingReferencedDocuments = deferred.referencedDocuments.map { (fileName: $0.fileName, fileSize: $0.fileSize) } + pendingReferencedDocuments
        pendingForwardContext = deferred.forwardContext ?? pendingForwardContext
        pendingReplyContext = deferred.replyContext ?? pendingReplyContext
        pendingAttachmentNotes = deferred.attachmentNotes + pendingAttachmentNotes
        persistPendingInboundBuffers()
    }

    /// The buffers as the file holds them: the kept set of a setup-mode
    /// start (unchanged) plus the ordinary buffers.
    func inboundBuffersForDisk(_ ordinary: PendingInboundBuffers) -> PendingInboundBuffers {
        guard let deferred = setupDeferredInbound else { return ordinary }
        return PendingInboundBuffers(
            images: deferred.images + ordinary.images,
            documents: deferred.documents + ordinary.documents,
            referencedImages: deferred.referencedImages + ordinary.referencedImages,
            referencedDocuments: deferred.referencedDocuments + ordinary.referencedDocuments,
            forwardContext: deferred.forwardContext ?? ordinary.forwardContext,
            replyContext: deferred.replyContext ?? ordinary.replyContext,
            attachmentNotes: deferred.attachmentNotes + ordinary.attachmentNotes)
    }

    /// Setup mode: the mid-turn queue file is loaded into the queue in
    /// memory (custody: every later write of the queue keeps it) and the
    /// file is kept; nothing reaches history and no turn starts.
    func loadMidTurnQueueForSetup() {
        guard hydrateHeldQueueFromDisk() else {
            showMaintenanceNotice("The file of messages you sent that I haven't answered yet can't be read (\(heldQueueFileProblem ?? "unknown")). It is kept as is; no new work starts and new messages are not accepted until it reads again.")
            return
        }
        setupLoadedMidTurnIds = Set(pendingMidTurnMessages.map(\.id))
        if !setupLoadedMidTurnIds.isEmpty {
            print("[ConversationManager] Setup mode: kept \(setupLoadedMidTurnIds.count) queued message(s) from before restart for when a provider is set")
        }
    }

    // MARK: Intake (§1.2)

    /// The inbound core's setup branch: the message is saved once, as any
    /// message is, then the fixed reply is appended and sent to the
    /// message's channel. A completed exchange; nothing starts.
    func acceptInboundInSetupMode(_ item: InboundItem, via transport: InboundTransport) -> InboundAcceptance {
        let userMessage = item.message
        messages.append(userMessage)
        let saved = saveConversation() || submissionLanded(userMessage, queued: false)
        if !saved {
            if item.requireSavedCarrier {
                messages.removeAll { $0.id == userMessage.id }
                if userMessage.submission != nil { return failedSubmission(userMessage) }
                saveConversation()
                transport.notDurablyAccepted()
                return outcomeAfterFailedSave(storedIds: Self.storedMessageIds(at: conversationFileURL), of: userMessage)
            }
            transport.notDurablyAccepted()
        }
        answerSetupExchange(to: userMessage)
        return .answeredInSetupMode(saved: saved)
    }

    /// The fixed reply, appended to history and sent to the message's
    /// channel (a phone's answer is never handed to Telegram).
    func answerSetupExchange(to userMessage: Message) {
        let text = SetupModeText.reply(phoneOn: setupTextPhoneOn)
        var answer = Message(role: .assistant, content: text)
        answer.notifyApp = userMessage.submission != nil || (userMessage.originChannel ?? replyAddress) == nil
        messages.append(answer)
        saveConversation()
        Self.setupRepliesForTesting += 1
        statusMessage = "No AI provider set up (setup mode)"
        guard let address = userMessage.originChannel ?? replyAddress, address.kind != .app else { return }
        // A retained text can finish processing before this reply runs.
        // Keep its old credentials until the send has settled.
        if address.kind == .telegram { telegramIngress += 1 }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if address.kind == .telegram { self.telegramIngress -= 1 } }
            if address.kind == .phone {
                try? await PhoneDelivery.$answeringPhone.withValue(true) { try await self.sendText(text, to: address) }
            } else {
                try? await self.sendText(text, to: address)
            }
        }
    }

    // MARK: Setup → full (§1.3)

    /// The poll loop's look for settings made ready outside a writer (a hand
    /// edit): two consecutive looks about a second apart.
    func setupModeLook() {
        guard runMode == .setup, startupRecoveryDone else { setupReadyLooks = 0; return }
        if ProviderReadiness.isReady(KeychainHelper.loadSnapshot()) {
            setupReadyLooks += 1
        } else {
            setupReadyLooks = 0
        }
        if setupReadyLooks >= 2 { scheduleFullModeEntry() }
    }

    /// Full mode, the alert open (readiness was lost after start): the poll
    /// loop's look clears it as soon as the settings are ready again, without
    /// waiting for the next model request (Codex Part B R1 note).
    func fullModeReadinessLook() {
        guard runMode == .full, ProviderReadiness.alertIsOpen,
              ProviderReadiness.isReady(KeychainHelper.loadSnapshot()) else { return }
        ProviderReadiness.noteReadinessReturned()
    }

    /// After a settings commit returned (the writer's `afterRelease`, never
    /// while the token is held), and from the poll loop's look.
    func scheduleFullModeEntry() {
        guard runMode == .setup, startupRecoveryDone, fullModeEntryTask == nil else { return }
        fullModeEntryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.enterFullMode()
            self.fullModeEntryTask = nil
        }
    }

    /// Why the switch may not start now (it is tried again at the next
    /// look), or nil. Synchronous: evaluated together with the `.starting`
    /// claim, with no await between them.
    func fullModeAdmissionRefusal(stored: [String: String]) -> String? {
        if runMode != .setup { return "not in setup mode" }
        if !startupRecoveryDone || !isPolling { return "startup not finished" }
        if let problem = ProviderReadiness.problem(stored: stored) { return "not ready: \(problem)" }
        if archiveExitPending || phoneExitPending { return "a restart or an update is pending" }
        if admissionPaused { return "admission is paused for an update" }
        if upgradeParkedFor != nil { return "parked for an update" }
        if let barrier = UpgradeBarrier.current(.live), barrier.isActive { return "an update is in progress" }
        if let writer = settingsWriterStorage {
            if writer.gate.admissionClosedReason != nil { return "settings admission is closed" }
            if writer.gate.isHeld { return "a settings change is in progress" }
        }
        // (Codex R2-1, R3) work admitted by the choke point finishes first;
        // the poll loop's next look retries.
        if switchSensitiveWork > 0 { return "a command or another change is in progress" }
        if isRestoringMind { return "a memory replacement holds the restore gate" }
        if stalledConfirmUpdateId != nil { return "storage problems" }
        return nil
    }

    // MARK: The switch's one admission (Codex Part B R2-1, R3)

    /// The single choke point between the setup → full switch and every
    /// entry that can write durable state (settings, job and charge records,
    /// stop markers, bots and the assistant registry, recovery state) and is
    /// not already held against the switch by the settings token or the
    /// restore gate. Called synchronously, before the entry's first write and
    /// before its first suspension: refused while `.starting`; otherwise the
    /// work is counted until `endSwitchSensitive()`. `enterFullMode` does not
    /// start while the count is non-zero, and it checks its admission and
    /// claims `.starting` with no suspension point in between, so admitted
    /// work and the switch never overlap, in either order (the inventory is in
    /// docs/review/PHONE_POLISH_PARTB_IMPL_CODEX_REQUEST_ROUND4_2026-12-01.md).
    func beginSwitchSensitive() -> Bool {
        guard runMode != .starting else { return false }
        switchSensitiveWork += 1
        Self.switchSensitiveWorkForTesting = switchSensitiveWork
        return true
    }

    func endSwitchSensitive() {
        switchSensitiveWork = max(0, switchSensitiveWork - 1)
        Self.switchSensitiveWorkForTesting = switchSensitiveWork
    }

    /// Selftests: holds `/status` just before its spend line.
    nonisolated(unsafe) static var statusBeforeSpendHookForTesting: (@MainActor () async -> Void)?

    /// Selftests: the count, readable from a fake transport (any thread).
    nonisolated(unsafe) static var switchSensitiveWorkForTesting = 0

    /// Runs once: claims `.starting`, refreshes the service credentials,
    /// then runs the steps setup mode skipped in the order of a normal boot,
    /// and sets `.full` once the recovery executions took their records.
    /// Returns whether it ran.
    @discardableResult
    func enterFullMode() async -> Bool {
        let stored = KeychainHelper.loadSnapshot()
        if let why = fullModeAdmissionRefusal(stored: stored) {
            if runMode == .setup { print("[ConversationManager] Setup mode: full mode not started yet (\(why))") }
            return false
        }
        runMode = .starting
        print("[ConversationManager] An AI provider is set: starting Briglia's AI work (full mode)")
        // First the credentials (a key added by hand reaches every service
        // that caches it before any resumed work uses it).
        if let hold = Self.fullModeHoldForTesting { await hold("refresh") }
        await refreshServiceCredentials(force: true)
        // Then the skipped steps, in the order of the normal boot.
        if let hold = Self.fullModeHoldForTesting { await hold("archive") }
        await runArchiveStartBlock()
        if let hold = Self.fullModeHoldForTesting { await hold("email") }
        startPoint("email")
        await startEmailProvider()
        startPoint("upgradePreset")
        startUpgradePresetPass()
        if let hold = Self.fullModeHoldForTesting { await hold("recovery") }
        // The crash-recovery executions, no await from here to `.full`.
        startPoint("attachments")
        mergeDeferredInboundBuffers()
        startPoint("midTurnQueue")
        // The entries the setup start loaded go back to the file's custody
        // (it still holds them): the ordinary pass admits them to history.
        let loaded = setupLoadedMidTurnIds
        setupLoadedMidTurnIds = []
        if !loaded.isEmpty, historyLoadFailure == nil {
            pendingMidTurnMessages.removeAll { loaded.contains($0.id) }
        }
        recoverPersistedMidTurnMessages()
        runStartupRecoveryExecutions()
        runMode = .full
        setupReadyLooks = 0
        print("[ConversationManager] Full mode: Briglia's AI work has started")
        statusMessage = "Listening..."
        // Waiting settings and a present phone read their state again; the
        // summary-retention pass refused during the switch runs now.
        kickSettingsApply()
        scheduleSummaryRetentionIdlePass()
        sendPhoneStateChanged()
        return true
    }

    // MARK: Surfaces (§1.6)

    /// Whether the setup-mode texts mention the app (PHONE_MENU_DEFAULT_ON_PLAN
    /// §3.2): the switch on in this process and a phone known to be paired.
    /// A key or an open pairing code is not a paired phone; a list that is
    /// not known is not one either.
    var setupTextPhoneOn: Bool {
        guard PhoneExperiment.isEnabled(), let phones = pairedPhoneEntries() else { return false }
        return !phones.isEmpty
    }

    /// `/status`'s first line(s), or nil in an ordinary full mode.
    func runModeStatusLines() -> [String]? {
        switch runMode {
        case .setup:
            return [SetupModeText.statusSetupLine(phoneOn: setupTextPhoneOn)]
        case .starting:
            return ["⏳ An AI provider was just set: Briglia is starting its AI work."]
        case .full:
            guard !ProviderReadiness.isReady(KeychainHelper.loadSnapshot()) else { return nil }
            return ["⚠️ " + SetupModeText.notReadyNowEN, SetupModeText.notReadyNowIT]
        }
    }

    /// `/deleteuserdata`'s added ChatGPT line (§1.4), or nil.
    nonisolated static func chatGPTWipeLine(chatgptWasActive: Bool, onSIWC: Bool,
                                            outcome: SubscriptionSharing.WipeOutcome, after: [String: String]) -> String? {
        SetupModeText.wipeLine(chatgptWasActive: chatgptWasActive, onSIWC: onSIWC, outcome: outcome, after: after)
    }

    static let startingRefusal = "⏳ Briglia is starting its AI work (an AI provider was just set) — try again in a moment."
}
