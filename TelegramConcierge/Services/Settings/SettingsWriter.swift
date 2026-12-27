import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// What the settings writer needs from the process it runs in
/// (KEYLESS_WEB_AND_LIVE_MENU plan B.3): the daemon (the live owner) or a
/// short offline commit that holds the instance lease.
@MainActor
protocol SettingsOwnerHost: AnyObject {
    var isDaemon: Bool { get }
    /// The D barrier (B.4a step 2): no turn, command or producer may start
    /// until `endRouteBarrier`. Offline (no turn can run) it is always held.
    func beginRouteBarrier() async -> Bool
    func endRouteBarrier()
    /// Restore / shutdown / upgrade admission, checked at the decision point.
    func admissionRefusal() -> String?
    /// (Phone polish Part B, Codex R4-3) The setup → full switch's refusal,
    /// checked under the commit token before any durable preparation
    /// (invalidation flush, identity reservation, staging, claims).
    func switchRefusal() -> String?
    /// Runtime reconciliation after a durable commit (reload of keys, email
    /// poller transition, identity finish after poller quiescence).
    func reconcile(after change: PreparedChange, routeChanged: Bool) async
    var toolSwitches: SettingsToolSwitches { get }
}

extension SettingsOwnerHost {
    func switchRefusal() -> String? { nil }
}

/// The single settings writer (plan B.3–B.5). `commit` runs the admitted
/// commit transaction of B.4a in the owner: token → (D barrier) → identity
/// reservation → subscription locks → a write-free decision point inside
/// the secrets-lock section → durable effects in order → reconciliation.
@MainActor
final class SettingsWriter {
    nonisolated static let attemptMarkerPrefix = "ada.attempt."
    nonisolated static let scopePublishedKey = "ada.scope.published"
    nonisolated static func attemptMarkerKey(_ category: String) -> String { attemptMarkerPrefix + category }

    nonisolated static let epochMessage = "Briglia's data was replaced (memory deleted or imported) while this was open; nothing was saved — reopen the menu and try again."
    /// Stage S9b (phone channel): a phone's sign-out refused because its
    /// request lost its authority (its phone was removed or paired again).
    nonisolated static let revokedLogoutMessage = "The request lost its authority; nothing was signed out."
    nonisolated static func conflictMessage(_ keys: [String]) -> String {
        "Your settings changed elsewhere after this was prepared (\(keys.prefix(6).joined(separator: ", "))); nothing was saved — check the current settings and try again."
    }
    nonisolated static let supersededMessage = "changed after you saved it; not applied"
    nonisolated static let pickerPendingMessage = "Another settings change is waiting. Check it before choosing a route."

    enum Policy {
        /// Classify at the decision point: S now, D under the barrier or staged.
        case classify
        /// The agent's own field edits (D21): applied now even when they
        /// change a route. Derived only from the internal tool caller.
        case immediate
    }

    nonisolated let gate: SettingsCommitGate
    nonisolated var renameAdmission: LiveRename.Admission { gate.renameAdmission }

    // A choice can raise its own rename barrier. Track only assignments
    // to the writer's attachments, even when restoring the same value.
    @MainActor final class PickerAttachment {
        #if os(macOS)
        let delivery = AppChatSocketServer.AcceptToken()
        #endif
    }
    private(set) var pickerAttachment = PickerAttachment() {
        didSet {
            #if os(macOS)
            oldValue.delivery.stop()
            #endif
        }
    }
    weak var host: SettingsOwnerHost? {
        didSet {
            pickerAttachment = PickerAttachment()
            renameAdmission.invalidate()
        }
    }
    // Supplied by the owner before idle settlement. No resolver means
    // leave recovered v2 work staged until the directory is available.
    #if os(macOS)
    private var installedPicker: PickerService? {
        didSet { pickerAttachment = PickerAttachment() }
    }
    var pickerService: PickerService? {
        get { installedPicker ?? HostLocalPicker.service(for: self) }
        set { installedPicker = newValue }
    }
    #else
    var pickerService: PickerService? {
        didSet { pickerAttachment = PickerAttachment() }
    }
    #endif

    init(host: SettingsOwnerHost?) {
        gate = SettingsCommitGate()
        self.host = host
    }

    /// Outcomes by client request id (the last 50), for `settings_result`.
    private var outcomes: [(id: String, result: SettingsCommitResult)] = []

    func lookup(_ clientRequestId: String) -> SettingsCommitResult? {
        guard let index = outcomes.lastIndex(where: { $0.id == clientRequestId }) else { return nil }
        let cached = outcomes[index].result
        guard cached.state == .pending else { return cached }
        // A remembered "pending" answer is superseded by the staged change's
        // terminal result once it was applied, dropped or cancelled; it is
        // only an answer while a slot still holds that change.
        let doc = (try? SettingsPendingStore.read()) ?? .init()
        if let r = doc.lastResults.last(where: { $0.clientRequestId == clientRequestId }) {
            let terminal: SettingsCommitResult
            switch r.state {
            case "applied", "persisted": terminal = SettingsCommitResult(state: .applied, message: r.message)
            case "partial": terminal = SettingsCommitResult(state: .partial, message: r.message)
            case "uncertain": terminal = SettingsCommitResult(state: .uncertain, message: r.message)
            default: terminal = SettingsCommitResult(state: .refused, message: r.message ?? r.state)
            }
            outcomes[index].result = terminal
            return terminal
        }
        if doc.slots.values.contains(where: { $0.staged?.change.id == clientRequestId || $0.active?.change.id == clientRequestId }) {
            return cached
        }
        outcomes.remove(at: index)
        return nil
    }

    private func remember(_ id: String, _ result: SettingsCommitResult) {
        outcomes.append((id, result))
        if outcomes.count > 50 { outcomes.removeFirst(outcomes.count - 50) }
    }

    /// Selftest seams.
    var beforeDecisionPointForTesting: (() async -> Void)?
    var duringReconciliationForTesting: (() async -> Void)?

    // MARK: Commit (B.4a)

    /// `stillValid`: the in-process caller's own validity (the menu's action
    /// ticket), re-checked at the decision point — a revoked or superseded
    /// action writes nothing even after it reached the writer.
    func commit(_ change: PreparedChange, policy: Policy = .classify,
                stillValid: (@Sendable () throws -> Void)? = nil) async -> SettingsCommitResult {
        guard change.pickerIntent == nil, !PickerIntent.isReceipt(change.id) else { return .pickerRefusal(.invalid) }
        if SettingsCapture.current != nil {
            return await SettingsCapture.$current.withValue(nil) { await commit(change, policy: policy, stillValid: stillValid) }
        }
        // A settings command committing its own change (Telegram
        // /subscription login|use official) already holds the token in this
        // very task: run under it (the gate is not reentrant; its owner
        // releases it and kicks the idle apply).
        if let held = reusableHeldToken() {
            // A caller's own request id (H11): admitted under the token, so
            // two retries of one id never both commit. An answer from the
            // admission is not remembered: it must not shadow the id's own
            // outcome in `settings_result`.
            if let answer = SettingsCallerRequests.admit(change) { return answer }
            let r = await commitHolding(held, change, policy: policy, stillValid: stillValid)
            SettingsCallerRequests.record(change, r)
            remember(change.id, r)
            return r
        }
        guard let token = await gate.acquire() else {
            let r = SettingsCommitResult.refused(gate.admissionClosedReason ?? "Briglia is busy; try again in a moment.")
            remember(change.id, r); return r
        }
        defer { gate.release(token); afterRelease() }
        if let answer = SettingsCallerRequests.admit(change) { return answer }
        await SettingsCallerRequests.afterAdmitForTesting?()
        let r = await commitHolding(token, change, policy: policy, stillValid: stillValid)
        SettingsCallerRequests.record(change, r)
        remember(change.id, r)
        return r
    }

    /// The token the calling task acquired itself and still holds, reusable
    /// for its own writes while settings admission is open (0.2.70: the
    /// Telegram /subscription self-deadlock). A lifecycle operation closed
    /// admission and writes through `commitHolding` explicitly; nested
    /// commits there stay refused as before.
    func reusableHeldToken() -> SettingsCommitGate.Token? {
        guard gate.admissionClosedReason == nil else { return nil }
        return gate.tokenHeldByCurrentTask
    }

    /// The token for a writer entry point (SIWC save, cancel, sign-out):
    /// the calling task's own held token (`reused`: never released here), or
    /// a fresh acquisition. nil = admission closed (refused).
    func acquireOrReuse() async -> (token: SettingsCommitGate.Token, reused: Bool)? {
        if let held = reusableHeldToken() { return (held, true) }
        guard let token = await gate.acquire() else { return nil }
        return (token, false)
    }

    /// The same transaction for a caller that already holds the token (a
    /// lifecycle operation's own writes, B.4b step 5).
    func commitHolding(_ token: SettingsCommitGate.Token, _ change: PreparedChange, policy: Policy,
                       stillValid: (@Sendable () throws -> Void)? = nil) async -> SettingsCommitResult {
        if let intent = change.pickerIntent, intent.isPhone, !legacyPhoneFixture || intent.phone != nil {
            return .pickerRefusal(.revoked)
        }
        var r = await commitHoldingCore(token, change, policy: policy, stillValid: stillValid, phone: nil)
        if r.state == .applied, SettingsSupersede.hasUnflushedInvalidations {
            // This write is saved and visible; the waiting change it
            // superseded could not be marked on disk (R1-4, R2-2).
            let note = "Saved. " + SettingsSupersede.unflushedMessage
            r.message = note
            if r.reply != nil { r.reply?["note"] = note }
        }
        return r
    }

    /// No externally prepared delta can enter this branch. Even the
    /// admitted request only supplies an operation to project afresh.
    func commitPhonePicker(_ token: SettingsCommitGate.Token, _ phone: PhonePickerWrite) async -> SettingsCommitResult {
        guard gate.tokenHeldByCurrentTask == token, phone.owner.access.phoneContext != nil,
              (try? phone.check(self)) != nil else { return .pickerRefusal(.revoked) }
        guard let doc = try? SettingsPendingStore.read() else { return .pickerRefusal(.unavailable) }
        guard doc.slots.values.allSatisfy(\.isEmpty), doc.attempts.values.allSatisfy({ $0.category != "ai" })
        else { return .pickerRefusal(.busy) }
        guard let prepared = await phone.prepared({
            await self.preparePicker(phone.service, token: token, intent: phone.reservation.intent,
                                     access: phone.access, cancelled: phone.cancelled)
        }) else { return .pickerRefusal(.revoked) }
        switch prepared {
        case .failure(let failure): return .pickerRefusal(failure.code)
        case .success(let change):
            return await commitHoldingCore(token, change, policy: .classify, phone: phone)
        }
    }

