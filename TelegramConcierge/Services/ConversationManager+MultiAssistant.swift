import Foundation

/// Multi-assistant surfaces of the running assistant: the `/status` lines
/// (MULTI_ASSISTANT_PLAN §10.3, §25.7), `/board` (§8.5), and the default's
/// coordinated `/upgrade` running as its own task so the poll loop keeps
/// answering while the other assistants are asked to pause (S2-12).
extension ConversationManager {
    // MARK: /status (§10.3, §25.7)

    /// Extra `/status` lines while several assistants exist; empty otherwise.
    func multiAssistantStatusLines(includeUpdates: Bool = true) -> [String] {
        guard CoordinationMode.multi, let doc = (try? AssistantRegistry.read(.live)) ?? nil else { return [] }
        let barrier = UpgradeBarrier.current()
        var lines = Self.multiAssistantStatusLines(
            doc: doc, me: AssistantProfile.selectedName, waitingFor: upgradeWaitingFor,
            barrier: (barrier?.isActive ?? false) ? barrier : nil, ctx: MultiAssistant.context(),
            chatgptScope: ProviderProfiles.activeProfile() == .chatgpt ? SubscriptionSharing.scopeStatus() : nil,
            includeUpdates: includeUpdates, failed: { AssistantControl.didNotStart($0) },
            running: AssistantControl.isRunning)
        if !lines.isEmpty, let managed = managedBotStatusLine() { lines.append(managed) }
        if includeUpdates, let missed = UpgradeBarrier.notRestartedStatusLine() { lines.append(missed) }
        return lines
    }

    /// Pure renderer (selftests).
    nonisolated static func multiAssistantStatusLines(doc: AssistantRegistry.Document, me: String, waitingFor: [String],
                                                      barrier: UpgradeBarrier.Record?, ctx: MultiAssistant.Context?,
                                                      chatgptScope: String?, includeUpdates: Bool = true,
                                                      failed: (AssistantRegistry.Record) -> Bool = { _ in false },
                                                      running: (AssistantRegistry.Record) -> Bool) -> [String] {
        guard doc.records.filter({ $0.state == "active" }).count >= 2 else { return [] }
        var lines: [String] = []
        let others = doc.records.filter { $0.name != me }.map { r in
            let on = running(r)
            return "\(r.displayName) " + AssistantControl.stateWords(r, running: on, failed: !on && failed(r))
        }
        lines.append("Assistant: \(doc.record(me)?.displayName ?? me) (profile \(me)) · others: \(others.joined(separator: ", "))")
        if includeUpdates, let barrier {
            lines.append(waitingFor.isEmpty
                         ? "Updating to \(barrier.targetVersion) (\(barrier.state.rawValue))"
                         : "Updating to \(barrier.targetVersion): waiting for \(waitingFor.joined(separator: ", ")) (/upgrade cancel stops waiting)")
        }
        if let ctx {
            let active = AssistantBoard.peers(ctx).filter(\.active).map(\.peer.displayName)
            let claimed = FileClaims.claims(ofSelf: ctx).count
            lines.append("Board: " + (active.isEmpty ? "no other assistant active in the last 30 min" : "active now: \(active.joined(separator: ", "))")
                         + (claimed > 0 ? " · you are editing \(claimed) file\(claimed == 1 ? "" : "s")" : "") + " (/board for details)")
        }
        if let chatgptScope { lines.append("ChatGPT: \(chatgptScope)") }
        guard includeUpdates else { return lines }
        let sender = doc.record(AssistantProfile.defaultName)?.displayName ?? "Bree"
        lines.append(me == AssistantProfile.defaultName
                     ? "Computer-wide update and security notices are sent by this assistant."
                     : "Computer-wide update and security notices are sent by ‘\(sender)’ (the default assistant).")
        return lines
    }

    // MARK: /board

    func handleBoardCommand() async {
        guard let ctx = MultiAssistant.context() else {
            try? await sendText("The board exists only while several assistants are set up on this computer.")
            return
        }
        // The user's view: notices stay pending for the model (not "shown").
        try? await sendText(AssistantBoard.fullBoard(ctx, markShown: false))
    }

    // MARK: Coordinated /upgrade as its own task (S2-12)

    var coordinatedUpgradeLine: String? {
        guard ordinaryUpgradeRunning else { return nil }
        let waiting = upgradeWaitingFor.isEmpty ? "" : " Waiting for \(upgradeWaitingFor.joined(separator: ", "))."
        return "An update is already in progress.\(waiting) Send /upgrade cancel to stop waiting."
    }

    func cancelCoordinatedUpgrade() -> String? {
        guard ordinaryUpgradeRunning else { return nil }
        return upgradeCancelFlag.set() ? "The update that was running was cancelled."
            : "Briglia couldn't confirm the running update was cancelled. Check /upgrade status."
    }

    /// Settings for the coordinator task: progress to the address that asked,
    /// waiting list and cancel flag on this manager.
    func coordinatorSettings(address: ChannelAddress?, phoneValidity: PhoneRequestValidity? = nil) -> UpgradeCoordinator.Settings {
        var settings = UpgradeCoordinator.Settings()
        settings.progress = { [weak self] line in
            Task { @MainActor in
                guard let self, !self.upgradeWorkerClosing else { return }
                let delivery = self.upgradeShutdown.begin()
                defer { self.upgradeShutdown.finish(delivery) }
                try? await self.sendText(line, to: address)
            }
        }
        settings.onWaiting = { [weak self] names in
            Task { @MainActor in
                guard let self, !self.upgradeWorkerClosing else { return }
                self.upgradeWaitingFor = names
            }
        }
        let flag = upgradeCancelFlag
        // (Stage S8, Codex round 2, C2: a phone's request whose authority
        // ended counts as a cancel, at the coordinator's own cancel points,
        // which end before the swap.)
        settings.cancelRequested = { flag.value || phoneValidity.map { !$0.isValid } ?? false }
        settings.closeCancellation = { flag.closeCancellation() }
        return settings
    }
}

/// A flag read from the coordinator's (non-main) context.
final class UpgradeCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    private var closed = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return raised }
    @discardableResult
    func set() -> Bool {
        lock.lock(); defer { lock.unlock() }
        raised = true
        return !closed
    }

    /// Race the final publication decision under the same lock as set().
    /// A later request still raises the flag but cannot promise cancellation.
    func closeCancellation() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !raised else { return false }
        closed = true
        return true
    }
    func reset() { lock.lock(); raised = false; closed = false; lock.unlock() }
}
