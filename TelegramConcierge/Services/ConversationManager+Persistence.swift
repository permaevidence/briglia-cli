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


    /// Process new Gmail emails (Gmail API version of processNewEmails)

    // MARK: - Persistence
    
    func loadConversation(clearWhenMissing: Bool = false) {
        do {
            // Only confirmed absence permits starting an empty conversation
            // after import. A failed stat must keep the write guard in place.
            let exists = mindHistorySwapInProgress
                ? try AssistantRoom.Disk.exists(conversationFileURL)
                : FileManager.default.fileExists(atPath: conversationFileURL.path)
            guard exists else {
                if clearWhenMissing { messages = [] }
                committedMessages = []
                noteHistoryLoaded()
                noteSummaryHistoryReplaced()
                return
            }
            let data = try Data(contentsOf: conversationFileURL)
            messages = try JSONDecoder().decode([Message].self, from: data)
            try recoverRoomTransfer(historyBytes: data)
            // What is on disk, before any load-time cleanup below (a failed
            // cleanup save leaves the disk content as the committed view).
            committedMessages = messages
            messages = RoomConversation.identifyingOutcomes(messages)
            noteHistoryLoaded()
            var dirty = false
            // Cleanup old compact tool logs from previous runs to keep context lean.
            if pruneOldToolLogMessages() > 0 { dirty = true }
            if migrateLegacyReasoningProvenance() > 0 { dirty = true }
            // Canonical-message check (MIDTURN_NONCE_PLAN §5): persisted or
            // Mind-imported annotations that reference no genuine top-level
            // HUMAN message (.userText; id + content + attachment basenames)
            // are dropped, and kept ones are rebuilt from canonical data and
            // the current storage directories — a syntactically valid orphan
            // must never render as the user, and supplied paths never survive.
            let sanitized = MidTurnDrainSupport.sanitizeOrphanAnnotations(
                in: &messages,
                imagesDirectory: imagesDirectory,
                documentsDirectory: documentsDirectory
            )
            if sanitized.changed {
                // Re-save on ANY mutation — drops AND normalization-only
                // rebuilds. Otherwise supplied paths replaced in memory would
                // survive in conversation.json and leak into Mind exports or
                // a downgraded build (Codex round-3).
                print("[ConversationManager] sanitized harness annotations (\(sanitized.dropped) dropped, canonical reconstruction applied)")
                dirty = true
            }
            if dirty { saveConversation() }
            noteSummaryHistoryReplaced()
        } catch {
            print("Failed to load conversation: \(error)")
            noteHistoryUnreadable(error)
            if mindHistorySwapInProgress {
                messages = []
                committedMessages = []
            }
        }
    }

    /// History replaced (startup load, Mind import, wipe): the idle pass's
    /// attempt caches belong to the old history; the next pass also scans
    /// stub snapshots for completeness.
    private func noteSummaryHistoryReplaced() {
        summaryRestoreAttempts = []
        summaryStubRepairUnsupported = []
        summaryRetentionScanPending = true
        scheduleSummaryRetentionIdlePass()
    }

    /// A successful load (or a known-absent file) ends any unreadable-history
    /// episode; the all-clear is sent only if the user was alerted.
    private func noteHistoryLoaded() {
        // The imported view is installed. Load-time migrations may now save it.
        mindHistorySwapInProgress = false
        let wasFailing = historyLoadFailure != nil
        historyLoadFailure = nil
        historyHoldNoticeSent = false
        // The held-message file's state is independent of history (1a
        // round 6): a history load never clears `heldQueueFileProblem`.
        if wasFailing { print("[ConversationManager] Conversation history readable again") }
        Task { await MaintenanceAlertCenter.shared.reportSuccess(.conversationHistory) }
    }

    /// Fail closed (§3.10.2): the file is kept byte-for-byte for repair and
    /// the committed view is marked invalid rather than empty.
    private func noteHistoryUnreadable(_ error: Error) {
        let reason = error.localizedDescription
        historyLoadFailure = reason
        showMaintenanceNotice("Conversation history could not be read (\(reason)); it is preserved and nothing will overwrite it.")
        Task { await MaintenanceAlertCenter.shared.reportFailure(.conversationHistory, error: reason, deterministic: false) }
    }

    /// The only way history bytes reach disk: refused while the existing
    /// file could not be loaded, so an unreadable history is never replaced.
    func writeHistoryFile(_ data: Data, stagingRoomTransfer: Bool = false) throws {
        guard !mindHistorySwapInProgress else { throw HistoryUnreadable(reason: "Mind import in progress") }
        if let historyLoadFailure { throw HistoryUnreadable(reason: historyLoadFailure) }
        try roomHistory?.flushCommit()
        try Self.historyWriteFaultForTesting?()
        try PrivateStorage.writeAtomically(data, to: conversationFileURL)
        try Self.historyPostWriteFaultForTesting?()
        if !stagingRoomTransfer, let history = roomHistory, case .history? = history.unconfirmedWrite {
            try history.store.acknowledge()
            history.unconfirmedWrite = nil
        }
    }

    /// Requalify pre-v0.1.28 reasoning provenance (bare model ids) for
    /// records matching the currently configured model — see
    /// OpenRouterService.requalifiedLegacyProvenance for the attribution
    /// rule and its ONE-SHOT first-launch gate. Without this, a whole
    /// pre-upgrade conversation downgrades to reasoning-note form at once
    /// (live on two machines 2026-08-16). Bare records that don't qualify
    /// on that first launch stay unattributed forever → note path.
    private func migrateLegacyReasoningProvenance() -> Int {
        var migrated = 0
        for index in messages.indices {
            guard let bare = messages[index].finalReasoningModel, !bare.contains("#"),
                  let qualified = OpenRouterService.requalifiedLegacyProvenance(bareModelId: bare)
            else { continue }
            messages[index].finalReasoningModel = qualified
            migrated += 1
        }
        return migrated
    }
    
    /// Returns whether the write actually reached disk — callers persisting
    /// an inbound message consult this to decide if the Telegram update may
    /// be acknowledged (an unacknowledged update re-delivers after restart).
    @discardableResult
    func saveConversation() -> Bool {
        do {
            let data = try JSONEncoder().encode(messages)
            // Atomic so a Mind export copying this file mid-save can never
            // capture a torn JSON.
            try writeHistoryFile(data)
            noteDurableSave()
            return true
        } catch {
            print("Failed to save conversation: \(error)")
            return false
        }
    }

    /// After every successful history save (mid-turn early wake §3.10.2):
    /// everything in `messages` is now durable. Acknowledge completion
    /// notices whose messages were carried, and certify crash records whose
    /// typed bindings reached durable history (a certificate is only a cache
    /// of that search; a failed write changes nothing unsafe).
    func noteDurableSave() {
        committedMessages = messages
        resolveRoundDeliveries()
        let durableAcks = pendingCompletionAcks.filter { lastSavedMessageIDs.contains($0.key) }
        if !durableAcks.isEmpty {
            for id in durableAcks.keys { pendingCompletionAcks.removeValue(forKey: id) }
            let jobs = Set(durableAcks.values)
            Task { await BackgroundProcessRegistry.shared.acknowledgeDelivered(jobUUIDs: jobs) }
            do {
                try DetachedJobStore.mutate("delivered") { records in
                    for i in records.indices where jobs.contains(records[i].jobId) && records[i].completion == .owed {
                        records[i].completion = .delivered
                        records[i].deliveredAt = Date()
                    }
                    records.removeAll { $0.isSettled }
                }
            } catch {
                // Startup reconciliation finds the notice in history by its
                // id and settles the record then.
                print("[ConversationManager] Could not mark delivered crash records: \(error.localizedDescription)")
            }
        }
        let durableSubagentAcks = pendingSubagentAcks.filter { lastSavedMessageIDs.contains($0.key) }
        if !durableSubagentAcks.isEmpty {
            for id in durableSubagentAcks.keys { pendingSubagentAcks.removeValue(forKey: id) }
            let messageIds = Set(durableSubagentAcks.keys)
            Task { await SubagentBackgroundRegistry.shared.acknowledgeDelivered(messageIds: messageIds) }
            let jobs = Set(durableSubagentAcks.values.compactMap { $0 })
            if !jobs.isEmpty {
                do {
                    try DetachedJobStore.mutate("delivered") { records in
                        for i in records.indices where jobs.contains(records[i].jobId) && records[i].completion == .owed {
                            records[i].completion = .delivered
                            records[i].deliveredAt = Date()
                        }
                        records.removeAll { $0.isSettled }
                    }
                } catch {
                    print("[ConversationManager] Could not mark delivered subagent records: \(error.localizedDescription)")
                }
            }
        }
        certifyDurableBindings()
    }

    /// Runtime certification (§3.12 commit protocol step 2) with monotonic
    /// upgrades (Codex V7 gate 1): a durable `receiptObserved` settles the
    /// job — its notice is withdrawn from the registry and nothing is owed —
    /// even when an earlier `moved` was already certified. Only bound
    /// outcomes are acted on here; `absent`/`unverifiable` belong to the
    /// startup pass (a live job's notice is still in the registry).
    private func certifyDurableBindings() {
        guard FileManager.default.fileExists(atPath: DetachedJobStore.fileURL.path),
              let records = try? DetachedJobStore.load(), records.contains(where: { $0.completion == .owed }) else { return }
        var upgrades: [UUID: OutcomeBinding.Kind] = [:]
        for record in records where record.completion == .owed {
            if case .bound(let kind) = SettlementEvidence.locate(record, history: committedMessages),
               Self.certificateRank(kind) > Self.certificateRank(record.certifiedKind) {
                upgrades[record.jobId] = kind
            }
        }
        guard !upgrades.isEmpty else { return }
        let observed = Set(upgrades.filter { $0.value == .receiptObserved }.keys)
        if !observed.isEmpty {
            Task { await BackgroundProcessRegistry.shared.acknowledgeDelivered(jobUUIDs: observed) }
        }
        do {
            try DetachedJobStore.mutate("certify") { records in
                for i in records.indices {
                    guard let kind = upgrades[records[i].jobId] else { continue }
                    records[i].certifiedKind = kind
                    records[i].certifiedAt = Date()
                    // A durable receipt (bash) or real result (a subagent
                    // that finished while its detach was being committed)
                    // settles the job: nothing is owed.
                    if kind == .receiptObserved || kind == .real { records[i].completion = .notOwed }
                }
                records.removeAll { $0.isSettled }
            }
        } catch {
            // Nothing unsafe: every later decision searches durable evidence.
            print("[ConversationManager] Certificate write failed (evidence stays in history): \(error.localizedDescription)")
        }
    }

    static func certificateRank(_ kind: OutcomeBinding.Kind?) -> Int {
        switch kind {
        case .receiptObserved?: return 3
        case .real?: return 2
        case .moved?: return 1
        default: return 0
        }
    }

    /// Mirrors the in-progress turn's salvage buffer to disk after every
    /// mutation, so a hard crash or force-quit mid-turn cannot lose completed
    /// tool rounds. Cleared once the turn's outcome (success, error, or
    /// cancellation) has been written to conversation.json.
    ///
    /// Checked and owner-scoped (round delivery v3 §2.5, Codex acceptance
    /// check 2): returns whether this run's rounds reached the recovery file.
    /// A run whose ownership passed to a newer run (a /stop, then a new
    /// message) never overwrites or clears that run's file; a failed write
    /// is recorded per run instead of only logged. No delivery is ever
    /// acknowledged on the strength of this file: only saved history counts
    /// (a newer run may clear the file before the stopped run's outcome is
    /// saved).
    @discardableResult
    func persistTurnSalvage(_ interactions: [ToolInteraction], runId: UUID) -> Bool {
        guard activeRunId == nil || activeRunId == runId else {
            salvageWritesRefusedForOwnership += 1
            print("[ConversationManager] Turn salvage not written: a newer turn owns the recovery file")
            return false
        }
        if var checkpoint = activeTurnCheckpoints[runId], checkpoint.isEnvelope {
            checkpoint.retainedInteractions = interactions
            do { try writeTurnCheckpoint(checkpoint); return true }
            catch { checkpointWriteFailure = "Checkpoint write failed: \(error.localizedDescription)"; return false }
        }
        guard !interactions.isEmpty else {
            clearTurnSalvageFile()
            return true
        }
        do {
            try Self.plainSalvageFaultForTesting?()
            let data = try JSONEncoder().encode(interactions)
            try PrivateStorage.writeAtomically(data, to: turnSalvageFileURL)
            turnSalvageWriteFailedRuns.remove(runId)
            return true
        } catch {
            turnSalvageWriteFailedRuns.insert(runId)
            print("[ConversationManager] Failed to persist turn salvage: \(error)")
            return false
        }
    }

    func clearTurnSalvageFile() {
        do {
            if FileManager.default.fileExists(atPath: turnSalvageFileURL.path) {
                try FileManager.default.removeItem(at: turnSalvageFileURL)
                try PrivateStorage.fsyncDirectory(turnSalvageFileURL.deletingLastPathComponent().path)
            }
            recoveryBlocked = false
        } catch { showMaintenanceNotice("Could not clear committed turn checkpoint: \(error.localizedDescription)") }
    }

    /// Turn-outcome clear for `runActiveProcessing`. /stop nils `activeRunId`
    /// immediately, so a follow-up turn can start (and write its own mirror)
    /// while the cancelled run is still unwinding — an unconditional clear
    /// from the old run would delete the new run's crash protection. Only
    /// clear while no newer run owns the file.
    func clearTurnSalvageFile(ifStillOwnedBy runId: UUID) {
        guard activeRunId == nil || activeRunId == runId else { return }
        clearTurnSalvageFile()
    }

    /// A turn_salvage.json left on disk means the previous process died
    /// mid-turn before any outcome reached conversation.json. Convert it into
    /// the same salvaged-work message the cancellation and error paths
    /// produce, so the next turn's prompt replays the completed rounds.
    func recoverInterruptedTurnSalvageIfNeeded() {
        let unpublished = activeTurnCheckpoints.values.filter { $0.pendingRecovery }
        if !unpublished.isEmpty {
            guard activeRunId == nil else { return }
            for checkpoint in unpublished {
                do {
                    try writeTurnCheckpoint(checkpoint)
                    recoverTurnCheckpoint(try JSONEncoder().encode(checkpoint))
                    guard !recoveryBlocked else { return }
                    activeTurnCheckpoints.removeValue(forKey: checkpoint.runID)
                } catch {
                    activeTurnCheckpoints[checkpoint.runID] = checkpoint
                    recoveryBlocked = true
                    showMaintenanceNotice("Unpublished turn work remains in memory: \(error.localizedDescription). Free storage and retry before restarting.")
                    return
                }
            }
            return
        }
        let data: Data
        do {
            guard let stored = try TurnCheckpointStore.read(turnSalvageFileURL) else { return }
            data = stored
        } catch {
            recoveryBlocked = true; showMaintenanceNotice("Turn recovery preserved: \(error.localizedDescription)"); return
        }
        if data.first(where: { ![9, 10, 13, 32].contains($0) }) == 123 {
            recoverTurnCheckpoint(data)
            return
        }
        guard let interactions = try? JSONDecoder().decode([ToolInteraction].self, from: data) else {
            recoveryBlocked = true
            showMaintenanceNotice("Invalid turn recovery file preserved; repair it before another turn")
            return
        }
        if interactions.isEmpty { clearTurnSalvageFile(); return }
        if interactions.reduce(0, { $0 + ActiveTurnBudget.round($1) }) > ActiveTurnBudget(maximum: configuredMaxContextTokens()).inputCeiling {
            var checkpoint = TurnCheckpoint(runID: UUID(), taskMessageID: messages.last(where: { $0.role == .user })?.id ?? UUID())
            checkpoint.retainedInteractions = interactions; checkpoint.pendingRecovery = true
            do {
                try writeTurnCheckpoint(checkpoint)
                recoverTurnCheckpoint(try JSONEncoder().encode(checkpoint))
            } catch { recoveryBlocked = true; showMaintenanceNotice("Oversized legacy recovery preserved: \(error.localizedDescription)") }
            return
        }
        // A crash in the window between saveConversation() and
        // clearTurnSalvageFile() leaves a file whose content already reached
        // history on the turn's final message — re-appending it would
        // duplicate the turn. Tool-call IDs are unique per call, so matching
        // ID sequences means the same interactions.
        let recoveredCallIds = interactions.flatMap { $0.assistantMessage.toolCalls.map(\.id) }
        let replay = RoomDelivery.recovering(interactions, over: messages)
        let batches = interactions.flatMap { $0.results.compactMap(\.roomDelivery) }
        let alreadySaved: Bool
        if batches.isEmpty {
            alreadySaved = messages.last?.toolInteractions.flatMap { $0.assistantMessage.toolCalls.map(\.id) } == recoveredCallIds
        } else {
            // A later reply can now follow the saved round. Require matching
            // peers on the same turn before discarding the whole checkpoint.
            alreadySaved = messages.contains { message in
                message.role == .assistant &&
                message.toolInteractions.flatMap { $0.assistantMessage.toolCalls.map(\.id) } == recoveredCallIds &&
                batches.allSatisfy { $0.missing(in: [message]).isEmpty }
            }
        }
        if alreadySaved {
            if saveConversation() { clearTurnSalvageFile() }
            print("[ConversationManager] Turn salvage already present in history; skipping recovery")
            return
        }
        let recovered = Message(
            role: .assistant,
            content: "⛔ Work interrupted by shutdown after \(interactions.count) operation\(interactions.count == 1 ? "" : "s").",
            toolInteractions: replay
        )
        messages.append(recovered)
        let recoveredSaved = saveConversation()
        if recoveredSaved { clearTurnSalvageFile() } else { recoveryBlocked = true }
        print("[ConversationManager] Recovered \(interactions.count) tool interaction(s) from a turn interrupted by app termination")
    }

    func loadContextUsageSnapshot(clearWhenMissing: Bool = false) {
        guard FileManager.default.fileExists(atPath: contextUsageFileURL.path) else {
            guard clearWhenMissing else { return }
            isRestoringContextUsageSnapshot = true
            lastPromptTokens = nil
            lastCompletionTokens = nil
            isRestoringContextUsageSnapshot = false
            return
        }

        do {
            let data = try Data(contentsOf: contextUsageFileURL)
            let snapshot = try JSONDecoder().decode(ContextUsageSnapshot.self, from: data)
            isRestoringContextUsageSnapshot = true
            lastPromptRenderKey = snapshot.effectiveRenderKey
            lastPromptTokens = snapshot.lastPromptTokens
            lastCompletionTokens = snapshot.lastCompletionTokens
            isRestoringContextUsageSnapshot = false
        } catch {
            isRestoringContextUsageSnapshot = false
            print("Failed to load context usage snapshot: \(error)")
        }
    }

    func saveContextUsageSnapshot() {
        guard !isRestoringContextUsageSnapshot else { return }

        do {
            let snapshot = ContextUsageSnapshot(
                lastPromptTokens: lastPromptTokens,
                lastCompletionTokens: lastCompletionTokens,
                updatedAt: Date(),
                lastPromptRenderKey: lastPromptTokens == nil ? nil : lastPromptRenderKey
            )
            let data = try JSONEncoder().encode(snapshot)
            try PrivateStorage.writeAtomically(data, to: contextUsageFileURL)
        } catch {
            print("Failed to save context usage snapshot: \(error)")
        }
    }
    
    func clearConversation() {
        messages = []
        summaryRestoreAttempts = []
        summaryStubRepairUnsupported = []
        pendingMidTurnMessages.removeAll()
        unresolvedSubmissions.removeAll()
        inFlightMidTurnBatch = nil
        persistPendingMidTurnQueue()
        lastPromptTokens = nil
        lastCompletionTokens = nil
        saveConversation()
        
        // Also clear images
        try? FileManager.default.removeItem(at: imagesDirectory)
        try? PrivateStorage.ensureDirectory(imagesDirectory)
        try? FileManager.default.removeItem(at: toolAttachmentsDirectory)
        try? PrivateStorage.ensureDirectory(toolAttachmentsDirectory)
    }
    
    /// Delete all memory: conversation, chunks, summaries, user context,
    /// user name, reminders/watchers, files ledger, todos, subagent session
    /// histories, logs, and tool-output/spill artifacts. Background work is
    /// stopped FIRST so nothing repopulates the wiped conversation
    /// afterward (Codex review, 2026-08-20). Keeps: credentials, provider
    /// profiles, settings, skills, channel pairing — and Google-side
    /// Calendar/Contacts, which hold no local Briglia data.
    ///
    /// Returns the failures the wipe could observe (file removals, secret
    /// deletes, the conversation save). Service-internal clears (archives,
    /// ledger, todos, sessions) remain best-effort — they swallow their own
    /// I/O errors today; surfacing those would mean changing each service's
    /// contract.
    /// Restart the active provider's email poller after an ABORTED wipe: the
    /// quiescence steps stopped it, and "nothing was deleted" must also mean
    /// "nothing stays silently broken until the next app restart".
    private func restartEmailPollingAfterAbortedWipe() async {
        // Phone polish §1.2: the email provider starts only in full mode.
        guard runMode != .setup else { return }
        switch EmailCalendarProvider.current {
        case .agentmail:
            await AgentMailService.shared.startBackgroundPoll()
        case .none:
            break
        }
    }

    func deleteAllMemory() async -> [String] {
        var failures: [String] = []
        // 0-pre. Settings lifecycle (KEYLESS_WEB_AND_LIVE_MENU plan B.4b):
        //     close settings admission (new commits refused with this
        //     operation's text), settle the queued writers, cancel a writer
        //     still in its write-free wait, then hold the commit token for
        //     the whole wipe.
        let settingsToken = await beginSettingsLifecycle(reason: "Briglia is deleting its memory; nothing was saved — try again afterwards.")
        defer { endSettingsLifecycle(settingsToken, reopen: true) }

        // 0a. Gate intake for the whole wipe: the Mind-restore flag idles
        //     the poll loop (no reminder dispatch, no completion injection,
        //     no buffer persists) and makes the app composer refuse — the
        //     same barrier a restore uses so nothing writes state mid-swap.
        //     The handler verified idleness; this re-checks atomically.
        // Experimental phone channel (plan §11.5, stage S7): the wipe
        // raises the phone link's wipe generation at its commit point
        // below, so it does not wait for a phone's unconfirmed message any
        // more (what the phone sends again under the old generation is
        // refused as stale). It refuses here, before anything is
        // cancelled, only when the link's files are not known: the
        // generation could not be raised. Nil whenever no phone link runs.
        if let why = phoneWipeRefusal() {
            return ["ABORTED: \(why) — nothing was deleted"]
        }
        guard beginMindRestore() else {
            return ["ABORTED: a turn or memory maintenance became active — nothing was deleted; try again"]
        }
        replacingChatHistory = true
        defer {
            replacingChatHistory = replacementRecoveryHeld
            endMindRestore()
        }
        // Paused polling can still be returning from a control reply,
        // and a replay can be suspended in a download before a turn exists.
        // Drain both even on solo installs. Only this poll's own wipe is
        // exempt, never a concurrent terminal or app command.
        let ownIngress = Self.telegramWipeOwner == ObjectIdentifier(self) ? 1 : 0
        let deadline = ProcessInfo.processInfo.systemUptime + (Self.admissionDrainSecondsForTesting ?? 35)
        while telegramIngress > ownIngress {
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else {
                return ["ABORTED: a Telegram message is still being received — nothing was deleted"]
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !isTurnActive, activeProcessingTask == nil, stalledConfirmUpdateId == nil else {
            return ["ABORTED: a reply or message save is in progress — nothing was deleted"]
        }
        // The gate is up: a phone's text is not stored from here on. One
        // that was already inside the assistant is waited for (bounded);
        // the wipe does not go on over it.
        if let why = await phoneLinkQuietForReplacement(timeoutSeconds: Self.phoneWipeQuietSecondsForTesting ?? 10) {
            return ["ABORTED: \(why) — nothing was deleted; try again in a moment"]
        }
        // The replacement lock's exclusive side in every mode (plan B.8):
        // a standalone writer still preparing (setup-api, the wizard) is
        // waited for, bounded; one that starts later waits for us.
        if let why = await acquireReplacementLockEveryMode() {
            return ["ABORTED: \(why) — nothing was deleted; try again in a moment"]
        }

        let wipeOwner: AssistantRoom.ID?
        do {
            try MindRoomReplacement.requireReady()
            wipeOwner = try MindRoomMemory.local()?.owner
            _ = try AssistantRoom.Disk.exists(StoragePaths.dataRoot.appendingPathComponent("archive"), directory: true)
        } catch {
            return ["ABORTED: cannot verify room storage or registration — nothing was deleted. Check storage and restart Briglia."]
        }

        if let why = await quiesceSubscriptionLogin(timeoutSeconds: 10) {
            return ["ABORTED: \(why) — nothing was deleted"]
        }

        // 0a-bis. Several assistants (owner decision 2026-10-29, Codex
        //     stage-3 rounds 6–9): refuse — before anything is cancelled or
        //     deleted — while background work or an open claim scope could
        //     still need this assistant's file claims. Checked again below,
        //     after the last suspending quiescence step.
        if let why = await multiAssistantBusyRefusal() {
            return ["ABORTED: " + why]
        }

        // 0b. Quiesce background work — cancelling is not enough (Codex
        //     round 2): a cancelled subagent still runs to its commit point
        //     and could re-persist its session or queue a completion AFTER
        //     the wipe. Wait for actual exit, bounded — and if quiescence
        //     cannot be obtained, ABORT before anything is deleted (Codex
        //     round 3): proceeding would leave a live producer that
        //     repopulates memory the moment the gate lifts. Nothing has
        //     been erased at either abort point; the cancelled background
        //     work is the only side effect.
        let unquiesced = await SubagentBackgroundRegistry.shared.cancelAllAndQuiesce(timeoutSeconds: 10)
        guard unquiesced.isEmpty else {
            return ["ABORTED: background subagents still shutting down after 10s (\(unquiesced.joined(separator: ", "))) — nothing was deleted; try again in a minute"]
        }

        // 0c. In-flight scripted watcher checks run in untracked tasks and
        //     write FireOutbox records (or the in-memory fallback queue)
        //     when they finish — wait them out, and ABORT if one is stuck:
        //     a check finishing after the wipe would mint a stale fire.
        let watcherDeadline = Date().addingTimeInterval(10)
        while !watcherChecksInFlight.isEmpty && Date() < watcherDeadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard watcherChecksInFlight.isEmpty else {
            return ["ABORTED: \(watcherChecksInFlight.count) watcher check(s) still running after 10s — nothing was deleted; try again in a minute"]
        }

        // 0c-bis. Triage runs (Codex, 2026-08-27 — the CLI shared Ada.app's
        //     gap): detached Tasks NOT owned by SubagentBackgroundRegistry,
        //     so step 0b missed them. One resuming after the wipe would
        //     persist FireOutbox verdicts, session bindings, and telemetry
        //     for watchers that no longer exist. No cancellation handle
        //     exists — bounded wait or abort, before 0d so the abort needs
        //     no poller restart.
        guard await awaitTriageRunsQuiesced(timeoutSeconds: triageQuiesceTimeoutForTesting ?? 10) else {
            return ["ABORTED: \(triageRunsInFlight.count) watcher triage run(s) still in flight — nothing was deleted; try again in a minute"]
        }

        // 0c-ter. Pending tool charges (mid-turn early wake §3.6.4): the wipe
        //     keeps spend totals, so every charge held in a crash record (or
        //     only in memory) is recorded in the charge ledger BEFORE the
        //     records are deleted — or the wipe aborts with nothing deleted.
        if let why = ToolChargeLedger.settleAllBeforeReplacingHistory() {
            return ["ABORTED: pending spend couldn't be saved (\(why)) — nothing was deleted; fix it with `briglia doctor` and try again"]
        }

        // 0d. Quiesce the AgentMail poller BEFORE the last abort point and
        //     BEFORE the buffer clears below: cancelling is not quiescence
        //     here either — the actor is reentrant, so a tick suspended in a
        //     network await (or in the email handler, which the restore gate
        //     now refuses) resumes later. resetForWipe bumps the poll
        //     generation (all late commits are discarded), then deadline-
        //     polls an in-flight tick counter; if genuine quiescence isn't
        //     reached, ABORT with nothing deleted (Codex round 8). The
        //     final reloadAfterMindRestore restarts the poller cleanly.
        guard await AgentMailService.shared.resetForWipe() else {
            // The abort must not leave proactive email notifications silently
            // dead until the next app restart (Codex round 9): restart the
            // poller before reporting. startBackgroundPoll mints a fresh
            // generation (the stuck tick stays refused), the handler
            // installed at startup survives resetForWipe, and the preserved
            // checkpoint file (<48h) restores watermark + drain cursors over
            // the anti-flood seed.
            await restartEmailPollingAfterAbortedWipe()
            return ["ABORTED: an AgentMail poll tick is still in flight after 10s — nothing was deleted, and email polling was restarted; try again in a minute"]
        }

        // 0d-bis. The refusal again, at the destructive step: work started
        //     while the wipe was suspended above refuses too. The gate has
        //     been up since 0a, admitted input drained at the first check
        //     (S3-R10-1) and no startup was in progress (S3-R11-1); a startup
        //     that begins later holds its crash recovery until the gate drops.
        if let hook = Self.wipeBeforeSecondBackgroundCheckForTesting { await hook() }
        if let why = await multiAssistantBusyRefusal() {
            await restartEmailPollingAfterAbortedWipe()
            return ["ABORTED: " + why]
        }
        if let hook = Self.wipeAfterFinalCheckForTesting { await hook() }

        // Experimental phone channel: the quiet question again, at the last
        // point before anything is marked. The steps above suspend (for
        // seconds, when background work has to end), and a text that a
        // relay delivers meanwhile is handed to the assistant by a task of
        // the phone link's host: with the gate up it is answered at once
        // and not stored, but until that task has run the host is busy and
        // would refuse the commit below, after the replacement marker has
        // moved. From this look to the commit nothing suspends, so the
        // commit cannot be refused for a text. Nil, with nothing awaited,
        // whenever no phone link runs or it is quiet.
        if let why = await phoneLinkQuietForReplacement(timeoutSeconds: Self.phoneWipeQuietSecondsForTesting ?? 10) {
            await restartEmailPollingAfterAbortedWipe()
            return ["ABORTED: \(why) — nothing was deleted; try again in a moment"]
        }

        guard !AssistantProfile.isDefault || UpgradeIntentStore.live.sameDataRoot else {
            await restartEmailPollingAfterAbortedWipe()
            return ["ABORTED: Briglia's data folder changed. Restart Briglia before deleting again."]
        }
        // The replacement epoch advances durably BEFORE the first
        // destructive step (plan B.8): a change prepared before the wipe
        // can never be committed after it.
        let mediaEpoch = try? ReplacementEpoch.read()
        // A throw after the marker's rename leaves the waiting files of the
        // earlier epoch: they are not restamped here (the safe side; Codex
        // S10 round 2, disclosed).
        do { try ChatEpochs.advance(.preparingWipe(wipeOwner)) } catch {
            ChatEpochs.aborted(from: mediaEpoch)
            await restartEmailPollingAfterAbortedWipe()
            return ["ABORTED: the replacement marker couldn't be saved (\(error)) — nothing was deleted"]
        }
        // Experimental phone channel (plan §11.5): the phone link's wipe
        // generation is raised, durably, before anything is deleted, and
        // this is the last point at which the wipe can still abort. From
        // here on a phone's text of before is refused as stale, whatever
        // happens to this process. Startup finishes a committed wipe.
        // For default, pending-wipe spans this call.
        // Without phone files the update generation itself commits it.
        switch commitReplacementWipe() {
        case .done(let note):
            if let note { failures.append(note) }
        case .refused(let why):
            ChatEpochs.aborted(from: mediaEpoch)
            restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)
            await restartEmailPollingAfterAbortedWipe()
            return ["ABORTED: \(why) — nothing was deleted"]
        case .notKnown(let why, let canRetry):
            ChatEpochs.aborted(from: mediaEpoch)
            telegramBacklogEpoch &+= 1
            await telegramService.forgetBacklog()
            // No restamp: the phone wipe may have committed (its save failed
            // and could not be read back), so the waiting files stay of the
            // earlier epoch and never become messages or join a later text
            // (Codex S10 round 2). The safe side; their bytes stay on disk.
            await restartEmailPollingAfterAbortedWipe()
            let retry = canRetry ? "; run /deleteuserdata again" : ""
            return ["ABORTED: \(why). Nothing else was deleted\(retry)"]
        }
        telegramBacklogEpoch &+= 1
        await telegramService.forgetBacklog()
        if let hook = Self.wipeAfterPhoneCommitForTesting { await hook() }
        ChatEpochs.checkpoint?("backlog")

        return await finishCommittedWipe(owner: wipeOwner, notes: failures)
    }

    /// The commit witness stays in place through every step. On a second
    /// interruption we repeat this same cleanup without asking phones again.
    func finishCommittedWipe(owner wipeOwner: AssistantRoom.ID?, notes: [String] = [], startup: Bool = false) async -> [String] {
        var failures = notes
        func removeAndRecreate(_ dir: URL, label: String) {
            if let failure = UserDataWipe.remove(dir.path, label: label) { failures.append(failure) }
            try? PrivateStorage.ensureDirectory(dir)
        }
        func deleteSecret(_ key: String, label: String) {
            do { try KeychainHelper.delete(key: key) }
            catch { failures.append("\(label): \(error.localizedDescription)") }
        }

        // The wipe has committed. Invalidate the very actor that issued
        // pre-wipe sessions, including any suspended model completion.
        let history = roomHistory ?? RoomHistory(archive: archiveService)
        roomHistory = history
        var recoveryCleared = true
        do { try history.wipe() }
        catch { failures.append("private room archive could not be erased — retry /deleteuserdata") }
        ChatEpochs.checkpoint?("room-archive")
        do {
            let room = try MindRoomMemory.local()
            guard room?.owner == wipeOwner else { throw MindRoomMemory.Problem.wrongOwner }
            if let room, try AssistantRoom.Disk.exists(room.disk.root, directory: true) { try room.wipe() }
        } catch {
            // Another assistant can be using the room. That is reported, it
            // must not keep this one from starting.
            failures.append("room cleanup incomplete — shared text, private history or waiting messages may remain. Retry /deleteuserdata")
        }

        ChatEpochs.checkpoint?("room")
        // Past the last abort point: only now discard the cancelled
        // subagents' queued results — an abort above must leave them
        // deliverable, or "nothing was deleted" would be a lie
        // (Codex round 4).
        _ = await SubagentBackgroundRegistry.shared.drainCompletions()

        // 0e. Purge bash jobs: kill everything and drop registry state —
        //     the already-queued completion notices must die too. A job
        //     still stopping after the join limit is kept and reported
        //     rather than silently dropped (with several assistants the
        //     refusal above means there is none).
        let bashPurge = await BackgroundProcessRegistry.shared.purgeAllForWipeReporting()
        if bashPurge.retained > 0 {
            failures.append("\(bashPurge.retained) background command(s) were still stopping after 60 s and were kept; run /deleteuserdata again in a minute to clear them")
        }

        ChatEpochs.checkpoint?("jobs")
        // 0f. Clear every inbound/outbound buffer that could re-persist or
        //     resurface old content: captionless-media attachment buffers
        //     (the poll loop mirrors them back to disk), forward/reply
        //     context, the /continue tail of the last long reply, and
        //     parked undeliverable replies. Ordered AFTER poller quiescence
        //     (0d) so no suspended email handler can re-enqueue into the
        //     ambient queue after this clear (Codex round 8).
        pendingImages.removeAll()
        pendingDocuments.removeAll()
        pendingReferencedImages.removeAll()
        pendingReferencedDocuments.removeAll()
        pendingForwardContext = nil
        pendingReplyContext = nil
        pendingAttachmentNotes.removeAll()
        // (Phone polish §1.2: the buffers a setup-mode start kept, and the
        // queue entries it loaded, go with the rest.)
        setupDeferredInbound = nil
        setupLoadedMidTurnIds = []
        persistPendingInboundBuffers()
        // (Phone channel stage S10) the files of a phone that waited for
        // their text: their files are deleted with the rest.
        if let problem = discardPhoneMediaAfterReplacement() { failures.append(problem) }
        setPendingContinuation(nil)
        parkedOutbound.removeAll()
        retireVisibilityNoticesForWipe()
        ChatEpochs.checkpoint?("buffers")
        // Update notice (§5.6): under its lock, bump the notice generation
        // (a check or send in progress cannot write back), then delete the
        // derived state. An explicit /upgradecheck off survives.
        // Machine-level notice state (MULTI_ASSISTANT_PLAN §5.5) is wiped
        // only by default and only while no extra assistant exists.
        if AssistantProfile.isDefault && !AssistantRegistry.exists() {
            do { try UpdateNoticeStore.wipeDerivedState(paths: .live, now: Date()) }
            catch { failures.append("update notice state: \(error.localizedDescription)") }
        }
        pendingAmbientTriggers.removeAll()
        _ = persistPendingAmbientTriggers()
        pendingWatcherFireMessages.removeAll()
        pendingUserNameProposal = nil
        pendingMindImport = nil
        ToolExecutor.clearPendingToolOutputs()
        // Rendered pages of user PDFs must not outlive the wipe in memory.
        RenderedPDFPageCache.shared.removeAll()
        ModelImageCache.shared.removeAll()
        CacheDiagnostics.reset()
        // Several assistants (§11): this assistant's own board entry,
        // notices and claims (idle: no edit is reserved). Nothing with one.
        // The refusal above found no open claim scope and no live job or
        // subagent, with admission closed since; the synchronous open-scope
        // test is kept as a belt (Codex stage-3 round 10).
        if MultiAssistant.context() != nil || AssistantRegistry.presence() != .absent {
            AssistantBoard.removeFiles(profile: AssistantProfile.selectedName, includeClaims: false)
            BoardWriter.shared.reset()
            if !ClaimScopes.shared.hasOpenScopes {
                try? FileManager.default.removeItem(at: MultiAssistant.Paths.live.claimsFile(AssistantProfile.selectedName))
            }
        }

        // Quiescence passed: an explicit wipe also discards unpublished
        // recovery held in memory, so no later retry can resurrect old work.
        activeTurnCheckpoints.removeAll(); checkpointWriteFailure = nil
        pendingCompactionCalibration = nil; recoveryBlocked = false
        ChatEpochs.checkpoint?("board")

        // 1. Clear conversation and images; verify the empty conversation
        //    actually reached disk (clearConversation's own save is silent),
        //    and re-remove the media directories with CHECKED deletion —
        //    clearConversation's own removals are try? and could silently
        //    leave files behind.
        // An explicit wipe is the reset path for an unreadable history: the
        // user asked for it to be replaced.
        if historyLoadFailure != nil {
            historyLoadFailure = nil
            Task { await MaintenanceAlertCenter.shared.reportSuccess(.conversationHistory) }
        }
        midTurnQueueFileLeadsMemory = false
        setHeldQueueProblem(nil)  // explicit discard: the user asked for it
        clearConversation()
        let saved = saveConversation()
        if !saved { failures.append("conversation file: write failed") }
        ChatEpochs.checkpoint?("conversation")
        removeAndRecreate(imagesDirectory, label: "images directory")
        removeAndRecreate(toolAttachmentsDirectory, label: "tool attachments directory")
        ChatEpochs.checkpoint?("images")
        for (url, label) in [(turnSalvageFileURL, "turn salvage file"),
                             (pendingAttachmentsFileURL, "pending attachments file"),
                             (pendingMidTurnFileURL, "mid-turn queue file"),
                             (pendingAmbientFileURL, "ambient-trigger queue file"),
                             (pendingContinuationFileURL, "pending continuation file"),
                             (activeTurnMarkerFileURL, "active-turn marker")] {
            if let f = UserDataWipe.remove(url.path, label: label) { failures.append(f) }
        }

        ChatEpochs.checkpoint?("queue")
        // Shared ChatGPT login (§25.6): never-multi unchanged; with several
        // assistants only the last sharer signs the machine store out.
        // (Phone polish §1.4: the route ChatGPT was active on, read first.)
        let storedBeforeChatGPTStep = KeychainHelper.loadSnapshot()
        let chatgptWasActive = storedBeforeChatGPTStep[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.chatgpt.rawValue
        let chatgptOnSIWC = ChatGPTRoute.isSIWCSelected(stored: storedBeforeChatGPTStep)
        let chatgptWipe = await SubscriptionSharing.wipe()
        failures.append(contentsOf: chatgptWipe.failures)
        for note in chatgptWipe.notes { print("[deleteuserdata] \(note)") }
        lastWipeNotes = chatgptWipe.notes
        // Phone polish §1.4: one added line when ChatGPT was the active
        // provider and its step reported no failure; the kind follows the
        // settings the wipe leaves, the words what the step actually did.
        if let line = Self.chatGPTWipeLine(chatgptWasActive: chatgptWasActive, onSIWC: chatgptOnSIWC,
                                           outcome: chatgptWipe.outcome, after: KeychainHelper.loadSnapshot()) {
            print("[deleteuserdata] \(line)")
            lastWipeNotes.append(line)
        }

        ChatEpochs.checkpoint?("subscription")
        if let failure = UserDataWipe.remove(PruneArchiveStore.root.path, label: "conversation snapshots") { failures.append(failure) }

        ChatEpochs.checkpoint?("snapshots")
        // 2. Clear all archived chunks (a finished-but-uncommitted
        //    background archive of the old history is discarded first).
        await invalidateArchiveJobForReplacedHistory()
        // BGPRUNE{ A-GEN1
        if backgroundPruneEngaged {
            backgroundPruneHistoryReplaced()
        }
        // }BGPRUNE
        failures += await archiveService.clearAllArchives()
        ChatEpochs.checkpoint?("archive-index")

        // 3. Clear all reminders (also clears the trigger spool, fire
        //    outbox, watcher scripts/state, and pinned-session refs).
        await ReminderService.shared.clearAllReminders()
        ChatEpochs.checkpoint?("reminders")

        // 4. Clear user context from the secret store
        deleteSecret(KeychainHelper.userContextKey, label: "user context")
        deleteSecret(KeychainHelper.structuredUserContextKey, label: "structured user context")
        ChatEpochs.checkpoint?("context")

        // 5. Clear documents directory
        removeAndRecreate(documentsDirectory, label: "documents directory")
        ChatEpochs.checkpoint?("documents")

        // 6. Clear file descriptions and text-only vision proxy cache.
        await FileDescriptionService.shared.clearAll()
        await VisionPreprocessorCache.shared.clearAll()
        ChatEpochs.checkpoint?("cache")

        // 7. Clear files ledger (history of every file the agent has touched).
        await FilesLedger.shared.clearAll()
        ChatEpochs.checkpoint?("ledger")

        // 8. Clear persistent todo list.
        await TodoStore.shared.clearAll()
        ChatEpochs.checkpoint?("todos")

        // 9. Clear all subagent session histories (full transcripts + spend).
        await SubagentSessionRegistry.shared.removeAll()
        ChatEpochs.checkpoint?("sessions")

        // 10. Clear the stored user name. Ada.app's button historically
        // treated the name as a setting and kept it; the /deleteuserdata
        // contract (owner, 2026-08-20) is total amnesia about the person,
        // so the name goes too. (The assistant's own name stays — that's
        // configuration, not user data.)
        deleteSecret(KeychainHelper.userNameKey, label: "stored user name")
        ChatEpochs.checkpoint?("name")

        // Email credentials (user decision, 2026-08-22): a handoff wipe must
        // sever email ACCESS too — AgentMail key + inbox address (and any
        // leftover copy of the retired gws OAuth client) go, and the provider
        // resets to an explicit "none". The poller is already quiescent
        // (step 0d, abort-guarded). Briglia no longer runs or touches gws
        // (removed 2026-10-24); the warning text tells the user how to sign
        // it out when ~/.config/gws exists. The frozen system-prompt context
        // is cleared too — it holds pre-wipe inbox snippets that would
        // otherwise survive until the next day-roll.
        // Several assistants (§5.6, Codex stage-2 R4): the inbox removal is a
        // registry transaction; the poller is already quiescent, so it is
        // released right after the wipe.
        do {
            let ticket = try IdentityChange.begin(kind: .inbox, rawValue: nil, mode: .assistant)
            var wipeFailures: [String] = []
            do {
                try ticket.commit {
                    wipeFailures = EmailCredentialWipe.execute()
                }
                ticket.finish()
            } catch { ticket.abort(); wipeFailures.append("email reservation: \(error)") }
            failures.append(contentsOf: wipeFailures)
        } catch {
            failures.append("email removal refused: \(error)")
        }
        frozenEmailContext = nil
        frozenCalendarContext = nil
        ChatEpochs.checkpoint?("email")

        // 11. Web-pipeline log (search queries) + temp tool-output dir
        //     (truncated outputs and bash spill files).
        failures.append(contentsOf: UserDataWipe.wipeSharedArtifacts())
        ChatEpochs.checkpoint?("logs")

        // 12. Checked deletion of every remaining user-data state file the
        //     Mind exporter classifies as user data (+ git checkpoint refs
        //     and the reminders file the service-level clear rewrote as
        //     []). Directory-level removal catches orphaned or corrupt
        //     entries the service-level clears can miss — clearAllArchives
        //     only walks its index, removeAll only successfully-loaded
        //     sessions. The projects folder is deliberately KEPT: it holds
        //     work product (sites, code), not memory.
        for name in ["context_usage.json", "contacts.json", "calendar.json",
                     "reminders.json", "reminder-notices.json",
                     "files_ledger.json", "files_ledger.json.tmp",
                     "documents_last_opened.json", "todos.json", "git_checkpoints.json",
                     "agentmail_poll_state.json"] {
            if let f = UserDataWipe.remove(appFolder.appendingPathComponent(name).path, label: name) {
                if name == "reminders.json" || name == "reminder-notices.json" { recoveryCleared = false }
                failures.append(f)
            }
        }
        // Recovery copies the per-entry reminder loader set aside (0.2.63):
        // user data.
        failures.append(contentsOf: ReminderService.removeRecoveryFilesForWipe(in: appFolder))
        // Session affinity (harness state, plan §5/§9): the file and every
        // quarantined sibling, deleted under affinity.lock with a checked
        // directory fsync; the next start mints a new salt and main ID.
        do { try ResponsesUsageStore().clearForWipe() }
        catch { failures.append("Could not clear Responses cache statistics") }
        failures.append(contentsOf: SessionAffinity.deleteForUserDataWipe())
        // The conversation search ID (KEYLESS_WEB plan A.5): a new
        // conversation starts, so free search gets a new ID on first use.
        do { try ParallelSessionStore.discard() }
        catch { failures.append("Could not delete the free-search session file") }
        // GPT patch-form rejections (GPT_APPLY_PATCH_PLAN §5.6, §11): route
        // facts recorded while this user used Briglia; the switch survives.
        do { try GPTPatchFormStore.shared.deleteAll() }
        catch { failures.append("Could not delete the patch-form record (\(GPTPatchFormStore.fileURL.path))") }
        // Waiting settings changes (plan B.5): deleted (secret-bearing).
        do { try SettingsPendingStore.remove() }
        catch { failures.append("Could not delete the waiting settings changes (\(SettingsPendingStore.url.path))") }
        ChatEpochs.checkpoint?("state")
        // Mid-turn early wake state (crash records, /stop marker, snapshot
        // settlement evidence) — harness state about the wiped history.
        for (url, label) in [(DetachedJobStore.fileURL, "background-job crash records"),
                             (StopMarkerStore.fileURL, "stop marker"),
                             (SettlementEvidence.directory(), "snapshot settlement evidence")] {
            if let f = UserDataWipe.remove(url.path, label: label) { failures.append(f) }
        }
        stoppedJobIds.removeAll(); stopEntries.removeAll(); stoppedSubagentHandles.removeAll()
        stopIntent = .none; pendingCompletionAcks.removeAll(); pendingSubagentAcks.removeAll(); recoveredWakeTrigger = nil
        midTurnGeneration.removeAll(); roundDeliveryReservations.removeAll(); roundDeliveryRecordRetries.removeAll()
        ChatEpochs.checkpoint?("stop")
        for (dir, label) in [
            (appFolder.appendingPathComponent("archive", isDirectory: true), "archive directory"),
            (appFolder.appendingPathComponent("subagent_sessions", isDirectory: true), "subagent sessions directory"),
            // Web researcher report files (WEB_SUBAGENT_PLAN O6, Codex R1a
            // review N2): derived from the user's questions — user data,
            // deleted like documents (projects, by contrast, are kept).
            (appFolder.appendingPathComponent("research", isDirectory: true), "research reports directory"),
            (appFolder.appendingPathComponent("trigger-events", isDirectory: true), "trigger spool directory"),
            (appFolder.appendingPathComponent("fire-outbox", isDirectory: true), "fire outbox directory"),
        ] {
            if let f = UserDataWipe.remove(dir.path, label: label) {
                failures.append(f)
                recoveryCleared = false
            }
        }
        ChatEpochs.checkpoint?("archive")
        // reminder-scripts/ is removed at directory level — that catches
        // orphaned or corrupt scripts and seen-state that clearAllReminders
        // (which walks its loaded rows) can miss — then recreated with its
        // state/ subdir, which check scripts expect to `touch` files in.
        if let f = UserDataWipe.remove(appFolder.appendingPathComponent("reminder-scripts", isDirectory: true).path,
                                       label: "reminder scripts directory") {
            failures.append(f)
        }
        try? PrivateStorage.ensureDirectory(
            appFolder.appendingPathComponent("reminder-scripts/state", isDirectory: true))

        // 13. Straggler sweep: if a watcher check outlived its 10s wait
        //     (reported above), its fire may have landed after step 3 —
        //     clear the outbox and spool once more so it can't dispatch.
        FireOutbox.removeAll()
        TriggerSpool.removeAll()
        ChatEpochs.checkpoint?("spool")

        // 14. Rehydrate every service from the now-empty disk — the same
        //     reload a Mind restore uses. This resets in-memory caches
        //     (archive index, reminder list, ledger, calendar, sessions)
        //     without requiring the recommended /restart to be honest.
        // An unremoved archive may contain unpublished parts even with
        // an empty index. Check before reload recreates the directory.
        let archiveGone = (try? AssistantRoom.Disk.exists(appFolder.appendingPathComponent("archive"), directory: true)) == false
        let removed = [pendingMidTurnFileURL, activeTurnMarkerFileURL, StopMarkerStore.fileURL,
                       turnSalvageFileURL, pendingAmbientFileURL, pendingAttachmentsFileURL,
                       pendingContinuationFileURL, DetachedJobStore.fileURL].allSatisfy {
            (try? AssistantRoom.Disk.exists($0)) == false
        }
        if saved && archiveGone && removed && recoveryCleared {
            await reloadAfterMindRestore(startup: startup)
            ChatEpochs.checkpoint?("before-settle")
            do { try ChatEpochs.committed() }
            catch {
                holdReplacementRecovery()
                failures.append(ChatEpochs.saveWarning)
            }
        } else {
            holdReplacementRecovery()
            failures.append(ChatEpochs.saveWarning)
        }

        print(failures.isEmpty
              ? "[ConversationManager] All memory deleted"
              : "[ConversationManager] Memory wipe finished with issues: \(failures.joined(separator: "; "))")
        return failures
    }
    
    /// Build a human-readable text snapshot of the full context the LLM would see.
    func buildContextSnapshot() async -> String {
        let frozenContext = await getFrozenSystemContext()
        // Read-only (§4.6): the current turn's view when one exists, else a
        // view without meta refresh or lease. Never starts or commits.
        let diagnosticView = await diagnosticArchiveView()
        let chunkSummaries = diagnosticView.items
        let totalChunkCount = diagnosticView.totalChunkCount

        await MCPAgentRouting.refreshFromRegistry()
        let allMcpTools = await MCPRegistry.shared.allToolDefinitions()
        let mainMcpTools = MCPAgentRouting.filterMcpTools(
            forAgent: "main", allTools: allMcpTools, fallbackPatterns: nil
        )
        let deferredServerNames = MCPAgentRouting.deferredServers(
            forAgent: "main", allTools: allMcpTools, fallbackPatterns: nil
        )
        let deferredSummaries = await MCPRegistry.shared.serverSummaries(for: deferredServerNames)
        let nativeTools = AvailableTools.all(
            includeWebSearch: KeylessSearchSwitch.current() != .none,
            hasDeferredMCPs: !deferredSummaries.isEmpty,
            editing: await editingConfigForEstimate()
        )
        let allTools = nativeTools + mainMcpTools

        // Composed (/keepsummaries): this diagnostic shows what the model sees.
        return await openRouterService.renderContextSnapshot(
            messages: PruneSummaryRetention.compose(messages, limit: KeepSummariesSetting.current()).messages,
            tools: allTools,
            calendarContext: frozenContext.calendar,
            emailContext: frozenContext.email,
            chunkSummaries: chunkSummaries.isEmpty ? nil : chunkSummaries,
            totalChunkCount: totalChunkCount,
            deferredMCPSummaries: deferredSummaries.isEmpty ? nil : deferredSummaries
        )
    }

    /// Reload all data from disk after Mind restore
    /// This refreshes the conversation and archive service to pick up restored data
    /// Quiescence barrier for a Mind import (ported from the Ada.app arc,
    /// Codex rounds 1–2, 2026-08-26): cancels and awaits background
    /// subagents — detached tasks the restore gate does not cover — and
    /// refuses the import if quiescence can't be reached. In-flight
    /// scripted watcher checks and watcher-triage runs are waited out too:
    /// a check finishing after the import would mint a fire for a
    /// pre-restore watcher, and a triage run would settle a pre-restore
    /// batch over restored state. Call only inside the restore gate;
    /// returns a user-facing reason on failure (nothing was mutated), nil
    /// when the import may proceed — the caller then runs
    /// discardPreImportBackgroundOutputs() before mutating anything, so
    /// outputs queued by now-quiescent producers cannot surface inside the
    /// restored Mind.
    /// Cancel pending authorization under its cross-process lock before allowing
    /// restored/deleted state to become live. Await the owner task's real exit.
    private func quiesceSubscriptionLogin(timeoutSeconds: Double) async -> String? {
        subscriptionLoginTask?.cancel()
        // Only this assistant's own pending sign-in (§25.12): another
        // assistant's sign-in to the shared login is never cancelled here.
        do { try await SubscriptionAuthStore().cancelOwnedPending() }
        catch { return "cannot cancel ChatGPT login: \(error.localizedDescription)" }
        // Sign in with ChatGPT (SIWC plan §3.1, §25.12): this process's own
        // attempts, and the store's pending marker only when this profile
        // owns it — never another assistant's sign-in.
        await SIWCActivity.shared.cancelOwned()
        do { try await SIWCStore.resolved().cancelOwnedPending(profile: AssistantProfile.selectedName) }
        catch { return "cannot cancel the ChatGPT sign-in: \((error as? SIWCError)?.message ?? error.localizedDescription)" }
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        while subscriptionLoginTask != nil && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return subscriptionLoginTask == nil ? nil : "ChatGPT login is still shutting down"
    }

    /// Selftests: runs between the wipe's two background-work checks.
    nonisolated(unsafe) static var wipeBeforeSecondBackgroundCheckForTesting: (() async -> Void)?
    /// Selftests: runs right after the wipe's final busy check, before the
    /// first destructive step (Codex stage-3 S3-R12-1).
    nonisolated(unsafe) static var wipeAfterFinalCheckForTesting: (() async -> Void)?
    /// Selftests only (experimental phone channel): runs right after the
    /// phone link's wipe generation was raised, before the first deletion
    /// (a process that ends there).
    nonisolated(unsafe) static var wipeAfterPhoneCommitForTesting: (@MainActor () async -> Void)?
    /// Selftests only: how long the wipe waits for a phone's text that is
    /// inside the assistant.
    nonisolated(unsafe) static var phoneWipeQuietSecondsForTesting: Double?

    /// Owner decision 2026-10-29 (MULTI_ASSISTANT_PLAN A2; replaces the
    /// per-path claim guards of Codex stage-3 S3-R7-1…S3-R9-1): with several
    /// assistants, `/deleteuserdata` and a Mind import refuse while any
    /// background Bash job is running, unsettled or still being stopped,
    /// any subagent run is live, or any claim scope (current, ending,
    /// pending) is still open — instead of killing that work and then
    /// deciding which claims it still needs. An open scope with no live
    /// work gets a short settling window (a turn that just ended closes in
    /// milliseconds); one that cannot close (e.g. the assistants list is
    /// unreadable or being rewritten) refuses. Nil = proceed. A never-multi
    /// install (no registry, nothing claimed) is unchanged: nil at once.
    static func multiAssistantBackgroundWorkRefusal(settleSeconds: Double = 2,
                                                    outcome: (en: String, it: String) = (" Nothing was deleted.", " Non è stato cancellato nulla.")) async -> String? {
        guard multiAssistantGateApplies else { return nil }
        let deadline = Date().addingTimeInterval(settleSeconds)
        while true {
            let bash = await BackgroundProcessRegistry.shared.unsettledEntryIds()
            let agents = await SubagentBackgroundRegistry.shared.liveRunIds()
            if bash.isEmpty && agents.isEmpty {
                await ClaimScopes.shared.tick()
                if !ClaimScopes.shared.hasOpenScopes { return nil }
                if Date() < deadline {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    continue
                }
            }
            var what: [String] = []
            if !bash.isEmpty { what.append("\(bash.count) background command(s)") }
            if !agents.isEmpty { what.append("\(agents.count) subagent(s)") }
            if what.isEmpty { what.append("file claims still in use; if this persists, /restart") }
            return busyMessage(what.joined(separator: ", "), outcome: outcome)
        }
    }

    static var multiAssistantGateApplies: Bool {
        MultiAssistant.contextOverrideForTesting != nil || AssistantRegistry.presence() != .absent
            || ClaimScopes.shared.hasOpenScopes
    }

    static func busyMessage(_ list: String, outcome: (en: String, it: String)) -> String {
        "Background jobs are still running (\(list)); stop them first (or use /stop) and try again.\(outcome.en) / Ci sono ancora lavori in background (\(list)); fermali prima (o usa /stop) e riprova.\(outcome.it)"
    }

    /// Selftests: the admitted-input drain limit, and how often it waited.
    nonisolated(unsafe) static var admissionDrainSecondsForTesting: Double?
    nonisolated(unsafe) static var admissionWaitsForTesting = 0

    /// The wipe / Mind-import refusal (owner decision 2026-10-29), called
    /// with the restore gate already raised (`beginMindRestore`). Codex
    /// stage-3 S3-R10-1: the gate stops NEW intake only — an app submission
    /// copying an attachment, or a poll tick suspended in its channel fetch,
    /// was admitted before it and can still start a turn (and its jobs)
    /// later. So, like the browser-settings barrier: let every such input
    /// leave (bounded), refuse if one started a turn, then check background
    /// work. The command running this wipe is not counted: a Telegram
    /// command runs inside the single poll tick (no command capture); a
    /// terminal/app command runs in a capture, outside any poll tick. Once
    /// this returns nil the gate stays up, so no input can be admitted
    /// until the wipe/import ends, and a startup that begins meanwhile
    /// holds its crash recovery until then (S3-R11-1).
    func multiAssistantBusyRefusal(outcome: (en: String, it: String) = (" Nothing was deleted.", " Non è stato cancellato nulla.")) async -> String? {
        // With one assistant only the creation of the second one can be in the
        // way: it copies settings from the memory being replaced.
        guard Self.multiAssistantGateApplies else { return assistantCreationRefusal(outcome: outcome) }
        let ownPoll = Self.commandCapture == nil ? min(1, browserSettingsPollIngress) : 0
        // Commands (S3-R13-1): new ones are refused at the dispatcher while
        // the gate is up; one admitted before it may still be suspended and
        // write memory when it resumes — wait for it like admitted input.
        // The handler running this wipe/import is not counted.
        let ownCommand = memoryReplacementOwnsCommand ? 1 : 0
        let deadline = ProcessInfo.processInfo.systemUptime + (Self.admissionDrainSecondsForTesting ?? 35)
        // Other Briglia processes of this profile (S3-R14-1): the exclusive
        // replacement lock, held until the gate drops. A standalone writer
        // that holds it shared (setup-api, trigger, …) is waited for like
        // admitted input; one that starts later waits for us.
        func replacementLockHeld() -> Bool? {
            if memoryReplacementLock != nil { return true }
            switch MemoryReplacementLock.tryExclusive() {
            case .acquired(let lock): memoryReplacementLock = lock; return true
            case .busy: return false
            case .failed: return nil
            }
        }
        while true {
            guard let locked = replacementLockHeld() else {
                return Self.busyMessage("the memory-operation lock cannot be taken", outcome: outcome)
            }
            let busyIngress = browserSettingsPollIngress > ownPoll || browserSettingsAppIngress > 0 || browserSettingsCommandIngress > ownCommand
            if locked && !busyIngress { break }
            Self.admissionWaitsForTesting += 1
            if ProcessInfo.processInfo.systemUptime >= deadline {
                let what = !locked ? "another Briglia command (setup or trigger) changing this assistant's settings"
                    : browserSettingsCommandIngress > ownCommand && browserSettingsPollIngress <= ownPoll && browserSettingsAppIngress == 0
                    ? "a command still running" : "a message still being received"
                return Self.busyMessage(what, outcome: outcome)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if isTurnActive || activeProcessingTask != nil {
            return Self.busyMessage("a turn that just started", outcome: outcome)
        }
        // Codex stage-3 S3-R11-1: a startup still in progress (suspended in
        // configure(), before any poll tick exists) runs crash recovery next,
        // which can resume an interrupted turn. One that begins later waits
        // for the gate before recovering (startPolling).
        if isStartingPolling && !startupHeldByRestoreGate {
            return Self.busyMessage("Briglia still starting up", outcome: outcome)
        }
        // The intake stop (owner decision 2026-10-29; Codex stage-3
        // S3-R12-1): memory maintenance that is running now — archive
        // recovery, a background archive or prune, consolidation — would
        // publish the old memory after the wipe. beginMindRestore refuses it
        // when the gate rises; this catches one that started since (a
        // startup in configure() schedules archive recovery). Nothing can
        // start one later: startup holds before configure(), recovery is
        // deferred while the gate is up, and every other start site is a
        // turn (held), a poll tick (idle) or a command that checks the gate.
        if archiveRecoveryTask != nil || !maintenanceActivities.isEmpty {
            return Self.busyMessage("memory maintenance", outcome: outcome)
        }
        if pendingManagedRotation || managedRotationInProgress {
            return Self.busyMessage("a bot token change", outcome: outcome)
        }
        if let why = assistantCreationRefusal(outcome: outcome) { return why }
        return await Self.multiAssistantBackgroundWorkRefusal(outcome: outcome)
    }

    /// Stage 4 (§28.4): an assistant being created for a /newassistant bot
    /// (it never starts while the gate is up) or changed from the menu.
    private func assistantCreationRefusal(outcome: (en: String, it: String)) -> String? {
        if managedBotCreationTask != nil || managedBotCreationOwed {
            return Self.busyMessage("a new assistant being created", outcome: outcome)
        }
        if assistantsMenuOperations > 0 {
            return Self.busyMessage("an assistant being changed from the menu", outcome: outcome)
        }
        return nil
    }

    func quiesceBackgroundWorkForMindRestore(timeoutSeconds: Double = 10) async -> String? {
        if let why = await quiesceSubscriptionLogin(timeoutSeconds: timeoutSeconds) { return why }
        // Several assistants: the same refusal as the wipe, before any
        // subagent is cancelled (owner decision 2026-10-29).
        if let why = await multiAssistantBusyRefusal(outcome: ("", "")) { return why }
        let unquiesced = await SubagentBackgroundRegistry.shared.cancelAllAndQuiesce(timeoutSeconds: timeoutSeconds)
        guard unquiesced.isEmpty else {
            return "background subagents still shutting down (\(unquiesced.joined(separator: ", ")))"
        }
        let watcherDeadline = Date().addingTimeInterval(timeoutSeconds)
        while !watcherChecksInFlight.isEmpty && Date() < watcherDeadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard watcherChecksInFlight.isEmpty else {
            return "\(watcherChecksInFlight.count) watcher check(s) still running"
        }
        // Triage runs are a third producer class: plain detached Tasks —
        // NOT owned by SubagentBackgroundRegistry — that settle batches
        // after their subagent returns, persisting FireOutbox
        // verdicts/receipts and triage-session state. One finishing after
        // the import would overwrite restored watcher or session state.
        // They hold no cancellation handle, so bounded wait is the only
        // quiescence available.
        guard await awaitTriageRunsQuiesced(timeoutSeconds: timeoutSeconds) else {
            return "\(triageRunsInFlight.count) watcher triage run(s) still in flight"
        }
        // Stage A prerequisite (§3.6.4): every pending charge recorded before
        // the point of no return — spend is not part of a Mind, and Stage B
        // discards the replaced conversation's crash records.
        if let why = ToolChargeLedger.settleAllBeforeReplacingHistory() {
            return "pending spend couldn't be saved (\(why)); fix it with `briglia doctor` and retry"
        }
        // …and again after the suspending steps above, right before the
        // import's point of no return.
        if let why = await multiAssistantBusyRefusal(outcome: ("", "")) { return why }
        return nil
    }

    /// Bounded wait for in-flight watcher-triage lanes (shared by the wipe
    /// and the Mind-import barrier). True = quiescent, safe to proceed.
    private func awaitTriageRunsQuiesced(timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !triageRunsInFlight.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return triageRunsInFlight.isEmpty
    }

    /// Point of no return for a Mind import: discard every queued OUTPUT a
    /// pre-import producer left behind, so nothing produced against the
    /// replaced state surfaces inside the restored one. Call ONLY after
    /// quiesceBackgroundWorkForMindRestore() returned nil and the import is
    /// committed — an abort must leave these deliverable.
    /// - Cancelled background subagents still queue their final result
    ///   (markCompleted); undrained, the poll loop would inject it as a
    ///   [SUBAGENT COMPLETE] turn into the restored conversation.
    /// - Background bash jobs belong to the replaced conversation — the
    ///   restored one has no record of launching them, so their completion
    ///   notices (and spill files) would be noise from a vanished context.
    ///   Purged like the wipe does, not merely drained: a job finishing
    ///   AFTER this discard would otherwise queue a fresh notice. Exception
    ///   (Codex stage-3 S3-R6-1): a job still stopping when the purge's join
    ///   limit expires is kept; its late completion notice can then reach
    ///   the restored conversation. With several assistants the import
    ///   refuses while any job is live (owner decision 2026-10-29).
    /// - A watcher check that finished during the barrier persisted a fire
    ///   (or queued an in-memory fallback message); the Mind archive carries
    ///   no outbox/spool, so pending records are pre-import by definition.
    func discardPreImportBackgroundOutputs() async {
        _ = await SubagentBackgroundRegistry.shared.drainCompletions()
        _ = await BackgroundProcessRegistry.shared.purgeAllForWipe()
        pendingWatcherFireMessages.removeAll()
        TriggerSpool.removeAll()
        FireOutbox.removeAll()
    }

    /// Full Mind-import orchestration, in the ONLY safe order (Codex round
    /// 3 on the Ada.app arc): gate → STAGE/VALIDATE (read-only; a corrupt
    /// or non-Mind archive rejects here with all current work — running
    /// subagents, bash jobs, queued outputs — intact) → quiesce producers
    /// (first destructive step: cancels subagents) → discard pre-import
    /// outputs (point of no return) → apply the staged Mind → reload.
    /// Staging must precede even the barrier, because the barrier itself
    /// destroys work; validation is the cheapest step and runs first.
    /// The archive is first copied into a PRIVATE staging file, and both
    /// the fingerprint check (the /importmind confirm pin) and the unzip
    /// run against that copy (Codex round 2, 2026-08-27): hashing and
    /// extracting the user-supplied path directly left a window where the
    /// file changes during extraction and is restored before a re-hash —
    /// both hashes pass while the staged tree came from the transient
    /// content. Hashing the copy and unzipping the same copy makes the
    /// verified bytes and the extracted bytes provably identical. A copy
    /// torn by a concurrent writer simply fails the pin and refuses.
    func performMindImport(
        from url: URL,
        quiesceTimeoutSeconds: Double = 10,
        expectedSHA256: String? = nil,
        expectedBytes: Int64? = nil
    ) async -> MindImportOutcome {
        // Settings lifecycle (KEYLESS_WEB_AND_LIVE_MENU plan B.4b): admission
        // closed, waiters settled, the commit token held for the import.
        let settingsToken = await beginSettingsLifecycle(reason: "Briglia is replacing its memory; nothing was saved — try again afterwards.")
        defer { endSettingsLifecycle(settingsToken, reopen: true) }
        // Experimental phone channel (plan §4.7 item 10), as for the wipe.
        if phoneReplacementRefusal() != nil { return .refusedGate }
        guard beginMindRestore() else { return .refusedGate }
        replacingChatHistory = true
        defer {
            replacingChatHistory = replacementRecoveryHeld
            endMindRestore()
        }

        let privateCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("mind-import-\(UUID().uuidString).mind")
        defer { try? FileManager.default.removeItem(at: privateCopy) }
        do {
            try FileManager.default.copyItem(at: url, to: privateCopy)
        } catch {
            return .rejectedArchive("Cannot read \(url.path): \(error.localizedDescription). Nothing was changed.")
        }
        if expectedSHA256 != nil || expectedBytes != nil {
            let changedMessage = "The backup file changed since you inspected it (or became unreadable) — nothing was imported. Re-run /importmind <path> to review the current file."
            guard let actual = Self.mindArchiveFingerprint(path: privateCopy.path) else {
                return .rejectedArchive(changedMessage)
            }
            if let expectedSHA256, actual.sha256 != expectedSHA256 {
                return .rejectedArchive(changedMessage)
            }
            if let expectedBytes, actual.bytes != expectedBytes {
                return .rejectedArchive(changedMessage)
            }
        }

        let staged: MindExportService.StagedMind
        do {
            staged = try await MindExportService.shared.stageMind(from: privateCopy)
        } catch {
            return .rejectedArchive(error.localizedDescription)
        }

        // Rebase + QUARANTINE the staged watcher rows IN THE STAGED FILE,
        // before anything destructive (Codex round 4, 2026-08-27): the
        // previous post-apply mutation saved fire-and-forget, so a silent
        // write failure left the archive's unpaused rows on disk — a
        // restart would then run unreviewed imported scripts. Mutating the
        // staged reminders.json with checked persistence makes the
        // quarantine part of the applied bytes; any failure here rejects
        // the archive with current data fully intact.
        let pausedWatchers: Int
        do {
            pausedWatchers = try ReminderService.prepareStagedReminders(stagedRoot: staged.tempDir)
        } catch {
            await MindExportService.shared.discardStagedMind(staged)
            return .rejectedArchive("\(error.localizedDescription) Nothing was changed.")
        }

        if let busy = await quiesceBackgroundWorkForMindRestore(timeoutSeconds: quiesceTimeoutSeconds) {
            await MindExportService.shared.discardStagedMind(staged)
            return .refusedBusy(busy)
        }
        if let busy = await acquireReplacementLockEveryMode() {
            await MindExportService.shared.discardStagedMind(staged)
            return .refusedBusy(busy)
        }
        // The replacement epoch advances durably before anything is replaced
        // (plan B.8); the waiting settings changes are discarded with it.
        // (Phone channel S10, R2: so do a phone's files that wait for their
        // text, unless the import stops before it replaces anything.)
        let mediaEpoch = try? ReplacementEpoch.read()
        mindImportNote = nil
        do {
            try ChatEpochs.advance(.preparingImport)
            try SettingsPendingStore.remove()
        } catch {
            await MindExportService.shared.discardStagedMind(staged)
            ChatEpochs.aborted(from: mediaEpoch)
            restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)
            return .failedBeforeApply("could not record the memory replacement: \(error)", affinityAdvanced: false)
        }

        // Session affinity (plan §8): the importing device's main
        // conversation gets a new ID, written after successful quiescence and
        // BEFORE anything is discarded, so a failure here aborts with the
        // old Mind intact. Failure before the rename leaves the old state;
        // failure at the directory fsync leaves the complete new state.
        do {
            try SessionAffinity.replaceMainConversationId()
        } catch let failure as SessionAffinity.WriteFailure {
            await MindExportService.shared.discardStagedMind(staged)
            ChatEpochs.aborted(from: mediaEpoch)
            restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)
            return .failedBeforeApply(failure.description, affinityAdvanced: failure.phase == .afterRename)
        } catch {
            await MindExportService.shared.discardStagedMind(staged)
            ChatEpochs.aborted(from: mediaEpoch)
            restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)
            return .failedBeforeApply("\(error)", affinityAdvanced: false)
        }
        // The imported conversation is another conversation: its first free
        // search mints a new search ID (KEYLESS_WEB plan A.5). Never exported.
        do {
            try ParallelSessionStore.discard()
        } catch {
            await MindExportService.shared.discardStagedMind(staged)
            ChatEpochs.aborted(from: mediaEpoch)
            restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)
            return .failedBeforeApply("could not discard the free-search session file: \(error)", affinityAdvanced: true)
        }

        // Stage rejects without invalidating a single session. From this
        // point through the final apply or rollback, no old writer may
        // publish into the replacement archive.
        let history = roomHistory
        let confirmedBreak = history?.pendingCommit?.breakID
        let uncertainWrite = history?.unconfirmedWrite
        history?.suspendForReplacement()
        await discardPreImportBackgroundOutputs()
        var originals: [FileHandle] = []
        defer { withExtendedLifetime(originals) {} }
        var holdsRoomUndo = false
        var warnings: [String] = []
        mindHistorySwapInProgress = true
        defer { mindHistorySwapInProgress = false }
        do {
            try ChatEpochs.beginApply(holding: &originals)
            try discardTurnRecoveryForReplacement()
            // Private runtimes (security plan v24 §7.8.1 step 10): an import
            // invalidates any AgentMail/Node/Python commit in flight.
            RuntimeSelectionStore.bumpGeneration()
            let application = try await MindExportService.shared.applyStagedMind(staged, holdRoomUndo: true)
            switch application {
            case .holdingUndo: holdsRoomUndo = true
            case .applied(let warning):
                if let warning { warnings.append(warning.message) }
            }
            // Stage B (mid-turn early wake §3.12.3): every crash record and
            // /stop entry of the replaced conversation is discarded, and the
            // imported snapshots join the legacy list (no live record can
            // predate them).
            try resetEarlyWakeStateForReplacedHistory()
            if holdsRoomUndo {
                try history?.resumeAfterReplacement()
                if let warning = try MindRoomReplacement.commit() {
                    warnings.append(warning.message)
                }
            }
        } catch {
            // A plain apply may have installed a different conversation
            // before a later file failed. Decide only after room rollback.
            archiveGeneration &+= 1
            await MindExportService.shared.discardStagedMind(staged)
            let detail = error.localizedDescription
            do {
                if holdsRoomUndo {
                    history?.suspendForReplacement()
                    try MindRoomReplacement.recover()
                }
                try MindRoomReplacement.requireReady()
            } catch {
                try? ChatEpochs.recordImport()
                try? discardImportQueue()
                holdReplacementRecovery()
                noteHistoryUnreadable(MindRoomMemory.Problem.rollback)
                return .failedApply(MindRoomMemory.Problem.rollback.localizedDescription)
            }
            if let before = try? ChatEpochs.stored(), before.keptImport {
                ChatEpochs.aborted(from: mediaEpoch)
                restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)
                do { try history?.resumeAfterRollback(confirmed: confirmedBreak, uncertain: uncertainWrite) }
                catch {
                    noteHistoryUnreadable(MindRoomMemory.Problem.rollback)
                    return .failedApply(MindRoomMemory.Problem.rollback.localizedDescription)
                }
                return .failedApply(detail)
            }
            let issues = await finishMindImport(holdsRoomUndo: false, partial: true)
            return .failedApply(([detail] + issues).joined(separator: " "))
        }
        warnings += await finishMindImport(holdsRoomUndo: holdsRoomUndo, partial: false)
        if !warnings.isEmpty {
            return .committedWithWarning(pausedWatchers: pausedWatchers, warning: warnings.joined(separator: " "))
        }
        return .success(pausedWatchers: pausedWatchers)
    }

    private func finishMindImport(holdsRoomUndo: Bool, partial: Bool) async -> [String] {
        var warnings: [String] = []
        do {
            try ChatEpochs.recordImport()
            try discardImportQueue()
            if partial { try resetEarlyWakeStateForReplacedHistory() }
        } catch {
            try? discardImportQueue()
            holdReplacementRecovery()
            return [ChatEpochs.saveWarning]
        }
        if !holdsRoomUndo {
            do { try roomHistory?.resumeAfterReplacement() }
            catch { warnings.append("The restored room archive could not be opened. Check storage and restart Briglia.") }
        }
        await reloadAfterMindRestore()
        if historyLoadFailure != nil {
            warnings.append("The restored conversation could not be read. Saves are blocked. Check storage and restart Briglia.")
        }
        // Experimental phone channel (stage S7): messages of phones that
        // came with the archive are not held by the rule for "no phone
        // link to ask". Nothing is read or written when there is none.
        releaseImportedPhoneCarriers()
        // (S7 correction round 4: a record of phone questions refers to the
        // conversation that was replaced.)
        discardPhoneRecordAfterReplacement()
        // (Stage S10) The files that waited for their text referred to the
        // folders the import replaced. (They are never read again either
        // way: their epoch is behind. A list that stays is said, not hidden.)
        mindImportNote = discardPhoneMediaAfterReplacement()
        do { try ChatEpochs.committed() }
        catch {
            holdReplacementRecovery()
            warnings.append(ChatEpochs.saveWarning)
        }
        return warnings
    }

    // Test seams for the Mind-import barrier/discard selftests. Real triage
    // lanes enter via dispatchTriageRuns and leave via runTriageLane's
    // defer; real fallback messages via the FireOutbox persist-failure path.
    func _testSetTriageLane(_ lane: String, inFlight: Bool) {
        if inFlight { triageRunsInFlight.insert(lane) } else { triageRunsInFlight.remove(lane) }
    }
    func _testSeedPendingWatcherFire() {
        pendingWatcherFireMessages.append(Message(role: .user, content: "[test fire]", kind: .reminderFired))
    }
    func _testPendingWatcherFireCount() -> Int { pendingWatcherFireMessages.count }
    func _testSetBrowserSettingsPollIngress(_ count: Int) { browserSettingsPollIngress = count }

    /// Shares the existing ingress/maintenance barrier, without cancelling work
    /// or replacing memory. Only a short mutation + service reload holds it.
    /// `ownCommandIngress`: the caller is itself a settings command body
    /// (its own counted ingress does not make Briglia busy).
    func beginBrowserSettingsMutation(ownCommandIngress: Int = 0) async -> Bool {
        // Parked for an update (MULTI_ASSISTANT_PLAN §6.4): no settings work
        // may start until the barrier ends (Codex stage-2 R2).
        guard !admissionPaused else { return false }
        // Stage 4 (§28.6 S4-P7): an assistant being created from the phone or
        // a bot token change is a producer too.
        guard subscriptionLoginTask == nil, watcherChecksInFlight.isEmpty,
              triageRunsInFlight.isEmpty, activeProcessingTask == nil,
              managedBotCreationTask == nil, !managedBotCreationOwed, !pendingManagedRotation, !managedRotationInProgress,
              assistantsMenuOperations == 0,
              browserSettingsCommandIngress <= ownCommandIngress, beginMindRestore() else { return false }
        browserSettingsMutation = true
        // An app attachment copy or Telegram long poll may have crossed its
        // ingress check before we raised the gate. Let it exit, then recheck
        // every producer. A newly started turn wins; settings returns busy.
        let deadline = ProcessInfo.processInfo.systemUptime + 35
        while browserSettingsPollIngress > 0 || browserSettingsAppIngress > 0 {
            if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline {
                endBrowserSettingsMutation(); return false
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let subagents = await SubagentBackgroundRegistry.shared.activeRunIds()
        guard subagents.isEmpty, !isTurnActive, activeProcessingTask == nil,
              watcherChecksInFlight.isEmpty, triageRunsInFlight.isEmpty,
              maintenanceActivities.isEmpty, archiveRecoveryTask == nil,
              subscriptionLoginTask == nil else {
            endBrowserSettingsMutation(); return false
        }
        return true
    }

    /// Mind import and /deleteuserdata take `MemoryReplacementLock`'s
    /// exclusive side in every mode (plan B.8); with several assistants the
    /// refusal below already did. Bounded wait; nil = held. At startup
    /// nothing took it before, however many assistants there are.
    func acquireReplacementLockEveryMode(waitSeconds: Double? = nil, startup: Bool = false) async -> String? {
        if memoryReplacementLock != nil || (!startup && Self.multiAssistantGateApplies) { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + (waitSeconds ?? Self.admissionDrainSecondsForTesting ?? 35)
        while true {
            switch MemoryReplacementLock.tryExclusive() {
            case .acquired(let lock): memoryReplacementLock = lock; return nil
            case .failed(let why): return "the memory-operation lock cannot be taken (\(why))"
            case .busy:
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    return "another Briglia command (setup or trigger) is changing this assistant's settings"
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    func endBrowserSettingsMutation() {
        browserSettingsMutation = false
        endMindRestore()
    }

    func reloadBrowserSettings() async {
        // ONE snapshot for the OpenRouter, Serper and Jina keys; the web
        // configuration is read (and versioned) HERE, before any await, so a
        // slower earlier reload can never install over it.
        let webSnapshot = KeychainHelper.loadSnapshot()
        let key = webSnapshot[KeychainHelper.openRouterApiKeyKey] ?? ""
        let webConfig = WebServiceConfig.make(openRouterKey: key,
            serperKey: webSnapshot[KeychainHelper.serperApiKeyKey] ?? "",
            jinaKey: webSnapshot[KeychainHelper.jinaApiKeyKey] ?? "")
        await openRouterService.configure(apiKey: key)
        await archiveService.configure(apiKey: key)
        await toolExecutor.install(webConfig: webConfig)
        await GeminiImageService.shared.configure(settings: webSnapshot)
        await OpenAIImageService.shared.configure(settings: webSnapshot)
        NotificationCenter.default.post(name: .adaLLMProviderDidChange, object: nil,
            userInfo: ["provider": LLMProvider.fromStoredValue(KeychainHelper.load(key: KeychainHelper.llmProviderKey)).rawValue])
        await applyEmailSettingsChange()
    }

    /// Starts the poller of the configured email provider (startup, restore,
    /// and a live settings change) and records what it was started for.
    func startEmailProvider() async {
        let state = AppliedEmailState.current
        appliedEmailState = state
        // Phone polish §1.2: the one mode-aware start of the email provider.
        // In setup mode the selection is recorded and nothing is started
        // (`enterFullMode` starts it).
        guard runMode != .setup else { return }
        // Ambient inbox + calendar awareness, routed by the email/calendar
        // provider setting: agentmail (dedicated agent inbox via REST) or
        // none (no polling, no context). The service retries + fails
        // gracefully when unconfigured, so startup never blocks on it.
        switch state.provider {
        case .agentmail:
            // One inbox per assistant (MULTI_ASSISTANT_PLAN §5.6, D9).
            if let inbox = KeychainHelper.load(key: KeychainHelper.agentMailInboxAddressKey),
               !inbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !Self.registryAllowsChannel(.inbox, value: inbox) {
                return
            }
            await AgentMailService.shared.setNewEmailHandler { [weak self] newEmails in
                // nil self = manager gone (shutdown race) → NOT durable:
                // fail-safe false holds the checkpoint so the mail redelivers
                // on the next launch instead of being silently skipped.
                guard EmailCalendarProvider.current == .agentmail else { return false }
                return await self?.processNewUnreadEmails(newEmails) ?? false
            }
            await AgentMailService.shared.startBackgroundPoll()
        case .none:
            break
        }
    }

    /// A live settings change (briglia menu / browser settings, under the
    /// settings barrier) that touched the email provider or the AgentMail
    /// account: quiesce both pollers and drop their in-memory state, forget
    /// the old account's persisted drain checkpoint when the account
    /// changed, drop the frozen inbox/agenda prompt context, then start the
    /// selected provider. No-op when nothing email-related changed, so an
    /// ordinary save doesn't reseed the pollers.
    func applyEmailSettingsChange() async {
        let current = AppliedEmailState.current
        guard current != appliedEmailState else { return }
        let previous = appliedEmailState
        lastEmailResetQuiescent = await AgentMailService.shared.resetForWipe()
        if !lastEmailResetQuiescent {
            print("[ConversationManager] WARNING: AgentMail poller not quiescent at provider change — late ticks are discarded by the generation token")
        }
        if let previous, previous.agentMailKey != current.agentMailKey || previous.inbox != current.inbox {
            // A failed removal is safe: checkpoints are account-stamped and
            // the new account never restores the old one's.
            _ = await AgentMailService.shared.discardPersistedPollState()
        }
        frozenEmailContext = nil
        frozenCalendarContext = nil
        await startEmailProvider()
        print("[ConversationManager] Email provider applied live: \(current.provider.rawValue)")
    }

    func beginMindRestore() -> Bool {
        // A first add is already using the default's state before there
        // is a registry to turn on the multi-assistant busy check.
        guard !enrollmentPending else { return false }
        // (Phone polish §1.3: never while `enterFullMode` runs.)
        guard !admissionPaused, !isRestoringMind, runMode != .starting,
              !isTurnActive, roomInFlight == nil,
              maintenanceActivities.isEmpty,
              archiveRecoveryTask == nil else { return false }
        isRestoringMind = true
        UpgradeWork.shared.changed()
        upgradeExecution?.cancel()
        upgradeDelivery?.cancel()
        cancelPendingCheck()
        return true
    }

    func endMindRestore() {
        isRestoringMind = replacementRecoveryHeld
        UpgradeWork.shared.changed()
        // Intake restarts for other Briglia processes too (S3-R14-1).
        memoryReplacementLock?.release()
        memoryReplacementLock = nil
        guard !replacementRecoveryHeld else { return }
        DirectoryIdentity.refresh()
        resumeUpgradeIntent()
        // Intake restarts (owner decision 2026-10-29): archive recovery that a
        // startup's configure() deferred under the gate runs now, against the
        // state that exists after the wipe / import (context rebuilt here).
        if archiveRecoveryDeferredByRestoreGate, runMode != .setup {
            archiveRecoveryDeferredByRestoreGate = false
            Task { @MainActor [weak self] in
                guard let self else { return }
                let items = await self.archiveService.getPromptSummaryItems(recentConsolidatedCount: 5)
                self.scheduleArchiveRecovery(defaultContext: self.buildSummarizationContext(
                    chunkSummaries: items, currentMessages: self.messages))
            }
        }
        // After a Mind import: repair stubs and restore at the next idle point.
        scheduleSummaryRetentionIdlePass()
        // Stage 4 (§28.6 S4-P3): a /newassistant creation claimed while the
        // gate was up starts now.
        startManagedBotCreationIfPossible()
    }

    /// Selftests: runs in reloadAfterMindRestore after the archive
    /// invalidation, before the conversation is reloaded (Codex S3-R13-1).
    nonisolated(unsafe) static var reloadBeforeLoadConversationForTesting: (() async -> Void)?

    func reloadAfterMindRestore(startup: Bool = false) async {
        await invalidateArchiveJobForReplacedHistory()
        if let hook = Self.reloadBeforeLoadConversationForTesting { await hook() }
        // BGPRUNE{ A-GEN2
        if backgroundPruneEngaged {
            backgroundPruneHistoryReplaced()
        }
        // }BGPRUNE
        if !startup { loadConversation(clearWhenMissing: true) }
        // The continuation buffer belongs to the replaced conversation; a
        // /continue after restore must not replay the old reply's tail.
        setPendingContinuation(nil)
        loadContextUsageSnapshot(clearWhenMissing: true)
        await archiveService.reloadFromDisk()
        await ReminderService.shared.reloadFromDisk()
        await CalendarService.shared.reloadFromDisk()
        await FilesLedger.shared.reloadFromDisk()
        await TodoStore.shared.reloadFromDisk()
        await FileDescriptionService.shared.reloadFromStorage()
        await VisionPreprocessorCache.shared.reloadFromStorage()
        // Rendered pages of the replaced Mind's documents must not survive
        // into the restored one.
        RenderedPDFPageCache.shared.removeAll()
        ModelImageCache.shared.removeAll()
        CacheDiagnostics.reset()
        // Registry reload re-hydrates pins from the restored reminders.json
        // itself (ordering above matters: reminders restored first); the
        // publish afterwards keeps ReminderService as the ongoing source of
        // truth for later mutations.
        await SubagentSessionRegistry.shared.reloadFromDisk()
        await ReminderService.shared.publishPinnedSessions()
        // Ambient email triggers belong to the replaced conversation, and
        // the AgentMail poller's live state must not survive a wipe/restore
        // (it would resurface a pre-reset backlog). Quiesce the poller FIRST,
        // then clear the ambient buffer — clearing before quiescence left a
        // window where a handler suspended mid-tick re-enqueued afterward
        // (Codex round 8; processNewUnreadEmails also refuses during the
        // restore gate). A quiescence timeout here doesn't abort — the data
        // swap already happened — but late ticks are refused by the bumped
        // generation regardless. Then restart the poller when AgentMail is
        // the active provider (fresh anti-flood seed; a surviving fresh
        // poll-state file restores normally).
        if !(await AgentMailService.shared.resetForWipe()) {
            print("[ConversationManager] WARNING: AgentMail poller not quiescent after restore reset — late ticks will be discarded by the generation token")
        }
        pendingAmbientTriggers.removeAll()
        _ = persistPendingAmbientTriggers()
        // The frozen system-prompt context belongs to the replaced
        // conversation's day — drop it so the next turn refetches under the
        // restored state instead of serving stale inbox/agenda snippets.
        frozenEmailContext = nil
        frozenCalendarContext = nil
        // (Phone polish §1.2: the email provider starts only outside setup mode.)
        if !startup, EmailCalendarProvider.current == .agentmail, runMode != .setup {
            await AgentMailService.shared.setNewEmailHandler { [weak self] newEmails in
                // nil self = manager gone (shutdown race) → NOT durable:
                // fail-safe false holds the checkpoint so the mail redelivers
                // on the next launch instead of being silently skipped.
                await self?.processNewUnreadEmails(newEmails) ?? false
            }
            await AgentMailService.shared.startBackgroundPoll()
        }
        appliedEmailState = .current
        print("[ConversationManager] Reloaded data after Mind restore")
    }
    
    // MARK: - Helpers
    
    func formattedTime() -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        return formatter.string(from: Date())
    }

    func capAssistantMessageForHistoryAndTelegram(_ text: String) -> String {
        // A reply that fits is delivered whole, and any unread tail from an
        // earlier truncated reply is dropped — the conversation has moved on,
        // and history must only contain what actually reached the user.
        guard text.utf16.count > maxAssistantMessageChars else {
            setPendingContinuation(nil)
            return text
        }
        // Reserve room for the truncation notice so visible + notice stays
        // under Telegram's 4096 UTF-16 limit.
        let (visible, remainder) = Self.splitByUTF16(text, limit: maxAssistantMessageChars - Self.continuationNoticeReserve)
        setPendingContinuation(remainder)
        print("[ConversationManager] Assistant message capped (original: \(text.utf16.count) UTF-16 units, \(remainder?.utf16.count ?? 0) pending for /continue)")
        guard let remainder else { return visible }
        return visible + Self.continuationNotice(remainingUTF16: remainder.utf16.count)
    }

    private static func continuationNotice(remainingUTF16: Int) -> String {
        "\n\n[MESSAGE TRUNCATED — \(remainingUTF16) more characters. Send /continue to receive the next part.]"
    }

    /// How much the notice at the end of a cut answer says is left (nil: no
    /// cut answer) and the text before the notice. The apps read the same
    /// notice; its wording is part of what they understand.
    nonisolated static func cutAnswer(_ text: String) -> (visible: String, left: Int, after: String)? {
        guard let start = text.range(of: "\n\n[MESSAGE TRUNCATED — ", options: .backwards),
              let end = text.range(of: " more characters. Send /continue to receive the next part.]", range: start.upperBound..<text.endIndex) else { return nil }
        let after = String(text[end.upperBound...])
        guard after.isEmpty || after == PhoneDelivery.fallbackText(""), let left = continuationCount(String(text[start.upperBound..<end.lowerBound])) else { return nil }
        return (String(text[..<start.lowerBound]), left, after)
    }

    /// The argument of `/continue <characters left>`, as a button sends it.
    nonisolated static func continuationCount(_ value: String) -> Int? {
        guard (1...9).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }), value.first != "0" else { return nil }
        return Int(value)
    }

    /// Whether a button made for `left` remaining characters still stands
    /// for the kept rest. A second tap finds a smaller rest, or none.
    func continuationIsCurrent(_ left: Int) -> Bool {
        pendingContinuationText?.utf16.count == left
    }

    nonisolated static let continuationIsOver = "The rest of that answer is no longer kept."

    /// Split a string so the head's UTF-16 length fits within `limit`
    /// (Telegram counts message length in UTF-16 code units), never breaking
    /// inside a grapheme cluster. Returns nil rest when everything fits.
    private static func splitByUTF16(_ text: String, limit: Int) -> (head: String, rest: String?) {
        guard text.utf16.count > limit else { return (text, nil) }
        var used = 0
        var endIndex = text.startIndex
        for idx in text.indices {
            let charUTF16Len = text[idx].utf16.count
            if used + charUTF16Len > limit { break }
            used += charUTF16Len
            endIndex = text.index(after: idx)
        }
        let rest = String(text[endIndex...])
        return (String(text[text.startIndex..<endIndex]), rest.isEmpty ? nil : rest)
    }

    private func setPendingContinuation(_ text: String?) {
        pendingContinuationText = text
        if let text, !text.isEmpty {
            try? PrivateStorage.writeAtomically(Data(text.utf8), to: pendingContinuationFileURL)
        } else {
            try? FileManager.default.removeItem(at: pendingContinuationFileURL)
        }
    }

    func loadPendingContinuation() {
        guard let data = try? Data(contentsOf: pendingContinuationFileURL),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return }
        pendingContinuationText = text
    }

    /// Deliver the next chunk of a truncated reply. The chunk is appended to
    /// history as its own assistant message so history always mirrors exactly
    /// what reached the user's chat — never the undelivered tail.
    ///
    /// `expecting` is a button's count of what is left: another rest, or
    /// none, is not sent. A phone gets the part as an ordinary chat message
    /// (kept, resent and shown on every paired phone like any answer); its
    /// request itself is answered without lines.
    func sendPendingContinuationChunk(expecting left: Int? = nil) async {
        let phone = Self.commandCapture?.upgradePhone
        guard activeRunId == nil else {
            if phone != nil { Self.phoneUpgradeCode("busy") }
            try? await sendText("⏳ I'm still working on a task — send /continue again once it finishes.")
            return
        }
        if let left, !continuationIsCurrent(left) {
            if phone != nil { Self.phoneUpgradeCode("superseded") }
            try? await sendText(Self.continuationIsOver)
            return
        }
        guard let remainder = pendingContinuationText, !remainder.isEmpty else {
            try? await sendText("Nothing to continue — the last reply was delivered in full.")
            return
        }
        let prefix = "[…continued]\n"
        let visible: String
        if prefix.utf16.count + remainder.utf16.count <= maxAssistantMessageChars {
            setPendingContinuation(nil)
            visible = prefix + remainder
        } else {
            let (chunk, rest) = Self.splitByUTF16(
                remainder,
                limit: maxAssistantMessageChars - Self.continuationNoticeReserve - prefix.utf16.count
            )
            setPendingContinuation(rest)
            visible = prefix + chunk + (rest.map { Self.continuationNotice(remainingUTF16: $0.utf16.count) } ?? "")
        }
        messages.append(Message(role: .assistant, content: visible))
        saveConversation()
        if let phone {
            await PhoneDelivery.$answeringPhone.withValue(true) { try? await sendText(visible, to: phone.address) }
        } else {
            try? await sendText(visible)
        }
    }
    
    // MARK: - Image Access (for UI)
    
    func imageURL(for message: Message) -> URL? {
        guard let fileName = message.imageFileName else { return nil }
        let url = imagesDirectory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    
    /// Returns all image URLs for a message (primary attachments)
    func imageURLs(for message: Message) -> [URL] {
        message.imageFileNames.compactMap { fileName in
            let url = imagesDirectory.appendingPathComponent(fileName)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }
    
    /// Returns all referenced image URLs for a message (from replied-to messages)
    func referencedImageURLs(for message: Message) -> [URL] {
        message.referencedImageFileNames.compactMap { fileName in
            let url = imagesDirectory.appendingPathComponent(fileName)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }
    
    /// Returns the URL for a document file
    func documentURL(fileName: String) -> URL? {
        let url = documentsDirectory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    
    // MARK: - Context for Settings Structuring
    
    /// Get conversation context for the "Process & Save" feature in Settings.
    /// Returns recent messages and chunk summaries so Gemini has full awareness.
    func getContextForStructuring() async -> (recentMessages: [Message], chunkSummaries: [ArchivedSummaryItem]) {
        let chunkSummaries = await diagnosticArchiveView().items.filter { $0.kind != .liveOverlapDisclosure }
        // Return last 20 messages for recent context
        let recentMessages = Array(messages.suffix(20))
        return (recentMessages, chunkSummaries)
    }
    
    /// Load the full archived text for a specific chunk.
    func getArchivedChunkContent(chunkId: UUID) async throws -> String {
        try await archiveService.getChunkContent(chunkId: chunkId)
    }
}