    private func commitHoldingCore(_ token: SettingsCommitGate.Token, _ change: PreparedChange, policy: Policy,
                                   stillValid: (@Sendable () throws -> Void)? = nil,
                                   phone: PhonePickerWrite?) async -> SettingsCommitResult {
        guard (change.subscription == nil && change.siwc == nil) || change.identity == nil else {
            return .refused("one settings change cannot combine an inbox change with a ChatGPT login change")
        }
        if let why = host?.switchRefusal() {
            var r = SettingsCommitResult.refused(why); r.code = "admission"; r.preDecision = true
            return r
        }
        do { try SettingsSupersede.flushUnflushedInvalidations() } catch {
            return .refused(SettingsSupersede.unflushedMessage)
        }
        if change.routePickerProvider == nil, change.isNoop, change.expected.isEmpty,
           change.subscriptionExpectations.isEmpty, let reply = change.replyObject {
            return SettingsCommitResult(state: .applied, reply: reply)
        }
        var dMode = policy == .immediate
        for _ in 0..<2 {
            var barrier = false
            if dMode, policy == .classify {
                guard let host else { return .refused("settings owner gone") }
                let acquired = await routeBarrier(host, token: token, cancelled: phone?.cancelled)
                if phone != nil, acquired == nil { return .pickerRefusal(.revoked) }
                barrier = acquired ?? false
                guard barrier else {
                    if gate.admissionClosedReason != nil { return .refused(gate.admissionClosedReason!) }
                    // Staging is this change's first durable effect: the
                    // caller's own validity is checked again after the
                    // barrier wait, as at the decision point (stage S8,
                    // Codex round 2, C1). Synchronous with the staging.
                    do { try stillValid?() } catch {
                        var r = SettingsCommitResult.refused((error as? SetupAPICore.CheckpointRevoked)?.message
                            ?? "this action was superseded; nothing was saved")
                        r.code = "admission"
                        return r
                    }
                    if let phone {
                        do {
                            return try await phone.patiently { (began: inout Bool) throws -> SettingsCommitResult in
                                try phone.withLocks(self, change) { holding, check in
                                    began = true
                                    let reservation = phone.reservation
                                    guard try ReplacementEpoch.read() == change.epoch,
                                          change.storeDigest == change.storeState(holding.store),
                                          PickerService.matchesProjection(reservation.intent, scope: phone.owner.access.scope,
                                                                          stored: holding.store, epoch: change.epoch)
                                    else { return .pickerRefusal(.stale) }
                                    Self.beforeLastLookForTesting?()
                                    guard Self.lastLookBeforeDurable?() == nil else { return .pickerRefusal(.revoked) }
                                    let ticket = try Self.stageChecked(change, phone: reservation) {
                                        try check()
                                        self.gate.enterDurablePhase(token)
                                    }
                                    return SettingsCommitResult(state: .pending, ticket: ticket)
                                }
                            }
                        } catch is PhonePickerWrite.NotBegun { return .pickerRefusal(.busy) }
                        catch { return SettingsCommitResult(state: .uncertain) }
                    }
                    if let intent = change.pickerIntent {
                        guard let service = pickerService else { return .pickerRefusal(.unavailable) }
                        guard host.admissionRefusal() == nil, host.switchRefusal() == nil else { return .pickerRefusal(.busy) }
                        do {
                            return try service.withAuthority(intent) {
                                try KeychainHelper.withStoreLock { holding in
                                    guard service.isCurrent(intent, stored: holding.store, epoch: change.epoch),
                                          try ReplacementEpoch.read() == change.epoch,
                                          change.storeDigest == change.storeState(holding.store)
                                    else { return .pickerRefusal(.stale) }
                                    do { try stillValid?() } catch { return .pickerRefusal(.revoked) }
                                    return stageOrBusy(change)
                                }
                            }
                        } catch let refusal as PickerService.Refusal { return .pickerRefusal(refusal.code) }
                        catch is ProviderAccounts.Busy { return .pickerRefusal(.busy) }
                        catch { return .pickerRefusal(.failed) }
                    }
                    return stageOrBusy(change)
                }
            }
            let outcome = await run(token, change, attempt: UUID().uuidString, holdsBarrier: barrier || policy == .immediate,
                                    immediate: policy == .immediate, pending: nil, stillValid: stillValid, phone: phone)
            switch outcome {
            case .needsBarrier:
                if barrier { host?.endRouteBarrier() }
                dMode = true
                continue
            case .finished(let result, let routeChanged, let wrote):
                if wrote, let host {
                    // The agent's own immediate edits (D21) run mid-turn with
                    // no barrier: only the light reconciliation (credentials;
                    // routes are read live by the next request).
                    await host.reconcile(after: change, routeChanged: routeChanged && barrier)
                    await duringReconciliationForTesting?()
                    await Self.reconcileHoldForTesting()
                }
                if barrier { host?.endRouteBarrier() }
                return result
            }
        }
        return .refused("settings change could not be classified")
    }

    /// Runs `body` as a child task the lifecycle protocol can cancel
    /// (B.4b step 3). nil = cancelled.
    func cancellable<T: Sendable>(_ token: SettingsCommitGate.Token, cancelled: PhoneRequestValidity? = nil,
                                  _ body: @escaping @MainActor () async -> T) async -> T? {
        #if os(macOS)
        let picker = HostLocalPicker.submitting(to: self)
        #endif
        let task = Task { @MainActor () -> T? in
            #if os(macOS)
            picker?.enterChild()
            defer { picker?.leaveChild() }
            #endif
            let value = await body()
            return Task.isCancelled ? nil : value
        }
        gate.setCancelHandler(token) { cancelled?.revoke(); task.cancel() }
        let value = await task.value
        if cancelled?.isValid == false { return nil }
        return value
    }

    /// A lifecycle close is sticky for this invocation even if the gate
    /// reopens before the actor resumes. Balance a late barrier acquisition.
    private func routeBarrier(_ host: SettingsOwnerHost, token: SettingsCommitGate.Token,
                              cancelled: PhoneRequestValidity?) async -> Bool? {
        guard let cancelled else { return await cancellable(token) { await host.beginRouteBarrier() } }
        let task = Task { @MainActor in await host.beginRouteBarrier() }
        gate.setCancelHandler(token) { cancelled.revoke(); task.cancel() }
        let began = await task.value
        guard cancelled.isValid, !Task.isCancelled else {
            if began { host.endRouteBarrier() }
            return nil
        }
        return began
    }

    func afterRelease() {
        if let host = host as? SettingsApplyKicking { host.kickSettingsApply() }
    }

    // MARK: Staging (B.5)

    private func stageOrBusy(_ change: PreparedChange) -> SettingsCommitResult {
        guard change.acceptPending else {
            return SettingsCommitResult(state: .busy, message: "Briglia is busy with a task right now; this change switches what it uses, so it waits until Briglia is idle. Try again then.")
        }
        do {
            let ticket = try Self.stageChecked(change)
            return SettingsCommitResult(state: .pending, message: "Saved. Briglia is busy, so this applies when it finishes its current task.", ticket: ticket)
        } catch {
            return .refused("Could not save the waiting change: \(error)")
        }
    }

    /// Newest wins: a staged change of the same category is replaced (its
    /// client gets "replaced" in the results); an active attempt is never
    /// replaced.
    nonisolated static func stage(_ change: PreparedChange) throws -> String {
        guard change.pickerIntent?.isPhone != true else { throw PhonePrivateFile.Unknown() }
        return try stageChecked(change)
    }

    nonisolated private static func stageChecked(_ change: PreparedChange, phone: PhonePickerReservation? = nil,
                                                check: () throws -> Void = {}) throws -> String {
        guard change.validFormat else { throw SettingsCommitError.refused("Malformed settings change.") }
        if let why = SIWCTypeBoundary.violation(change) { throw SettingsCommitError.refused(why) }
        let ticket = UUID().uuidString
        try SettingsPendingStore.update { doc in
            // Repeat under the pending-file lock after the barrier wait.
            if change.routePickerProvider != nil, !doc.slots.values.allSatisfy(\.isEmpty) {
                throw SettingsCommitError.refused(pickerPendingMessage)
            }
            var slot = doc.slots[change.category] ?? SettingsPendingStore.Slot()
            if let old = slot.staged {
                doc.appendResult(.init(ticket: old.ticket, clientRequestId: old.change.id, category: change.category,
                                       label: old.change.label, state: "dropped", message: "replaced by a newer change", at: Date()))
            }
            var waiting = change
            if let intent = change.pickerIntent {
                try phone?.stage(in: &doc, ticket: ticket)
                guard doc.callerRequests?.contains(where: { $0.id == change.id && $0.digest == intent.digest }) == true
                else { throw SettingsCommitError.refused("Missing picker receipt.") }
                // Rebuild from the choice on settlement. In particular do
                // not copy a shared server list or runtime key into a slot.
                waiting.writes = [:]
                waiting.deletes = []
                doc.picker = PickerReceipt(id: change.id, body: intent.body)
            }
            slot.staged = .init(ticket: ticket, change: waiting, stagedAt: Date())
            doc.slots[change.category] = slot
            try check()
        }
        return ticket
    }

    /// Cancel by ticket, staged only.
    nonisolated static func cancelStaged(ticket: String) throws -> String {
        try SettingsPendingStore.update { doc in
            for (category, var slot) in doc.slots {
                if slot.active?.ticket == ticket { return "already applying" }
                if let staged = slot.staged, staged.ticket == ticket {
                    slot.staged = nil
                    doc.slots[category] = slot.isEmpty ? nil : slot
                    doc.appendResult(.init(ticket: ticket, clientRequestId: staged.change.id, category: category,
                                           label: staged.change.label, state: "cancelled", message: nil, at: Date()))
                    return "cancelled"
                }
            }
            return "not found"
        }
    }

    // MARK: Pending apply (B.5)

    /// Applies the staged change of `category` at an idle point: the B.4a
    /// recipe in D mode. A refused barrier leaves the slot staged.
    func applyStaged(category: String) async -> SettingsCommitResult? {
        guard let peek = try? SettingsPendingStore.read(), peek.slots[category]?.staged != nil,
              peek.slots[category]?.active == nil else { return nil }
        if let last = heldUp[category], last.ticket == peek.slots[category]?.staged?.ticket,
           last.tries >= Self.heldUpTries, ProcessInfo.processInfo.systemUptime - last.at < Self.heldUpPause { return nil }
        #if os(macOS)
        if category == "ai", let stage = peek.slots[category]?.staged,
           let intent = stage.change.pickerIntent, intent.authority == .app, intent.phone == nil,
           installedPicker == nil, let manager = host as? ConversationManager {
            if HostLocalPicker.appGone { return Self.drop(stage, intent, .stale) }
            // Resolve before acquiring the token. Never borrow the socket
            // request's grant, even when its release scheduled this pass.
            guard let picker = try? await HostLocalPicker(manager, writer: self, connected: { true }) else { return nil }
            return await picker.settle(stage, in: peek) { access in
                await self.applyStaged(category: category, peek: peek, local: access)
            }
        }
        #endif
        return await applyStaged(category: category, peek: peek, local: nil)
    }

