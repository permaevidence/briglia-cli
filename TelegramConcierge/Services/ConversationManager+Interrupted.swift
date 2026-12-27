import Foundation

extension ConversationManager {
    func startAfterRoomRecovery() async {
        await settleInterruptedReplacement()
        guard !replacementRecoveryHeld else { return }
        MindRoomMemory.recoverRoomIfPresent()
        loadStartupState()
    }

    /// Under the instance lease, after room undo and before opening any
    /// history, phone receipts, jobs or queues. A normal start takes no
    /// replacement lock and writes nothing.
    func settleInterruptedReplacement() async {
        let saved: ChatEpochs
        do {
            guard let record = try ChatEpochs.stored() else { return }
            saved = record
        } catch {
            // Damage to the number record alone is not authority to delete.
            repairChatNumber()
            return
        }
        guard saved.unsettled else { return }
        guard saved.pending != nil else {
            repairChatNumber()
            return
        }

        isRestoringMind = true
        defer {
            memoryReplacementLock?.release()
            memoryReplacementLock = nil
            isRestoringMind = replacementRecoveryHeld
        }
        do {
            guard await acquireReplacementLockEveryMode(startup: true) == nil else {
                throw CocoaError(.fileWriteUnknown)
            }
            let current = try ReplacementEpoch.read()
            guard current >= saved.last, current - saved.last <= 1 else {
                repairChatNumber()
                return
            }
            var operation = saved.pending
            if current == saved.last {
                // A committed operation always follows the integer rename.
                switch operation {
                case .preparingWipe, .preparingImport:
                    do { try ChatEpochs(first: saved.first, last: current).save() }
                    catch { reportHiddenChat() }
                default:
                    repairChatNumber()
                }
                return
            }
            if case .preparingWipe = operation {
                // A kill inside the phone commit may have left only the
                // original commit witness. Resolve it before phone recovery
                // can change the evidence. Extras have their own witness.
                if AssistantProfile.isExtra {
                    try ExtraBacklogWipe.resolve()
                } else {
                    let store = UpgradeIntentStore.live
                    let witness = store.root.appendingPathComponent("upgrade/pending-wipe")
                    if try AssistantRoom.Disk.exists(witness) {
                        try store.withFiles { try $0.resolveWipe(root: store.root) }
                    }
                }
                operation = try ChatEpochs.stored()?.pending
            }
            switch operation {
            case .wiping(let owner):
                _ = await finishCommittedWipe(owner: owner, startup: true)
                return
            case .preparingWipe:
                break  // The witness was retired without a commit.
            case .importing, .imported, .preparingImport:
                if !saved.keptImport {
                    try finishInterruptedImport()
                    return
                }
            case nil:
                throw CocoaError(.fileReadCorruptFile)
            }
            restampPhoneMediaAfterAbortedReplacement(from: saved.last)
            do { try ChatEpochs(first: saved.first, last: current).save() }
            catch { reportHiddenChat() }
        } catch {
            holdReplacementRecovery()
            print("[Chat] " + ChatEpochs.saveWarning)
        }
    }

    private func repairChatNumber() {
        do { try ChatEpochs.committed() }
        catch { reportHiddenChat() }
    }

    private func reportHiddenChat() {
        replacingChatHistory = true
        print("[Chat] " + ChatEpochs.saveWarning)
    }

    /// The process and its control socket can start even when a disk error
    /// leaves old work on disk. Keep that work behind the replacement gate.
    func holdReplacementRecovery() {
        replacementRecoveryHeld = true
        replacingChatHistory = true
        isRestoringMind = true
    }

    func discardImportQueue() throws {
        pendingMidTurnMessages.removeAll()
        inFlightMidTurnBatch = nil
        setupLoadedMidTurnIds = []
        unresolvedSubmissions.removeAll()
        midTurnQueueFileLeadsMemory = false
        if let failure = UserDataWipe.remove(pendingMidTurnFileURL.path, label: ChatEpochs.queueWarning) {
            setHeldQueueProblem(failure)
            throw CocoaError(.fileWriteUnknown)
        }
        setHeldQueueProblem(nil)
        ChatEpochs.checkpoint?("import-queue")
    }

    private func finishInterruptedImport() throws {
        try ChatEpochs.recordImport()
        try discardImportQueue()
        try resetEarlyWakeStateForReplacedHistory()
        for url in [pendingAmbientFileURL, pendingContinuationFileURL, activeTurnMarkerFileURL] {
            if UserDataWipe.remove(url.path, label: url.lastPathComponent) != nil {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        _ = discardPhoneMediaAfterReplacement()
        releaseCarriersAfterLoad = true
        try ChatEpochs.committed()
    }
}