    private func applyStaged(category: String, peek: SettingsPendingStore.Document,
                             local: PickerService.Access?) async -> SettingsCommitResult? {
        guard let token = await gate.acquire() else { return nil }
        defer { gate.release(token) }
        guard let host else { return nil }
        if let local, (try? local.stillValid()) == nil { return nil }
        #if os(macOS) && SWIFT_PACKAGE
        if let op = peek.slots[category]?.staged?.change.pickerIntent?.operation, op.target.key == nil,
           local == nil { return nil }
        #endif
        if let intent = peek.slots[category]?.staged?.change.pickerIntent,
           intent.phone == nil, pickerService == nil { return nil }
        // (Codex R4-3) not while the setup → full switch runs; it stays staged.
        if host.switchRefusal() != nil { return nil }
        // A failed invalidation is retried first; never apply on top of it
        // (nor a change whose invalidation is only recorded as a tombstone).
        do { try SettingsSupersede.flushUnflushedInvalidations() } catch { return nil }
        guard let tombstoned = try? SettingsSupersede.readTombstonesStrict() else { return nil }
        if let staged = peek.slots[category]?.staged, tombstoned.contains(staged.change.id) { return nil }
        if category == "ai", !isolatedPhoneWriter, let stage = peek.slots[category]?.staged,
           let intent = stage.change.pickerIntent, intent.phone != nil, intent.authority.validity() == .revoked {
            return Self.drop(stage, intent, .revoked)
        }
        let cancelled = PhoneRequestValidity()
        // The manager temporarily withdraws directory activity and pairing
        // intake during a route barrier. Resolve and prepare while admitted,
        // then match the exact ticket and proof again under the claim lock.
        let phone: PhonePickerWrite?
        let selection: Result<PreparedChange, PickerService.Refusal>?
        if let stage = peek.slots[category]?.staged, let intent = stage.change.pickerIntent, intent.phone != nil {
            guard category == "ai" else { return nil }
            let write: PhonePickerWrite
            do { write = try PhonePickerWrite.settlement(writer: self, stage: stage, cancelled: cancelled) }
            catch is PhonePickerOwner.Outdated { return Self.drop(stage, intent, .stale) }
            catch { return nil }
            guard let fresh = await preparePicker(write.service, token: token, intent: write.reservation.intent,
                                                  access: write.access, cancelled: cancelled),
                  !Task.isCancelled, (try? write.check(self)) != nil else { return nil }
            phone = write
            selection = fresh
        } else {
            phone = nil
            selection = nil
        }
        guard await routeBarrier(host, token: token, cancelled: phone?.cancelled) == true else { return nil }
        defer { host.endRouteBarrier() }
        // Claim (step 3): only now, with the barrier held.
        let attempt = UUID().uuidString
        let claimed: SettingsPendingStore.Active?
        do {
            claimed = try SettingsPendingStore.update { doc -> SettingsPendingStore.Active? in
                guard var slot = doc.slots[category], let staged = slot.staged, slot.active == nil else { return nil }
                #if os(macOS)
                if let local {
                    try local.stillValid()
                    guard let original = peek.slots[category]?.staged, staged.ticket == original.ticket,
                          staged.change.id == original.change.id, staged.change.requestDigest == original.change.requestDigest,
                          staged.change.storeDigest == original.change.storeDigest, staged.change.epoch == original.change.epoch,
                          HostLocalPicker.matches(staged, in: doc, scope: local.scope) else { return nil }
                }
                #endif
                if let intent = staged.change.pickerIntent, intent.phone != nil {
                    guard let phone, !Task.isCancelled, cancelled.isValid, host.admissionRefusal() == nil,
                          host.switchRefusal() == nil, gate.admissionClosedReason == nil,
                          category == "ai", staged.change.validFormat,
                          staged.ticket == peek.slots[category]?.staged?.ticket else { return nil }
                    try phone.reservation.requireWaiting(in: doc, ticket: staged.ticket, attempt: nil)
                } else if phone != nil || (staged.change.pickerIntent?.isPhone == true && !legacyPhoneFixture) ||
                            (PickerIntent.isReceipt(staged.change.id) &&
                             doc.callerRequests?.contains(where: { $0.id == staged.change.id && $0.phonePicker != nil }) == true) {
                    return nil
                }
                let active = SettingsPendingStore.Active(ticket: staged.ticket, attempt: attempt, change: staged.change,
                                                         state: "claimed", claimedAt: Date())
                slot.staged = nil; slot.active = active
                doc.slots[category] = slot
                return active
            }
        } catch { return nil }
        guard let claimed else { return nil }
        var applying = claimed.change
        if let intent = applying.pickerIntent {
            if let phone {
                do {
                    try phone.withLocks(self, applying, barrier: true) { _, check in try check() }
                } catch {
                    // The Link can still be starting, or another owner may
                    // be publishing membership. Never fall back to app access.
                    Self.unclaim(category: category, attempt: attempt)
                    return nil
                }
            }
            guard let service = phone?.service ?? pickerService else {
                Self.unclaim(category: category, attempt: attempt)
                return nil
            }
            guard applying.validFormat, let op = intent.operation else {
                let result = SettingsCommitResult.pickerRefusal(.invalid)
                Self.finishPending(category: category, attempt: attempt, change: applying,
                                   ticket: claimed.ticket, result: result)
                return result
            }
            let fresh: Result<PreparedChange, PickerService.Refusal>
            if let selection {
                fresh = selection
            } else if let prepared = await preparePicker(service, token: token, intent: intent,
                access: local ?? .init(scope: .init(computer: op.computer, target: op.target), authority: intent.authority)) {
                fresh = prepared
            } else {
                Self.unclaim(category: category, attempt: attempt)
                return nil
            }
            if let local, (try? local.stillValid()) == nil {
                Self.unclaim(category: category, attempt: attempt)
                return nil
            }
            switch fresh {
            case .success(let change):
                if phone != nil || local != nil, change.storeDigest != applying.storeDigest || change.epoch != applying.epoch {
                    let result = SettingsCommitResult.pickerRefusal(.stale)
                    Self.finishPending(category: category, attempt: attempt, change: applying,
                                       ticket: claimed.ticket, result: result)
                    return result
                }
                applying = change
            case .failure(let refusal) where refusal.code == .busy:
                // It could not be checked now. The next idle pass asks again.
                Self.unclaim(category: category, attempt: attempt)
                return nil
            case .failure(let refusal):
                let result = SettingsCommitResult.pickerRefusal(refusal.code)
                Self.finishPending(category: category, attempt: attempt, change: applying,
                                   ticket: claimed.ticket, result: result)
                return result
            }
        }
        let outcome = await withTaskCancellationHandler {
            await run(token, applying, attempt: attempt, holdsBarrier: true, immediate: false,
                      pending: (category, claimed.ticket), stillValid: local?.stillValid, phone: phone)
        } onCancel: { cancelled.revoke() }
        switch outcome {
        case .needsBarrier:
            // Impossible with the barrier held; leave it staged.
            Self.unclaim(category: category, attempt: attempt)
            return nil
        case .finished(let result, let routeChanged, let wrote):
            if wrote {
                await host.reconcile(after: applying, routeChanged: routeChanged)
                await duringReconciliationForTesting?()
            }
            // Phone effects and their terminal outcome were settled before
            // reconciliation. Never close the same claim a second time.
            if phone != nil, wrote || result.state == .error || result.state == .uncertain { return result }
            // Cancellation or an admission refusal after the claim and
            // before intent: back to staged (plan B.5). A precondition or
            // epoch refusal drops it with its reason.
            if result.state == .refused, !wrote,
               result.preDecision || ["admission", "busy"].contains(result.code ?? "") || gate.admissionClosedReason != nil ||
               (local != nil && (try? local?.stillValid()) == nil) {
                let held = result.code == "busy" && claimed.change.pickerIntent == nil
                if held { noteHeldUp(claimed.ticket, category: category) }
                guard Self.unclaim(category: category, attempt: attempt, heldUp: held) else {
                    // The slot could not be put back: keep it claimed (the
                    // journal shows no intent, so recovery restages it).
                    return result
                }
                return nil
            }
            // Uncertain: slot and journal stay for startup recovery.
            if result.state == .uncertain { return result }
            Self.finishPending(category: category, attempt: attempt, change: claimed.change,
                               ticket: claimed.ticket, result: result)
            return result
        }
    }

    /// How often each category's waiting change was held up by another
    /// assistant that had its settings in hand, and when last.
    private var heldUp: [String: (ticket: String, tries: Int, at: TimeInterval)] = [:]
    /// Nobody has settings in hand for that many tries, except an assistant
    /// that hangs. The change goes on waiting, but every try can stop this
    /// assistant for two seconds, so from then on there is one a minute.
    nonisolated(unsafe) static var heldUpTries = 6
    nonisolated(unsafe) static var heldUpPause: TimeInterval = 60

    private func noteHeldUp(_ ticket: String, category: String) {
        var tries = 1
        if let last = heldUp[category], last.ticket == ticket { tries = last.tries + 1 }
        heldUp[category] = (ticket: ticket, tries: tries, at: ProcessInfo.processInfo.systemUptime)
    }

    /// Cancellation or refusal after the claim and before `intent`: back to staged.
    @discardableResult
    nonisolated static func unclaim(category: String, attempt: String, heldUp: Bool = false) -> Bool {
        do {
            try SettingsPendingStore.update { doc in
                guard var slot = doc.slots[category], let active = slot.active, active.attempt == attempt,
                      doc.attempts[attempt] == nil else { return }
                if slot.staged == nil {
                    slot.staged = .init(ticket: active.ticket, change: active.change, stagedAt: active.claimedAt, heldUp: heldUp ? true : nil)
                }
                slot.active = nil
                doc.slots[category] = slot
            }
            return true
        } catch {
            print("[Settings] could not return a claimed change to staged: \(error)")
            return false
        }
    }

    /// A waiting AI change that can never be taken any more: its phone is no
    /// longer paired, it was made for something that is gone, or in the app
    /// and Briglia now runs without it. It must not wait for ever: that would
    /// also hold up every other AI change, and updates. The Mac, the phones
    /// and Status see the result.
    nonisolated static func drop(_ stage: SettingsPendingStore.Staged, _ intent: PickerIntent,
                                 _ code: AssistantOperationResult.Code) -> SettingsCommitResult? {
        let result = SettingsCommitResult.pickerRefusal(code)
        do {
            try SettingsPendingStore.update { doc in
                if intent.phone != nil {
                    try PhonePickerReservation(intent).requireWaiting(in: doc, ticket: stage.ticket, attempt: nil)
                } else {
                    guard let slot = doc.slots["ai"], slot.active == nil, slot.staged?.ticket == stage.ticket
                    else { throw PhonePrivateFile.Unknown() }
                }
                doc.slots["ai"] = nil
                doc.appendResult(.init(ticket: stage.ticket, clientRequestId: stage.change.id, category: "ai", label: stage.change.label,
                                       state: "failed", message: nil, at: Date()), pickerCode: result.pickerCode.rawValue)
            }
            noteDropped(result)
            return result
        } catch { return nil }
    }

    /// The phone only learns that its waiting choice was not applied. Why,
    /// as a code, is in the log.
    nonisolated fileprivate static func noteDropped(_ result: SettingsCommitResult) {
        print("[Settings] a waiting AI choice was dropped: \(result.pickerCode.rawValue)")
    }

    /// After step 10: remove `active` and its attempt, append the result —
    /// one write.
    nonisolated static func finishPending(category: String, attempt: String, change: PreparedChange, ticket: String,
                              result: SettingsCommitResult) {
        let saved: Void? = try? SettingsPendingStore.update { doc in
            if let intent = change.pickerIntent, intent.phone != nil {
                guard result.state == .refused else { throw PhonePrivateFile.Unknown() }
                try PhonePickerReservation(intent).requireWaiting(in: doc, ticket: ticket, attempt: attempt)
            }
            if var slot = doc.slots[category], slot.active?.attempt == attempt {
                slot.active = nil
                doc.slots[category] = slot.isEmpty ? nil : slot
            }
            doc.attempts.removeValue(forKey: attempt)
            let state: String
            switch result.state {
            case .applied: state = "applied"
            case .refused: state = ["conflict", "epoch"].contains(result.code ?? "") ? "dropped" : "failed"
            case .partial: state = "partial"
            case .uncertain: state = "uncertain"
            default: state = "failed"
            }
            doc.appendResult(.init(ticket: ticket, clientRequestId: change.id, category: category, label: change.label,
                                   state: state, message: result.state == .applied ? nil : result.message, at: Date()),
                             pickerCode: change.pickerIntent == nil ? nil : result.pickerCode.rawValue)
        }
        if saved != nil, change.pickerIntent != nil, result.state == .refused { noteDropped(result) }
    }

    // MARK: The transaction body (B.4a steps 4–8)

    enum Outcome {
        case needsBarrier
        case finished(SettingsCommitResult, routeChanged: Bool, wrote: Bool)
    }

    private struct DecisionAbort: Error { let outcome: SectionOutcome }

    enum SectionOutcome {
        case needsBarrier
        case refused(String, code: String? = nil)
        case done(routeChanged: Bool, wroteSecrets: Bool, authWritten: Bool, note: String?)
        case partial(String)
        case failed(String, code: String? = nil)
        /// An effect may or may not have happened (SIWC, Codex C-R2): the
        /// journal is kept so startup recovery decides from evidence.
        case uncertain(String)
    }

    private func run(_ token: SettingsCommitGate.Token, _ change: PreparedChange, attempt: String,
                     holdsBarrier: Bool, immediate: Bool, pending: (category: String, ticket: String)?,
                     stillValid: (@Sendable () throws -> Void)? = nil, phone: PhonePickerWrite? = nil) async -> Outcome {
        if change.pickerIntent?.isPhone == true, phone == nil, !legacyPhoneFixture {
            return .finished(.pickerRefusal(.revoked), routeChanged: false, wrote: false)
        }
        let switches = host?.toolSwitches ?? SettingsToolSwitches.current()
        let hostAdmission: () -> String? = { [weak self] in self?.host?.admissionRefusal() }
        let admission: () -> String? = {
            if let phone {
                do { try phone.check(self, barrier: holdsBarrier) } catch { return "Picker admission ended" }
            }
            if let why = hostAdmission() { return why }
            do { try stillValid?() } catch {
                return (error as? SetupAPICore.CheckpointRevoked)?.message ?? "this action was superseded; nothing was saved"
            }
            return nil
        }
        let gate = self.gate
        await beforeDecisionPointForTesting?()
        // Step 5: identity reservation.
        var ticket: IdentityChange.Ticket?
        if let why = host?.switchRefusal() {
            var r = SettingsCommitResult.refused(why); r.code = "admission"; r.preDecision = true
            return .finished(r, routeChanged: false, wrote: false)
        }
        if let identity = change.identity {
            guard let kind = AssistantRegistry.Kind(rawValue: identity.kind) else {
                return .finished(.refused("unknown identity change"), routeChanged: false, wrote: false)
            }
            do { ticket = try IdentityChange.begin(kind: kind, rawValue: identity.value) } catch {
                // setup-api's code for an identity refusal (running assistant,
                // identity lock held, value owned by another assistant).
                var r = SettingsCommitResult.refused("\(error)"); r.code = "identity_refused"; r.preDecision = true
                return .finished(r, routeChanged: false, wrote: false)
            }
        }
        // A setup-api name is still only prepared. Take main's identity
        // lock before any sharing lock, reusing a combined bot/inbox ticket.
        let nameKey = KeychainHelper.assistantNameKey
        let rename = change.deletes.contains(nameKey) ? AssistantName.defaultName : change.writes[nameKey]
        var nameLock: ProfileFileLock?
        if rename != nil, AssistantProfile.isDefault, ticket?.holdsIdentityLock != true {
            do { nameLock = try MachineDirectory.identityLock(.live) }
            catch {
                ticket?.abort()
                return .finished(.refused(error.localizedDescription), routeChanged: false, wrote: false)
            }
        }
        defer { nameLock?.release() }
        if rename != nil, let ticket, !ticket.reserved, CoordinationMode.multi {
            // First add won the race before the name lock. The old solo
            // ticket cannot write a bot or inbox without a reservation.
            ticket.abort()
            return .finished(.refused(MachineDirectory.Failure.stale.description), routeChanged: false, wrote: false)
        }
        // Step 6: subscription locks (sharing lock, then auth stores in the
        // fixed own → shared order), all outside secrets.lock.
        let stores = Self.storesToLock(change)
        let needsShare = (!stores.isEmpty && CoordinationMode.multi) || change.siwc?.kind == .activate || change.siwc?.kind == .sharedSwitch
        let section: SectionOutcome
        let reached = DecisionReached()
        do {
            // The lock waits run in a child the gate can cancel (closing
            // admission) until the durable phase starts; `enterDurable`
            // clears that handler, and a cancellation of the CALLER's task
            // never reaches this child (Codex R1-5).
            let ticketBox = TicketBox(ticket)
            #if os(macOS)
            let picker = HostLocalPicker.submitting(to: self)
            #endif
            let locked = Task { @MainActor () throws -> SectionOutcome in
              #if os(macOS)
              picker?.enterChild()
              defer { picker?.leaveChild() }
              #endif
              return try await Self.retryingRoster(reached) {
              // The sharing lock (multi mode) is taken here too, by
              // non-blocking attempts between cancellable sleeps (Codex R2-4).
              let shareLock = needsShare ? try await Self.takeShareLockCancellable() : nil
              defer { shareLock?.release() }
              return try await Self.withAuthLocks(stores, siwc: Self.siwcStoresToLock(change)) { () async throws -> SectionOutcome in
                let ticket = ticketBox.ticket
                reached.value = true
                if Task.isCancelled { return .refused(gate.admissionClosedReason ?? "cancelled", code: "admission") }
                if let rename {
                    var inner: SectionOutcome = .refused("name commit did not run")
                    do {
                        try MachineDirectory().change(profile: AssistantProfile.selectedName, name: rename,
                            character: change.character.flatMap(AssistantCharacter.init(rawValue:)),
                            mode: IdentityChange.processMode, identityHeld: true,
                            generation: change.nameGeneration, reservation: ticket?.tx,
                            restore: { try KeychainHelper.save(key: nameKey, value: $0) }) { _ in
                                inner = try Self.decisionAndEffects(change, attempt: attempt, holdsBarrier: holdsBarrier,
                                    immediate: immediate, pending: pending, switches: switches, admission: admission,
                                    enterDurable: { gate.enterDurablePhase(token) })
                                guard case .done = inner else { throw DecisionAbort(outcome: inner) }
                            }
                        ticket?.didCommitWithName()
                    } catch let abort as DecisionAbort {
                        return abort.outcome
                    } catch {
                        return .refused(error.localizedDescription, code: "name_refused")
                    }
                    return inner
                }
                if let ticket {
                    var inner: SectionOutcome = .refused("identity commit did not run")
                    do {
                        try ticket.commit {
                            inner = try Self.decisionAndEffects(change, attempt: attempt, holdsBarrier: holdsBarrier,
                                immediate: immediate, pending: pending, switches: switches, admission: admission,
                                enterDurable: { gate.enterDurablePhase(token) })
                            if case .done = inner { return }
                            if case .partial = inner { return }
                            if case .uncertain = inner { return }
                            throw DecisionAbort(outcome: inner)
                        }
                    } catch let abort as DecisionAbort {
                        return abort.outcome
                    }
                    return inner
                }
                if let phone {
                    do {
                        return try await phone.patiently { (began: inout Bool) throws -> SectionOutcome in
                            try phone.withLocks(self, change, barrier: holdsBarrier) { holding, check in
                                began = true
                                let decision = try Self.decisionHolding(holding, change, attempt: attempt, holdsBarrier: holdsBarrier,
                                    immediate: immediate, pending: pending, switches: switches, admission: admission,
                                    enterDurable: { gate.enterDurablePhase(token) },
                                    pickerCheck: {
                                        PickerService.matchesProjection(phone.reservation.intent, scope: phone.owner.access.scope,
                                                                        stored: $0, epoch: change.epoch, projected: $1)
                                    }, phone: phone.reservation, check: check)
                                return phone.finish(decision, attempt: attempt, ticket: pending?.ticket, wrote: holding.wrote)
                            }
                        }
                    } catch { return .refused("Picker authorization unavailable", code: "admission") }
                }
                if let intent = change.pickerIntent {
                    guard let service = self.pickerService else { return .refused("Picker unavailable", code: "unavailable") }
                    do {
                        return try service.withAuthority(intent) {
                            try Self.decisionAndEffects(change, attempt: attempt, holdsBarrier: holdsBarrier,
                                immediate: immediate, pending: pending, switches: switches, admission: admission,
                                enterDurable: { gate.enterDurablePhase(token) },
                                pickerCheck: { service.isCurrent(intent, stored: $0, epoch: change.epoch, projected: $1) })
                        }
                    } catch let refusal as PickerService.Refusal {
                        return .refused("Picker authorization changed", code: refusal.code.rawValue)
                    }
                }
                @MainActor func decide() throws -> SectionOutcome {
                    try Self.decisionAndEffects(change, attempt: attempt, holdsBarrier: holdsBarrier, immediate: immediate,
                        pending: pending, switches: switches, admission: admission,
                        enterDurable: { gate.enterDurablePhase(token) })
                }
                if change.siwc?.kind == .sharedSwitch {
                    return try SIWCSharedSwitch.withRosterLocked(decide)
                }
                return try decide()
              }
              }
            }
            gate.setCancelHandler(token) { phone?.cancelled.revoke(); locked.cancel() }
            section = try await locked.value
        } catch is ShareLockBusy {
            ticket?.abort()
            var r = SettingsCommitResult.refused(ChatGPTShare.busyMessage); r.code = "busy"; r.preDecision = true
            return .finished(r, routeChanged: false, wrote: false)
        } catch {
            ticket?.abort()
            var r = SettingsCommitResult.refused(error is CancellationError
                ? (gate.admissionClosedReason ?? "cancelled; nothing was saved") : "\(error.localizedDescription)")
            if error is CancellationError { r.code = "admission" }
            if error is ProviderAccounts.Busy { r.code = "busy" }
            // A lock that could not be taken: nothing was evaluated.
            r.preDecision = !reached.value
            return .finished(r, routeChanged: false, wrote: false)
        }
        switch section {
        case .needsBarrier:
            ticket?.abort()
            return .needsBarrier
        case .refused(let why, let code):
            ticket?.abort()
            var r = SettingsCommitResult.refused(why)
            r.code = code
            return .finished(r, routeChanged: false, wrote: false)
        case .failed(let why, let code):
            ticket?.abort()
            if phone == nil { Self.finishAttempt(attempt, change: change, pending: pending, state: "failed", message: why) }
            var r = SettingsCommitResult(state: .error, message: why)
            r.code = code
            return .finished(r, routeChanged: false, wrote: false)
        case .uncertain(let why):
            ticket?.abort()
            let written = phone == nil || phone?.wrote == true
            return .finished(SettingsCommitResult(state: .uncertain, message: why), routeChanged: written, wrote: written)
        case .partial(let why):
            if let ticket { if IdentityChange.processMode == .assistant { IdentityChange.deferFinish(ticket) } else { ticket.finish() } }
            Self.finishAttempt(attempt, change: change, pending: pending, state: "partial", message: why)
            return .finished(SettingsCommitResult(state: .partial, message: why), routeChanged: true, wrote: true)
        case .done(let routeChanged, let wroteSecrets, let authWritten, let note):
            if let ticket { if IdentityChange.processMode == .assistant { IdentityChange.deferFinish(ticket) } else { ticket.finish() } }
            if change.wipeAgentMailInstall {
                do { try AgentMailService.wipePrivateInstall() } catch {
                    return .finished(SettingsCommitResult(state: .partial, message: "credential removal incomplete: Briglia's private AgentMail CLI copy: \(error)"),
                                     routeChanged: routeChanged, wrote: true)
                }
            }
            if let mirror = change.webBackendMirror { Prefs.store.set(mirror, forKey: WebSearchBackend.selectionKey) }
            // An admitted activation of a NEW generation clears a sign-out
            // fence left by a partial logout (SIWC plan §3.9 step 6).
            if let op = change.siwc, op.replacementId != nil {
                SIWCFence.shared.unfence(SIWCFence.key(store: URL(fileURLWithPath: op.store), clientId: op.clientId))
            }
            if let op = change.siwc, op.kind == .reactivate {
                SIWCPlanState.userAction(SIWCStore(directory: URL(fileURLWithPath: op.store)), clientId: op.clientId)
            }
            if phone == nil, pending == nil, change.hasAuthEffect || change.pickerIntent != nil {
                Self.finishAttempt(attempt, change: change, pending: nil, state: "applied", message: nil)
            }
            var reply = change.replyObject ?? ["schema": SetupAPICore.schemaVersion, "ok": true]
            if let note { reply["note"] = note }
            return .finished(SettingsCommitResult(state: .applied, reply: reply),
                             routeChanged: routeChanged, wrote: wroteSecrets || authWritten || change.identity != nil)
        }
    }

    /// Immediate commits with an auth effect remove their attempt and add
    /// their result in one write (pending applies do it in `finishPending`).
    nonisolated static func finishAttempt(_ attempt: String, change: PreparedChange, pending: (category: String, ticket: String)?,
                              state: String, message: String?) {
        guard pending == nil else { return }
        _ = try? SettingsPendingStore.update { doc in
            guard doc.attempts[attempt]?.phonePicker == nil, doc.attempts.removeValue(forKey: attempt) != nil else { return }
            doc.appendResult(.init(ticket: nil, clientRequestId: change.id, category: change.category, label: change.label,
                                   state: state, message: message, at: Date()))
        }
    }

    nonisolated static func storesToLock(_ change: PreparedChange) -> [String] {
        var dirs = Set(change.subscriptionExpectations.map(\.store))
        if let op = change.subscription { dirs.insert(op.store) }
        let own = StoragePaths.configRoot.standardizedFileURL.path
        return dirs.map { URL(fileURLWithPath: $0).standardizedFileURL.path }.sorted { a, b in
            if a == own { return b != own }
            if b == own { return false }
            return a < b
        }
    }

    struct ShareLockBusy: Error {}

    /// The list of assistants is the last lock of a shared switch, taken
    /// under the sign-in lock and never waited for there. While somebody
    /// uses the list, every lock is given back, and the next try decides
    /// from the beginning with the list as it is then.
    private static func retryingRoster(_ reached: DecisionReached,
                                       _ attempt: @MainActor () async throws -> SectionOutcome) async throws -> SectionOutcome {
        var end: TimeInterval?
        while true {
            do { return try await attempt() } catch is SIWCSharedSwitch.RosterBusy {
                reached.value = false
                let now = ProcessInfo.processInfo.systemUptime
                let last = end ?? now + AssistantChanges.lockSeconds
                guard now < last else { throw ShareLockBusy() }
                end = last
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// `ChatGPTShare.takeLock` polls synchronously; this takes the same lock
    /// with non-blocking attempts and cancellable sleeps, within the same
    /// overall wait.
    nonisolated static func takeShareLockCancellable() async throws -> ProfileFileLock? {
        let deadline = ProcessInfo.processInfo.systemUptime + ChatGPTShare.waitSeconds
        while true {
            try Task.checkCancellation()
            do { return try ChatGPTShare.takeLock(wait: 0) } catch is ChatGPTShare.Busy {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw ShareLockBusy() }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    nonisolated static func withAuthLocks<T>(_ stores: [String], siwc: [String] = [], _ body: () async throws -> T) async throws -> T {
        guard let first = stores.first else { return try await withSIWCLocks(siwc, body) }
        let store = SubscriptionAuthStore(directory: URL(fileURLWithPath: first, isDirectory: true))
        return try await store.locked { lockOrderForTesting?("legacy:" + first); return try await withAuthLocks(Array(stores.dropFirst()), siwc: siwc, body) }
    }

    /// SIWC locks after the legacy ones, own then shared (SIWC plan §3.9
    /// "Locks": … → legacy auth locks → SIWC locks → secrets.lock).
    nonisolated static func withSIWCLocks<T>(_ stores: [String], _ body: () async throws -> T) async throws -> T {
        guard let first = stores.first else { return try await body() }
        let store = SIWCStore(directory: URL(fileURLWithPath: first, isDirectory: true))
        return try await store.locked { lockOrderForTesting?("siwc:" + first); return try await withSIWCLocks(Array(stores.dropFirst()), body) }
    }

    /// Phone polish §1.4: the removal rule on the store as it is and as this
    /// change would leave it, with the login facts as explicit inputs (the
    /// change's own login transition when it carries one for this
    /// assistant's store or its SIWC selection).
    nonisolated static func removalRefusal(current: [String: String], projected: [String: String], change: PreparedChange,
                                           oldAuth: SubscriptionAuthState?, newAuth: SubscriptionAuthState?,
                                           siwcPlan: SIWCActivationPlan?) -> String? {
        guard ProviderReadiness.enforcesRemoval, ProviderReadiness.isReady(current) else { return nil }
        var before = ProviderReadiness.currentLoginFacts(stored: current)
        var after = ProviderReadiness.currentLoginFacts(stored: projected)
        func usable(_ state: SubscriptionAuthState?) -> Bool { state?.credential != nil && state?.requiresLogin != true }
        if let op = change.subscription,
           URL(fileURLWithPath: op.store).standardizedFileURL.path == SubscriptionSharing.storeDirectory().standardizedFileURL.path {
            before.legacyLogin = usable(oldAuth)
            after.legacyLogin = usable(newAuth)
        }
        if let siwcPlan {
            after.siwcLogin = ChatGPTRoute.isSIWCSelected(stored: projected) && siwcPlan.factsNew.present && siwcPlan.factsNew.usable
        }
        return ProviderReadiness.removalRefusal(before: current, after: projected, auth: (before, after))
    }

    /// Selftest seam: the order in which auth locks were taken (lock-order pin).
    nonisolated(unsafe) static var lockOrderForTesting: ((String) -> Void)?
    /// Development builds only: a save that wrote holds the writer this
    /// many milliseconds more, as a reconciliation that waits for the old
    /// mail poller does.
    static let reconcileHoldKey = "BRIGLIA_TEST_SETTINGS_RECONCILE_HOLD_MS"
    static func reconcileHoldForTesting() async {
        guard adaCLIVersion.hasSuffix("-dev"), let raw = ProcessInfo.processInfo.environment[reconcileHoldKey],
              let ms = UInt64(raw), ms > 0, ms <= 30_000 else { return }
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    nonisolated static func siwcStoresToLock(_ change: PreparedChange) -> [String] {
        guard let op = change.siwc else { return [] }
        return [URL(fileURLWithPath: op.store).standardizedFileURL.path]
    }

    /// Set by a caller in a process of its own for the time of its one
    /// commit: asked as the writer's last write-free act. A text refuses
    /// the commit (nothing is written); nil lets the durable phase begin,
    /// and the caller knows from then on that it has.
    nonisolated(unsafe) static var lastLookBeforeDurable: (() -> String?)?
    /// Set by the Telegram pairing session (a process of its own) for the
    /// time of its one commit: it may write the pairing receipt.
    nonisolated(unsafe) static var pairingReceiptAuthorized = false
    /// Selftests only: runs right before that last look (after the
    /// decision point's own checks).
    nonisolated(unsafe) static var beforeLastLookForTesting: (() -> Void)?

    /// Selftest seams for the durable steps.
    nonisolated(unsafe) static var authStoreForTesting: ((String) -> SubscriptionAuthStore)?
    nonisolated(unsafe) static var afterIntentForTesting: (() throws -> Void)?
    nonisolated(unsafe) static var afterAuthWriteForTesting: (() throws -> Void)?
    nonisolated(unsafe) static var afterSecretsWriteForTesting: (() throws -> Void)?

    nonisolated static func authStore(_ path: String) -> SubscriptionAuthStore {
        authStoreForTesting?(path) ?? SubscriptionAuthStore(directory: URL(fileURLWithPath: path, isDirectory: true))
    }

    /// Takes back the note of an attempt that has written nothing at all.
    nonisolated private static func forget(_ attempt: String) -> Bool {
        do {
            try SettingsPendingStore.update { (doc: inout SettingsPendingStore.Document) -> Void in doc.attempts[attempt] = nil }
            return true
        } catch { return false }
    }

    /// Steps 7–8: the decision point and the durable effects, inside ONE
    /// synchronous secrets-lock section (no await).
    nonisolated private static func decisionAndEffects(_ change: PreparedChange, attempt: String, holdsBarrier: Bool, immediate: Bool,
                                   pending: (category: String, ticket: String)?, switches: SettingsToolSwitches,
                                   admission: () -> String?, enterDurable: () -> Void,
                                   pickerCheck: (([String: String], [String: String]) -> Bool)? = nil) throws -> SectionOutcome {
        try KeychainHelper.withStoreLock { holding -> SectionOutcome in
            try decisionHolding(holding, change, attempt: attempt, holdsBarrier: holdsBarrier, immediate: immediate,
                                pending: pending, switches: switches, admission: admission,
                                enterDurable: enterDurable, pickerCheck: pickerCheck)
        }
    }

    nonisolated private static func decisionHolding(_ holding: KeychainHelper.StoreLockHolding,
                                   _ change: PreparedChange, attempt: String, holdsBarrier: Bool, immediate: Bool,
                                   pending: (category: String, ticket: String)?, switches: SettingsToolSwitches,
                                   admission: () -> String?, enterDurable: () -> Void,
                                   pickerCheck: (([String: String], [String: String]) -> Bool)?,
                                   phone: PhonePickerReservation? = nil,
                                   check: () throws -> Void = {}) throws -> SectionOutcome {
            // 7. Decision point — write-free.
            let epoch: Int
            do { epoch = try ReplacementEpoch.read() } catch { return .refused("\(error)") }
            guard epoch == change.epoch else { return .refused(epochMessage, code: "epoch") }
            if let why = admission() { return .refused(why, code: "admission") }
            let current = holding.store
            guard change.validFormat else { return .refused("Malformed settings change.", code: "conflict") }
            if let provider = change.routePickerProvider {
                let doc = try SettingsPendingStore.read()
                if let intent = change.pickerIntent {
                    guard doc.callerRequests?.contains(where: { $0.id == change.id && $0.digest == intent.digest }) == true,
                          pending == nil || doc.picker?.id == change.id,
                          pickerCheck != nil else { return .refused("Selection changed", code: "stale") }
                }
                if let pending {
                    guard let claim = doc.slots[pending.category]?.active, claim.ticket == pending.ticket,
                          claim.attempt == attempt, claim.change.id == change.id else {
                        return .refused(pickerPendingMessage, code: "conflict")
                    }
                    #if os(macOS) && SWIFT_PACKAGE
                    if let op = change.pickerIntent?.operation, op.target.key == nil {
                        let original = SettingsPendingStore.Staged(ticket: claim.ticket, change: claim.change, stagedAt: claim.claimedAt)
                        guard claim.state == "claimed", claim.change.requestDigest == change.requestDigest,
                              claim.change.storeDigest == change.storeDigest, claim.change.epoch == change.epoch,
                              HostLocalPicker.matches(original, in: doc, scope: .init(computer: op.computer, target: op.target))
                        else { return .refused(pickerPendingMessage, code: "admission") }
                    }
                    #endif
                } else if !doc.slots.values.allSatisfy(\.isEmpty) {
                    return .refused(pickerPendingMessage, code: "conflict")
                }
                if provider == "chatgpt" {
                    let directory = SubscriptionSharing.storeDirectory(stored: current).standardizedFileURL.path
                    guard SIWCSelection.selectsSIWC(SIWCSelection.withSharedOffer(current)) == (change.siwc != nil),
                          change.subscriptionExpectations.allSatisfy({
                              URL(fileURLWithPath: $0.store).standardizedFileURL.path == directory
                          }) else { return .refused(ChatGPTRoute.chooseAgainMessage, code: "conflict") }
                }
            }
            // (0.2.80) A bot removal's displayed-mask guard, against the
            // store as it is now, under its lock: before the generic
            // precondition check (which still runs after it), so a bot
            // replaced since preparation answers `bot_changed`.
            if let guardValue = change.telegramRemoveGuard, let refused = guardValue.maskRefusal(current) {
                return .refused(refused.message, code: refused.code)
            }
            var conflicts: [String] = []
            if ProviderAccounts.enabled, change.storeDigest == nil {
                // Older pending edits only guarded the individual key. They
                // cannot safely take ownership of an entire service group.
                let required = CredentialCatalog.Service.dependencies(of: change.touchedKeys)
                conflicts.append(contentsOf: required.subtracting(change.expected.keys))
            }
            for (key, digest) in change.expected where SettingsDigest.of(current[key]) != digest { conflicts.append(key) }
            if let digest = change.storeDigest, change.storeState(current) != digest, conflicts.isEmpty {
                conflicts.append("other settings")
            }
            if let digest = change.routeDigest, change.routeState(current) != digest, conflicts.isEmpty {
                conflicts.append("other settings")
            }
            guard conflicts.isEmpty else { return .refused(conflictMessage(conflicts.sorted()), code: "conflict") }
            // The live hub keeps refusing Telegram actions (plan B.9): a
            // running daemon's bot changes only through /switchbot.
            if ProcessKind.isDaemon, !change.touchedKeys.isDisjoint(with: [KeychainHelper.telegramBotTokenKey, KeychainHelper.telegramChatIdKey]) {
                return .refused("Briglia is using this Telegram bot right now; use /switchbot to change it.")
            }
            // The Telegram pairing receipt (host contract) is written only by
            // the pairing session, in a process of its own, with its
            // authority set for the time of its one commit. Any other change
            // that would set it (forwarded on the app socket, staged, an
            // edit of the settings file) is refused here, where every commit
            // is decided; one that removes it is not.
            if change.writes[KeychainHelper.telegramPairOperationKey] != nil, !pairingReceiptAuthorized {
                return .refused("Only the Telegram pairing step writes its receipt; nothing was saved.", code: "not_allowed")
            }
            for expectation in change.subscriptionExpectations {
                let state: SubscriptionAuthState?
                do { state = try authStore(expectation.store).read() } catch { return .refused(error.localizedDescription) }
                if expectation.generation.isEmpty {
                    // Prepared against an absent store: still absent.
                    guard state == nil else {
                        return .refused("The ChatGPT login changed after this was prepared; nothing was saved — try again.", code: "conflict")
                    }
                    continue
                }
                guard let state, state.generation == expectation.generation else {
                    return .refused("The ChatGPT login changed after this was prepared; nothing was saved — try again.", code: "conflict")
                }
                if expectation.requireUsable, state.credential == nil || state.requiresLogin == true {
                    return .refused("Sign in to ChatGPT first.", code: "conflict")
                }
                if expectation.requireNoPending, state.pendingLogin != nil {
                    return .refused("Finish the pending ChatGPT login or cancel it first.", code: "conflict")
                }
                if let account = expectation.accountFingerprint,
                   state.credential.map({ SubscriptionSharing.fingerprint($0.account) }) != account {
                    return .refused("The ChatGPT account changed. Read settings again.", code: "conflict")
                }
            }
            var oldAuth: SubscriptionAuthState?
            var newAuth: SubscriptionAuthState?
            var authNote: String?
            if let op = change.subscription {
                do { oldAuth = try authStore(op.store).read() } catch { return .refused(error.localizedDescription) }
                switch op.kind {
                case .publish:
                    guard var state = oldAuth, let pendingId = op.pending, state.pendingLogin == pendingId,
                          let credential = op.credential, let generation = op.projectedGeneration else {
                        return .refused("Login was cancelled or superseded; start login again", code: "conflict")
                    }
                    if let deviceAttempt = op.deviceAttempt, state.deviceChallenge?.pollAttempt != deviceAttempt {
                        return .refused("Login cancelled or superseded; start again")
                    }
                    if op.guardActiveLogin, current[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.chatgpt.rawValue,
                       state.credential != nil, state.requiresLogin != true {
                        return .refused("Sign out or switch away from ChatGPT before replacing its active login.", code: "conflict")
                    }
                    state.commitPending(credential, generation: generation)
                    state.lastAttempt = attempt
                    newAuth = state
                    authNote = "ChatGPT login published"
                case .cancel:
                    guard var state = oldAuth, let pendingId = op.pending, state.pendingLogin == pendingId else {
                        return .refused("Login cancelled or superseded; start again")
                    }
                    guard SubscriptionSharing.pendingOwned(state) else { return .refused(SubscriptionSharing.foreignPendingMessage) }
                    state.clearPending()
                    state.lastAttempt = attempt
                    newAuth = state
                    authNote = "pending login cancelled"
                case .logout:
                    guard let generation = op.projectedGeneration else { return .refused("malformed sign-out") }
                    var tomb = SubscriptionAuthState(generation: generation)
                    tomb.lastAttempt = attempt
                    newAuth = tomb
                    authNote = "signed out"
                }
            }
            // Sign in with ChatGPT activation (SIWC plan §3.9): validated
            // write-free against the exact record it was prepared from.
            var siwcPlan: SIWCActivationPlan?
            if let op = change.siwc {
                if let why = SIWCTypeBoundary.violation(change) { return .refused(why) }
                switch op.kind {
                case .reactivate:
                    // This is a precondition only. The entire edit is one
                    // secrets write, with no registration or token write.
                    guard SIWCSettingsOp.reactivation(stored: SIWCSelection.withSharedOffer(current)) == op else {
                        return .refused(ChatGPTRoute.chooseAgainMessage, code: "conflict")
                    }
                case .activate, .sharedSwitch:
                    guard op.store == SubscriptionSharing.storeDirectory(stored: current).standardizedFileURL.path,
                          op.kind != .sharedSwitch || (change.touchedKeys.isEmpty && !change.wipeAgentMailInstall && change.webBackendMirror == nil &&
                              change.subscriptionExpectations.isEmpty && change.category == "ai") else {
                        return .refused(SIWCSharedSwitch.refusal.message, code: "conflict")
                    }
                    do { siwcPlan = try SIWCActivationPlan.decide(op, attempt: attempt) }
                    catch { return .refused((error as? SIWCError)?.message ?? error.localizedDescription, code: "conflict") }
                }
            }
            // A login published while ChatGPT is the active lane moves the
            // runtime binding with it, in the same secrets mutation: running
            // requests validate the bound generation, so the new login and
            // Briglia's switch to it land together (never a binding left on
            // the replaced generation).
            var secretsDelta = change.secretsDelta
            if let op = change.subscription, op.kind == .publish, let oldGen = oldAuth?.generation, let newGen = newAuth?.generation,
               current[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.chatgpt.rawValue {
                if current[KeychainHelper.openAICompatibleApiKeyKey] == oldGen, secretsDelta[KeychainHelper.openAICompatibleApiKeyKey] == nil {
                    secretsDelta[KeychainHelper.openAICompatibleApiKeyKey] = .some(newGen)
                }
                if current[ProviderProfiles.subscriptionGenerationKey] == oldGen, secretsDelta[ProviderProfiles.subscriptionGenerationKey] == nil {
                    secretsDelta[ProviderProfiles.subscriptionGenerationKey] = .some(newGen)
                }
            }
            var projected = current
            for (k, v) in secretsDelta { if let v { projected[k] = v } else { projected.removeValue(forKey: k) } }
            projected = try holding.prepared(projected)
            var factsOld = change.subscription == nil ? SubscriptionRouteFacts.absent : SubscriptionRouteFacts(oldAuth)
            var factsNew = change.subscription == nil ? SubscriptionRouteFacts.absent : SubscriptionRouteFacts(newAuth)
            if let siwcPlan { factsOld = .siwcOnly(siwcPlan.factsOld); factsNew = .siwcOnly(siwcPlan.factsNew) }
            let routeChanged = change.siwc?.kind == .sharedSwitch || RouteSnapshot.of(stored: current, subscription: factsOld, switches: switches)
                != RouteSnapshot.of(stored: projected, subscription: factsNew, switches: switches)
            // Phone polish §1.4, enforcement point 1: a running Briglia never
            // lets the last usable provider go (menu, setup-api, phone
            // requests, legacy /subscription logout). Write-free, before any
            // durable effect.
            if let why = removalRefusal(current: current, projected: projected, change: change,
                                        oldAuth: oldAuth, newAuth: newAuth, siwcPlan: siwcPlan) {
                return .refused(why, code: "last_provider")
            }
            // (0.2.80) A bot removal's `keep_a_way`, against the store as
            // this change would leave it (the projected phone app switch and
            // phone link key): one change that removes the bot and turns the
            // phone app off, or resets the phone link, is refused. Write-free.
            if let guardValue = change.telegramRemoveGuard, let refused = guardValue.wayRefusal(projected: projected, current: current) {
                return .refused(refused.message, code: refused.code)
            }
            if (routeChanged || change.pickerIntent != nil) && !holdsBarrier && !immediate { return .needsBarrier }

            // The last write-free act. A caller whose cancellation arrives on
            // another thread (the Telegram pairing step of a managing
            // program) is asked here, in this same step: a cancel seen up
            // to this look saves nothing, and one that comes after it finds
            // the batch being written.
            Self.beforeLastLookForTesting?()
            if change.pickerIntent != nil {
                guard pickerCheck?(current, projected) == true else { return .refused("Selection changed", code: "stale") }
                if let why = admission() { return .refused(why, code: "admission") }
            }
            if let why = Self.lastLookBeforeDurable?() { return .refused(why, code: "admission") }
            // 8. Durable effects, in order. After 8.1 nothing restarts.
            enterDurable()
            let journal = change.hasAuthEffect || pending != nil || change.pickerIntent != nil
            let category = pending?.category ?? change.category
            if journal {
                var record = SettingsPendingStore.Attempt(
                    attempt: attempt, operation: pending == nil ? "commit" : "pending-apply", category: category,
                    ticket: pending?.ticket, clientRequestId: change.id, label: change.label,
                    authEffect: change.subscription != nil, authKind: change.subscription?.kind.rawValue ?? (change.siwc.map { "siwc-" + $0.kind.rawValue }),
                    storePath: change.subscription?.store,
                    oldEvidence: change.subscription.map { _ in SettingsPendingStore.AuthEvidence(oldAuth) },
                    projectedEvidence: newAuth.map { SettingsPendingStore.AuthEvidence($0) },
                    secretsKeys: change.touchedKeys.sorted(), steps: ["intent"], direction: nil, retirement: nil,
                    startedAt: Date(), siwcEffects: siwcPlan?.effects)
                record.phonePicker = phone?.binding
                do {
                    try SettingsPendingStore.update { doc in
                        // Keep the marker of an unconfirmed phone attempt
                        // until exclusive recovery can classify it.
                        guard !doc.attempts.values.contains(where: { $0.category == category && $0.phonePicker != nil })
                        else { throw PhonePrivateFile.Unknown() }
                        try phone?.begin(in: &doc, attempt: attempt, ticket: pending?.ticket)
                        try check()
                        doc.attempts[attempt] = record
                        if let intent = change.pickerIntent {
                            doc.picker = PickerReceipt(id: change.id, body: intent.body)
                        }
                    }
                } catch {
                    if phone != nil {
                        // A rename might already be visible. Only an absent
                        // intent permits the caller to record a refusal.
                        if let doc = try? SettingsPendingStore.serializedRead(), doc.attempts[attempt] == nil {
                            return .refused("Selection not admitted", code: "admission")
                        }
                        return .uncertain("The selection could not be confirmed.")
                    }
                    return .refused("The settings change couldn't be recorded (\(error)); nothing was saved.")
                }
                do { try afterIntentForTesting?() } catch { return .failed("interrupted before saving (\(error))") }
            }
            var authWritten = false
            // "Visible" vs "confirmed durable" (round-7 note): a replaced but
            // unconfirmed write is handled as written and reported as such.
            var unconfirmed = false
            if let op = change.subscription, let newAuth {
                switch authStore(op.store).writePhased(newAuth) {
                case .written: authWritten = true
                case .writtenUnconfirmed: authWritten = true; unconfirmed = true
                case .notWritten(let error):
                    return .failed("interrupted before saving: \(error.localizedDescription)")
                }
                SettingsSupersede.subscriptionChanged(store: op.store, excludingAttempt: attempt)
                do { try afterAuthWriteForTesting?() } catch {
                    return .partial("partly applied: ChatGPT login \(authNote ?? "changed"); settings not saved")
                }
            }
            if let siwcPlan, let op = change.siwc {
                do { try siwcPlan.apply() } catch {
                    // Codex C-R2: a failure AFTER a replacement is not
                    // "nothing happened". Re-read every effect's evidence.
                    let why = (error as? SIWCError)?.message ?? "\(error)"
                    let evidence = siwcPlan.evidence()
                    if evidence.allSatisfy({ $0 == .notApplied }) {
                        return .failed("interrupted before saving: \(why)")
                    }
                    if evidence.contains(.applied) { SettingsSupersede.subscriptionChanged(store: op.store, excludingAttempt: attempt) }
                    if evidence.contains(.unknown) {
                        // Unresolved: the journal is kept for startup recovery.
                        return .uncertain("Briglia couldn't confirm what was saved while switching ChatGPT (\(why)); check ChatGPT in the menu.")
                    }
                    guard evidence.allSatisfy({ $0 == .applied }) else {
                        return .partial("partly applied: Sign in with ChatGPT login switched only in part (\(why)); settings not saved")
                    }
                    // Every effect is visible, durability unconfirmed: handled
                    // as written and reported as such.
                    unconfirmed = true
                }
                authWritten = true
                authNote = "Sign in with ChatGPT login activated"
                SettingsSupersede.subscriptionChanged(store: op.store, excludingAttempt: attempt)
                // The pointer and approval are one complete journaled effect.
                // Even this assistant follows lazily. No secrets step or marker.
                if op.kind == .sharedSwitch {
                    return .done(routeChanged: true, wroteSecrets: false, authWritten: true,
                                 note: unconfirmed ? "saved; the disk did not confirm the write is durable" : nil)
                }
                do { try afterAuthWriteForTesting?() } catch {
                    return .partial("partly applied: ChatGPT login \(authNote ?? "changed"); settings not saved")
                }
            }
            var delta = secretsDelta
            if journal { delta[attemptMarkerKey(category)] = .some(attempt) }
            do {
                try holding.mutateHolding(delta)
            } catch is PrivateStorage.ReplacedButNotDurable {
                // Visible: handled as written.
                unconfirmed = true
            } catch {
                if authWritten { return .partial("partly applied: ChatGPT login \(authNote ?? "changed"); settings not saved (\(error.localizedDescription))") }
                // Another assistant has its settings in hand, and nothing at
                // all was saved. A change that has waited goes on waiting:
                // without its note in the journal it is put back.
                if error is ProviderAccounts.Busy, pending != nil, phone == nil, forget(attempt) {
                    return .refused(error.localizedDescription, code: "busy")
                }
                return .failed("interrupted before saving: \(error.localizedDescription)", code: error is ProviderAccounts.Busy ? "busy" : nil)
            }
            if phone != nil && unconfirmed { return .uncertain("The selection could not be confirmed.") }
            do { try afterSecretsWriteForTesting?() } catch { return .done(routeChanged: routeChanged, wroteSecrets: true, authWritten: authWritten, note: nil) }
            if journal {
                _ = try? SettingsPendingStore.update { doc in
                    doc.attempts[attempt]?.steps.append("secrets-done")
                    if let category = pending?.category, var slot = doc.slots[category], slot.active?.attempt == attempt {
                        slot.active?.state = "persisted"
                        doc.slots[category] = slot
                    }
                }
            }
            return .done(routeChanged: routeChanged, wroteSecrets: holding.wrote, authWritten: authWritten,
                         note: unconfirmed ? "saved; the disk did not confirm the write is durable" : nil)
    }
}

/// Hosts that want a scheduler kick when the token is released.
@MainActor
protocol SettingsApplyKicking: AnyObject {
    func kickSettingsApply()
}

/// Which kind of process runs (the decision point refuses a bot change in a
/// running daemon: use /switchbot).
enum ProcessKind {
    nonisolated(unsafe) static var isDaemon = false
}

// MARK: - Superseding observer (B.5)

/// Drops staged changes a later write invalidates. Registered by the owner
/// (`KeychainHelper.writeObserver`); runs synchronously in write order,
/// inside the writer's locks, and persists each drop before returning.
/// Carries the identity ticket into the lock child (same actor).
final class TicketBox: @unchecked Sendable {
    let ticket: IdentityChange.Ticket?
    init(_ ticket: IdentityChange.Ticket?) { self.ticket = ticket }
}

/// Set once the transaction reached its decision point (inside every lock).
final class DecisionReached: @unchecked Sendable { var value = false }

enum SettingsSupersede {
    /// Same-account automatic rebinding and other maintenance writes
    /// (route-neutral) never supersede.
    @TaskLocal static var maintenanceWrite = false

    /// Selftest seam: observed drops.
    nonisolated(unsafe) static var onDropForTesting: ((String) -> Void)?

    static func install() {
        KeychainHelper.preWriteGuard = { keys, after in try guardSecretsWrite(keys, after: after) }
        KeychainHelper.writeObserver = { keys, after in secretsChanged(keys, after: after) }
    }

    static func uninstall() { KeychainHelper.writeObserver = nil; KeychainHelper.preWriteGuard = nil }

    /// A write of a key in a staged change's preconditions or write set
    /// invalidates it — by the EVENT, so A→B→A supersedes too. A change
    /// prepared from the whole store is also invalidated when the store's
    /// route state (route values, credential presence) or, for a
    /// transaction basis, its values no longer match.
    static func invalidation(_ keys: Set<String>, after: [String: String]) -> ((PreparedChange) -> Bool)? {
        let relevant = keys.filter { !$0.hasPrefix(SettingsWriter.attemptMarkerPrefix) }
        guard !relevant.isEmpty else { return nil }
        return { change in
            if !relevant.isDisjoint(with: Set(change.expected.keys).union(change.touchedKeys)) { return true }
            if let basis = change.storeDigest, change.storeState(after) != basis { return true }
            if let basis = change.routeDigest { return change.routeState(after) != basis }
            return false
        }
    }

    struct InvalidationNotRecorded: Error, LocalizedError, CustomStringConvertible {
        enum Cause { case notRecordable, pendingUnreadable }
        var cause: Cause = .notRecordable
        var description: String {
            switch cause {
            case .notRecordable:
                return "this would supersede a waiting settings change, and that can't be recorded on disk right now (the settings-pending and settings-invalidated files can't be written); nothing was saved"
            case .pendingUnreadable:
                return "the waiting settings changes can't be read (\(SettingsPendingStore.url.path)), so it isn't known whether this would supersede one; nothing was saved"
            }
        }
        var errorDescription: String? { description }
    }

    /// BEFORE a secrets write (inside the store locks, Codex R3-2): every
    /// staged change the write invalidates is dropped durably first; when
    /// the pending file can't be written its id goes to the tombstone file;
    /// when neither can be written the write is refused — so an invalidation
    /// is never only in memory. A damaged pending file (staged state
    /// unknown) refuses too.
    static func guardSecretsWrite(_ keys: Set<String>, after: [String: String]) throws {
        guard !maintenanceWrite, let invalidated = invalidation(keys, after: after) else { return }
        let present: Bool
        do { present = try SettingsPendingStore.presence() } catch { throw InvalidationNotRecorded(cause: .pendingUnreadable) }
        guard present else { return }
        let doc: SettingsPendingStore.Document
        do { doc = try SettingsPendingStore.read() } catch { throw InvalidationNotRecorded(cause: .pendingUnreadable) }
        let hit = doc.slots.values.compactMap { $0.staged?.change }.filter(invalidated).map(\.id)
        guard !hit.isEmpty else { return }
        do { try applyDrops(invalidated); return } catch {
            print("[Settings] could not record a superseded waiting change: \(error)")
        }
        do { try writeTombstonesStrict(readTombstonesStrict().union(hit)) } catch { throw InvalidationNotRecorded() }
        unflushedLock.lock(); unflushed.append(invalidated); unflushedLock.unlock()
    }

    /// After a write: anything the guard did not already settle (the guard
    /// is the authority; this is the same rule, best effort).
    static func secretsChanged(_ keys: Set<String>, after: [String: String]) {
        guard !maintenanceWrite, let invalidated = invalidation(keys, after: after) else { return }
        dropStaged(invalidated)
    }

    /// A user-requested login, logout or scope change of `store`.
    static func subscriptionChanged(store: String, excludingAttempt: String? = nil) {
        guard !maintenanceWrite else { return }
        let path = URL(fileURLWithPath: store).standardizedFileURL.path
        dropStaged { change in
            if let op = change.subscription, URL(fileURLWithPath: op.store).standardizedFileURL.path == path { return true }
            if let op = change.siwc, URL(fileURLWithPath: op.store).standardizedFileURL.path == path { return true }
            return change.subscriptionExpectations.contains { URL(fileURLWithPath: $0.store).standardizedFileURL.path == path }
        }
    }

    // Invalidations that could not be persisted (Codex live-menu R1-4,
    // R2-2). Until they are, every commit, every Telegram settings command
    // and every pending apply first retries them and refuses when that still
    // fails: a stale staged change is never applied and no later write
    // (A→B→A) can make it look valid again. The ids of the staged changes
    // they hit are also kept in `dataRoot/settings-invalidated.json` (a
    // different folder than the pending file), so an owner that exits and
    // a new one that starts keep honouring them. A write whose invalidation
    // can be recorded in neither file is refused before it happens
    // (`guardSecretsWrite`), so no invalidation lives only in memory.
    private static let unflushedLock = NSLock()
    nonisolated(unsafe) private static var unflushed: [(PreparedChange) -> Bool] = []

    static var tombstoneURL: URL { StoragePaths.dataRoot.appendingPathComponent("settings-invalidated.json") }

    /// Absent = no invalidations; an existing file that can't be read or
    /// decoded is UNKNOWN and throws (Codex R3-1): never "empty".
    static func readTombstonesStrict() throws -> Set<String> {
        // Only a verified "not found" is absence (Codex R4-1): a path that
        // can't be looked up (an unsearchable data folder, EACCES) is unknown.
        var st = stat()
        if lstat(tombstoneURL.path, &st) != 0 {
            let err = errno
            if err == ENOENT { return [] }
            throw TombstoneUnknown(reason: String(cString: strerror(err)))
        }
        let data = try Data(contentsOf: tombstoneURL)
        return Set(try JSONDecoder().decode([String].self, from: data))
    }

    struct TombstoneUnknown: Error, LocalizedError {
        let reason: String
        var errorDescription: String? { "the settings-invalidated file can't be checked (\(reason))" }
    }

    /// True unless the tombstone is verified absent.
    private static var tombstoneMaybePresent: Bool {
        var st = stat()
        return lstat(tombstoneURL.path, &st) == 0 || errno != ENOENT
    }

    /// Best-effort view for tests and /status (unknown → empty).
    static func tombstonedIds() -> Set<String> { (try? readTombstonesStrict()) ?? [] }

    private static func writeTombstonesStrict(_ ids: Set<String>) throws {
        if ids.isEmpty {
            if unlink(tombstoneURL.path) != 0, errno != ENOENT {
                throw TombstoneUnknown(reason: String(cString: strerror(errno)))
            }
            return
        }
        let data = try JSONEncoder().encode(ids.sorted())
        try PrivateStorage.ensureDirectory(StoragePaths.dataRoot)
        _ = try PrivateStorage.writeAtomically(data, to: tombstoneURL, mode: 0o600)
    }

    static var hasUnflushedInvalidations: Bool {
        unflushedLock.lock()
        let inMemory = !unflushed.isEmpty
        unflushedLock.unlock()
        return inMemory || tombstoneMaybePresent
    }

    static let unflushedMessage = "A waiting settings change could not be cancelled on disk (the settings-pending file can't be written), so nothing more is saved until that is fixed. Check the configuration folder's permissions and free space, then try again."

    /// Retries the failed invalidations; throws when they still can't be saved.
    static func flushUnflushedInvalidations() throws {
        unflushedLock.lock()
        let pending = unflushed
        unflushedLock.unlock()
        let ids = try readTombstonesStrict()
        guard !pending.isEmpty || !ids.isEmpty || tombstoneMaybePresent else { return }
        // Unknown pending state throws here: the evidence is kept (R5-1).
        if try SettingsPendingStore.presence() {
            try applyDrops { change in ids.contains(change.id) || pending.contains { $0(change) } }
        }
        try writeTombstonesStrict([])
        unflushedLock.lock()
        unflushed.removeFirst(min(pending.count, unflushed.count))
        unflushedLock.unlock()
    }

    /// Selftest seam: a new owner process (the in-memory record is gone).
    static func _testForgetInMemory() { unflushedLock.lock(); unflushed = []; unflushedLock.unlock() }

    /// `/deleteuserdata` and Mind import: the pending file is gone, so are
    /// the invalidations that referred to it.
    static func discardInvalidations() {
        unflushedLock.lock(); unflushed = []; unflushedLock.unlock()
        try? FileManager.default.removeItem(at: tombstoneURL)
    }

    private static func dropStaged(_ invalidated: @escaping (PreparedChange) -> Bool) {
        // Absent: nothing staged. Unknown: treated like a failed drop.
        guard (try? SettingsPendingStore.presence()) != false else { return }
        do { try applyDrops(invalidated) } catch {
            print("[Settings] could not record a superseded waiting change: \(error)")
            unflushedLock.lock(); unflushed.append(invalidated); unflushedLock.unlock()
            // Reads still work when writes don't: remember WHICH staged
            // changes were invalidated, outside the pending file.
            if let doc = try? SettingsPendingStore.read() {
                let hit = doc.slots.values.compactMap { $0.staged?.change }.filter(invalidated).map(\.id)
                if !hit.isEmpty, let known = try? readTombstonesStrict() { try? writeTombstonesStrict(known.union(hit)) }
            }
        }
    }

    private static func applyDrops(_ invalidated: (PreparedChange) -> Bool) throws {
        var choice = false
        try SettingsPendingStore.update { doc in
            for (category, var slot) in doc.slots {
                guard let staged = slot.staged, invalidated(staged.change) else { continue }
                slot.staged = nil
                doc.slots[category] = slot.isEmpty ? nil : slot
                doc.appendResult(.init(ticket: staged.ticket, clientRequestId: staged.change.id, category: category,
                                       label: staged.change.label, state: "dropped",
                                       message: SettingsWriter.supersededMessage, at: Date()))
                if staged.change.pickerIntent != nil { choice = true }
                onDropForTesting?(staged.ticket)
            }
        }
        if choice { SettingsWriter.noteDropped(.pickerRefusal(.stale)) }
    }
}
