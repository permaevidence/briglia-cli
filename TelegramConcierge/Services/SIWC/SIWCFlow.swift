import Foundation

// The Sign in with ChatGPT sign-in session of THIS process (SIWC plan §3.2,
// §3.4, §3.10, stage D). The process that owns the attempt owns its PKCE
// verifier, its 127.0.0.1 listener and its paste-back: the running daemon
// when there is one (the menu's live hub, Telegram, and forwarded terminal
// and setup-api requests), otherwise the menu / terminal / setup-api process
// itself, which publishes through a short offline commit.
//
// The flow: start (pending marker, host reservation, listener on an
// OS-chosen port) → the user signs in (browser callback, or a pasted
// address) → exchange + ID-token check → `commitSIWCSave` (route-neutral) →
// a FRESHLY prepared activation through the one settings writer (D: now when
// idle, staged when busy). The session always carries the plain link.

/// Where the settings writer of this process is (daemon or a short offline
/// lease). Save, cancel and sign-out are writer entry points that are never
/// a `PreparedChange`, so they cannot be forwarded as one.
@MainActor
struct SIWCWriterAccess {
    var run: (_ body: (SettingsWriter) async -> Void) async -> String?

    /// The daemon's writer, or the offline owner under a short lease. A
    /// daemon that started during the sign-in wait makes the short lease
    /// fail: the save is refused (nothing written, tokens revoked best
    /// effort) and the user signs in again in the running Briglia.
    static let live = SIWCWriterAccess(run: { body in
        if let writer = SettingsClient.inProcessWriter { await body(writer); return nil }
        await OfflineCommitQueue.acquire()
        defer { OfflineCommitQueue.release() }
        @MainActor func local() async -> String? {
            do { try SettingsRecovery.run() } catch { return "The waiting settings changes can't be read (\(error)); nothing was saved." }
            let installed = KeychainHelper.writeObserver == nil
            if installed { SettingsSupersede.install() }
            defer { if installed { SettingsSupersede.uninstall() } }
            await body(OfflineOwner.writer)
            return nil
        }
        if InstanceLease.isHeldInThisProcess { return await local() }
        let replacement: ProfileFileLock?
        switch MemoryReplacementLock.shared(waitSeconds: MemoryReplacementLock.standaloneWaitSeconds) {
        case .admitted(let lock): replacement = lock
        case .busy: return MemoryReplacementLock.busyMessage
        case .failed(let why): return why
        }
        defer { replacement?.release() }
        switch await InstanceLease.acquire(label: "settings-commit", waitSeconds: 2) {
        case .success(let lease):
            defer { lease.release() }
            return await local()
        case .failure:
            return SIWCFlow.ownerChangedMessage
        }
    })
}

@MainActor
final class SIWCFlow {
    static let shared = SIWCFlow()
    init() {}

    enum Mode: String { case browser, paste }

    /// What every surface shows. `message` is always a fixed string.
    struct Status: Equatable {
        /// idle | waiting | finishing | done | failed | cancelled
        var state = "idle"
        var mode: Mode? = nil
        var url: String? = nil
        var expiresAt: Int? = nil
        var message: String? = nil
        /// signed_in | pending | saved | plan_usage_off | browser_error | browser_failed | expired | refused | error
        var outcome: String? = nil
        /// First sign-in with plan usage (§3.2 step 10): show "You're using your ChatGPT plan".
        var firstUse = false
        /// A legacy ChatGPT login exists in this store (offer its local sign-out).
        var legacyLoginKept = false
        /// The store's pending sign-in id (not a secret; the verifier never leaves this process).
        var pending: String? = nil

        var json: [String: Any] {
            var out: [String: Any] = ["state": state, "first_use": firstUse]
            if let pending { out["pending"] = pending }
            if let mode { out["mode"] = mode.rawValue }
            if let url { out["url"] = url }
            if let expiresAt { out["expires_at"] = expiresAt }
            if let message { out["message"] = message }
            if let outcome { out["outcome"] = outcome }
            if legacyLoginKept { out["legacy_login_kept"] = true }
            return out
        }
    }

    // MARK: Fixed messages (§2.1, §3.2, §3.4)

    static let ownerChangedMessage = "Briglia started while you were signing in, so this sign-in wasn't saved. Sign in again from the running Briglia (briglia menu or /subscription login)."
    static let alreadyWaitingMessage = "A ChatGPT sign-in is already waiting; finish it or cancel it first."
    static let browserFailedHelp = "If ChatGPT showed an error page, the message there explains why (for example an account or workspace policy). Briglia didn't receive a reason. You can try again, use another account, or choose a different route in settings."
    static let cancelledInBrowser = "Sign-in was cancelled in the browser."
    static let policyDenied = "ChatGPT refused this sign-in because of an account or workspace policy (3p_delegated_access_policy_denied). Briglia hasn't changed anything. You can try another ChatGPT account, ask your workspace admin, or choose a different route in settings."
    static let unrecognizedRefusal = "ChatGPT refused this sign-in (unrecognized reason). Briglia hasn't changed anything."
    static let pasteHint = "Paste the address within about 5 minutes."
    static let cancelledMessage = "ChatGPT sign-in cancelled."
    static let saveUnconfirmedMessage = "Briglia couldn't confirm that the sign-in was saved. Your assistants still use the previous ChatGPT account."
    static let switchUnconfirmedMessage = "You're signed in, but it isn't confirmed that all assistants use the new account. Check ChatGPT in briglia menu."
    /// The reason stands between the two.
    static let notUsedYet = (lead: "You're signed in, but this assistant doesn't use ChatGPT yet: ",
                             end: " Choose “Use ChatGPT for Briglia” in briglia menu, or send /subscription use.")
    static let savedNotSwitchedMessage = "Sign-in cancelled. ChatGPT had already returned the login, so it is saved, but Briglia did not switch to it. Use /subscription use or “Use ChatGPT” in briglia menu if you want it."
    static let cancelWhileFinishingMessage = "Cancelling. This ChatGPT sign-in was already finishing, so Briglia won't switch to it; its own result message follows."
    static let cancelledElsewhere = "This ChatGPT sign-in was cancelled (a memory operation or a reset stopped it). Start it again."
    static let firstUseNotice = "You're using your ChatGPT plan. Briglia appears in ChatGPT Settings → Usage, where you can set its limit (Manage usage: chatgpt.com/settings/usage). " + SIWCPlanState.creditsNote
    static let telegramCaveat = "The sign-in code passes through Telegram's servers; the menu on the computer (or the phone app) avoids that when you can use it."

    static func refusalMessage(_ recognized: String?) -> String {
        switch recognized {
        case "access_denied": return cancelledInBrowser
        case "3p_delegated_access_policy_denied": return policyDenied
        case let code?: return "ChatGPT refused this sign-in (\(code)). Briglia hasn't changed anything."
        case nil: return unrecognizedRefusal
        }
    }

    // MARK: Seams (selftests)

    var makeSignIn: () -> SIWCSignIn = { SIWCSignIn(store: SIWCStore.resolved()) }
    var writer = SIWCWriterAccess.live
    /// The activation commit; `stillValid` reaches the writer's decision
    /// point (a cancelled or superseded sign-in never activates, Codex D-R2).
    var commitActivation: (PreparedChange, (@Sendable () throws -> Void)?) async -> SettingsCommitResult = {
        await SettingsClient.commit($0, stillValid: $1)
    }
    /// Exchange + ID-token check (stage A); a selftest may answer it.
    var exchange: (SIWCSignIn, SIWCAttempt, String, String) async throws -> SIWCSignInResult = { signIn, attempt, code, clientId in
        try await signIn.exchange(attempt, code: code, clientId: clientId)
    }
    var startListener: Bool = true
    var pollNanos: UInt64 = 200_000_000
    var clock: () -> Int = { Int(Date().timeIntervalSince1970) }

    // MARK: Session

    /// Lock-protected: read at the writer's decision point (any actor).
    final class Validity: @unchecked Sendable {
        private let lock = NSLock()
        private var revoked = false
        func revoke() { lock.lock(); revoked = true; lock.unlock() }
        var isRevoked: Bool { lock.lock(); defer { lock.unlock() }; return revoked }
        func check() throws { if isRevoked { throw SIWCError(.local, SIWCFlow.cancelledMessage) } }
    }

    private final class Session {
        let validity = Validity()
        let id = UUID()
        let attempt: SIWCAttempt
        let signIn: SIWCSignIn
        let listener: SIWCCallbackListener?
        let mode: Mode
        let epoch: Int
        let confirmedSharedSwitch: String?
        var task: Task<Void, Never>?
        /// (0.2.80) The attempt's one final answer, fixed (with its
        /// `pending`) the moment it ends, before cleanup runs. Every waiter,
        /// the finish callback, the operation that ended it and every request
        /// naming it get exactly this value.
        var final: Status?
        var finished: Bool { final != nil }
        /// Cleanup after the end (listener, marker, reservation, activity) is
        /// done; waiters resume only then.
        var cleaned = false
        /// A callback or a paste is being handled: a second one is ignored
        /// (claimed synchronously, before the first suspension).
        var claimed = false
        var waiters: [CheckedContinuation<Status, Never>] = []
        var onFinish: ((Status) -> Void)?
        /// The authority of the request whose paste is being finished (a
        /// phone's `siwc finish`): checked at the save's last write-free
        /// decision and at the activation's decision point (Codex S9b round
        /// 1, C1). nil for every other paste.
        var authority: (@Sendable () throws -> Void)?
        /// The same question, asked where nothing is locked: it waits for a
        /// file that is only in use, which `authority` can't tell from a no.
        var settled: (@MainActor @Sendable () async -> Bool)?
        init(attempt: SIWCAttempt, signIn: SIWCSignIn, listener: SIWCCallbackListener?, mode: Mode, epoch: Int,
             confirmedSharedSwitch: String?) {
            self.attempt = attempt; self.signIn = signIn; self.listener = listener; self.mode = mode; self.epoch = epoch
            self.confirmedSharedSwitch = confirmedSharedSwitch
        }
    }

    private var session: Session?
    private(set) var status = Status()
    /// (0.2.80) The final answer of the last attempt that ended, kept apart
    /// from `status` (a later refused start does not erase it): what a
    /// request naming that attempt is answered with.
    private(set) var lastFinal: Status?
    /// A start is between its check and its session (it suspends there): a
    /// second start is refused, as during a wait.
    private var starting = false

    /// Selftests only: named suspension points (`start` after the
    /// reservation, `end` after the final is fixed and before cleanup,
    /// `watch` after the listener's `take()` returned a callback).
    nonisolated(unsafe) static var suspendForTesting: (@MainActor (String) async -> Void)?
    /// The pending sign-in of this process is still waiting for the user.
    var isWaiting: Bool { session != nil && status.state == "waiting" }

    /// Start a sign-in. `consent` = "enable plan usage" (prompt=consent);
    /// `newRegistration` = "register Briglia again" / another account.
    /// Only pass the proposal's confirmation after showing all its names
    /// and getting explicit approval. It requests a fresh registration.
    func start(mode: Mode, consent: Bool = false, newRegistration: Bool = false,
               confirmedSharedSwitch: String? = nil, opensLink: Bool = false,
               onFinish: ((Status) -> Void)? = nil) async -> Status {
        if starting || (session != nil && ["waiting", "finishing", "cancelling"].contains(status.state)) {
            return fail(Self.alreadyWaitingMessage, outcome: "refused", keepSession: true)
        }
        if SIWCEndpoint.disabledByEnvironment() { return fail(SIWCEndpoint.disabledMessage, outcome: "refused") }
        let epoch: Int
        do { epoch = try ReplacementEpoch.read() } catch { return fail("Briglia's settings can't be read; nothing was started.", outcome: "refused") }
        // (0.2.80) Reserved before the first suspension: two starts can no
        // longer both pass the check above.
        starting = true
        defer { starting = false }
        if let hook = Self.suspendForTesting { await hook("start") }
        let signIn = makeSignIn()
        let expected: SIWCRegistration?
        do {
            let scope = try SIWCSurface.checkedScope(signIn.store)
            let regs = try signIn.store.readRegistrations()
            let file = try signIn.store.readTokens()
            expected = newRegistration || confirmedSharedSwitch != nil ? nil : SIWCSurface.reusableRegistration(regs, tokens: file)
            if expected == nil, scope == .own {
                return fail("New ChatGPT sign-ins use the shared account on this computer.", outcome: "refused")
            }
            if let confirmedSharedSwitch {
                guard let regs, let file, try SIWCSharedSwitch.requiresConfirmation(),
                      try SIWCSharedSwitch.proposal(store: signIn.store, registrations: regs, file: file).confirmation == confirmedSharedSwitch
                else { throw SIWCSharedSwitch.refusal }
            } else if expected == nil, regs?.active != nil, try SIWCSharedSwitch.requiresConfirmation() {
                throw SIWCSharedSwitch.refusal
            }
        } catch { return fail(SIWCSharedSwitch.refusal.message, outcome: "refused") }
        var listener: SIWCCallbackListener? = nil
        var port = 0
        if startListener {
            let l = SIWCCallbackListener()
            do { port = try await l.start() } catch { return fail("Briglia couldn't open its local sign-in address; nothing was started.", outcome: "refused") }
            listener = l
        } else {
            port = Int.random(in: 49152...65000)
        }
        let attempt: SIWCAttempt
        do { attempt = try await signIn.start(port: port, expectedClientId: expected?.clientId, consent: consent) } catch {
            await listener?.stop()
            return fail((error as? SIWCError)?.message ?? "\(error)", outcome: "refused")
        }
        await listener?.arm(attempt.expectation)
        guard (try? SIWCSurface.checkedScope(signIn.store)) != nil else {
            await listener?.stop()
            // Release this exact marker even if the starter was cancelled.
            await Task { await signIn.cancel(attempt) }.value
            return fail(SIWCSharedSwitch.refusal.message, outcome: "refused")
        }
        let s = Session(attempt: attempt, signIn: signIn, listener: listener, mode: mode, epoch: epoch,
                        confirmedSharedSwitch: confirmedSharedSwitch)
        s.onFinish = onFinish
        session = s
        status = Status(state: "waiting", mode: mode, url: SIWCSignIn.authorizeURL(attempt), expiresAt: attempt.expiresAt,
                        message: mode == .paste ? Self.pasteHint : nil)
        status.pending = attempt.pending
        s.task = Task { @MainActor [weak self] in await self?.watch(s) }
        // Only the immediate local opener gets this copy. Polls, paste
        // replies, callbacks and every other surface use the plain status.
        if opensLink, mode == .browser, let expected,
           let link = signIn.localAuthorizeURL(attempt, registration: expected) {
            var response = status
            response.url = link
            return response
        }
        return status
    }

    /// Poll the listener until a callback, the expiry or a cancel.
    private func watch(_ s: Session) async {
        while !Task.isCancelled, session === s, !s.finished {
            // Cancelled from outside (Mind import / wipe quiescence).
            if !SIWCActivity.shared.has(s.attempt.id) {
                await end(s, state: "cancelled", message: Self.cancelledElsewhere, outcome: "cancelled", cancelAttempt: false)
                return
            }
            if clock() >= s.attempt.expiresAt {
                await end(s, state: "failed", message: CallbackPaste.Rejection.expired.rawValue + " " + Self.browserFailedHelp, outcome: "expired")
                return
            }
            if let outcome = await s.listener?.take() {
                // (0.2.80) A paste may have claimed the attempt (or a cancel
                // revoked it) while `take()` was suspended: then the paste
                // or the cancel decides, and this callback is not used.
                if let hook = Self.suspendForTesting { await hook("watch") }
                guard !Task.isCancelled, session === s, !s.finished, !s.claimed, !s.validity.isRevoked else { return }
                // A memory operation took the attempt away meanwhile (it
                // does not revoke it): settled as at the top of the loop.
                guard SIWCActivity.shared.has(s.attempt.id) else {
                    await end(s, state: "cancelled", message: Self.cancelledElsewhere, outcome: "cancelled", cancelAttempt: false)
                    return
                }
                await handle(outcome, s)
                return
            }
            try? await Task.sleep(nanoseconds: pollNanos)
        }
    }

    /// A pasted callback address (Telegram, terminal, setup-api, a phone).
    /// Returns the fixed reply; the text itself is never echoed, logged or
    /// stored. `authority`: the pasting request's own (a phone's `finish`),
    /// carried to the save's and the activation's decisions; nil for every
    /// other caller, whose paths are as they were.
    func paste(_ text: String, authority: (@Sendable () throws -> Void)? = nil) async -> String {
        await pasteResult(text, authority: authority).reply
    }

    /// (0.2.80) What a paste did, about the attempt it acted on, never a
    /// later one's:
    /// - `reply`: the fixed reply;
    /// - `status`: that attempt's final answer when the paste ended it, its
    ///   current status when it continues (waiting, finishing, cancelling),
    ///   `status` when no attempt was live;
    /// - `endedAttempt`: this call ended a live attempt, even without a callback.
    /// - `reportedByFinish`: the paste ended an attempt whose own finish
    ///   callback reports the outcome (its result message).
    struct PasteResult {
        var reply: String
        var status: Status
        var endedAttempt = false
        var reportedByFinish = false
    }

    func pasteResult(_ text: String, authority: (@Sendable () throws -> Void)? = nil,
                     settled: (@MainActor @Sendable () async -> Bool)? = nil) async -> PasteResult {
        guard let s = session, !s.finished else {
            // Caught with no attempt live (never started, ended, after a
            // restart): today's answer.
            return PasteResult(reply: noneWaitingReply(text, after: status), status: status)
        }
        guard status.state == "waiting", !s.claimed else {
            // Live but no longer waiting (finishing, cancelling): the
            // rejection, with that attempt's own status.
            return PasteResult(reply: noneWaitingReply(text, after: status), status: status)
        }
        func ended(_ reply: String) -> PasteResult {
            PasteResult(reply: reply, status: s.final ?? status, endedAttempt: s.final != nil,
                        reportedByFinish: s.final != nil && s.onFinish != nil)
        }
        if !SIWCActivity.shared.has(s.attempt.id) {
            await end(s, state: "cancelled", message: Self.cancelledElsewhere, outcome: "cancelled", cancelAttempt: false)
            return ended(CallbackPaste.Rejection.noneWaiting.rawValue)
        }
        if clock() >= s.attempt.expiresAt {
            await end(s, state: "failed", message: CallbackPaste.Rejection.expired.rawValue, outcome: "expired")
            return ended(CallbackPaste.Rejection.expired.rawValue + " Start again with /subscription login.")
        }
        let outcome = CallbackPaste.parse(text, expectation: s.attempt.expectation)
        if case .rejected(let reason) = outcome { return PasteResult(reply: reason.rawValue, status: status) }
        s.task?.cancel()
        s.authority = authority
        s.settled = settled
        await handle(outcome, s)
        return ended((s.final ?? status).message ?? "Done.")
    }

    /// The fixed reply to a paste with no attempt waiting; `after` is the
    /// answer it is given beside (an expiry says so).
    private func noneWaitingReply(_ text: String, after: Status) -> String {
        if case .rejected(let r) = CallbackPaste.parse(text, expectation: nil), r != .noneWaiting { return r.rawValue }
        return after.outcome == "expired" ? CallbackPaste.Rejection.expired.rawValue + " Start again with /subscription login."
                                          : CallbackPaste.Rejection.noneWaiting.rawValue
    }

    private func handle(_ outcome: SIWCCallbackOutcome, _ s: Session) async {
        guard session === s, !s.finished, !s.claimed, !s.validity.isRevoked else { return }
        switch outcome {
        case .rejected: return
        case .error(let recognized):
            s.claimed = true
            await end(s, state: "failed", message: Self.refusalMessage(recognized), outcome: "browser_error")
        case .code(let code, let clientId, _):
            s.claimed = true
            status.state = "finishing"
            await s.listener?.stop()
            let result: SIWCSignInResult
            do { result = try await exchange(s.signIn, s.attempt, code, clientId) } catch {
                await end(s, state: "failed", message: (error as? SIWCError)?.message ?? "ChatGPT sign-in failed; nothing was saved. Try again.", outcome: "error")
                return
            }
            // Cancelled while exchanging (or the pasting request lost its
            // authority): nothing is saved; the issued refresh token is
            // revoked best effort.
            guard await Self.goesOn(s) else {
                if let refresh = result.tokens?.refresh { await s.signIn.revokeBestEffort(refresh, clientId: result.clientId) }
                await end(s, state: "cancelled", message: Self.cancelledMessage, outcome: "cancelled")
                return
            }
            await publish(result, s)
        }
    }

    /// Save, then a freshly prepared activation (two commits, §3.9).
    private func publish(_ result: SIWCSignInResult, _ s: Session) async {
        var commit: SIWCSaveCommit = .refused(Self.ownerChangedMessage)
        var settled: (@MainActor @Sendable () async -> Bool)?
        if let wait = s.settled {
            // Nothing is saved yet: a cancellation during that wait ends it.
            let own = s.validity
            settled = {
                guard !own.isRevoked, await wait() else { return false }
                return !own.isRevoked
            }
        }
        let request = SIWCSaveRequest(result: result, attempt: s.attempt, signIn: s.signIn, epoch: s.epoch,
                                      stillValid: s.authority, settled: settled)
        if let refusal = await writer.run({ commit = await $0.commitSIWCSave(request) }) {
            await s.signIn.cancel(s.attempt)
            if let refresh = result.tokens?.refresh { await s.signIn.revokeBestEffort(refresh, clientId: result.clientId) }
            await end(s, state: "failed", message: refusal, outcome: "refused")
            return
        }
        if case .refused = commit, s.authority != nil, !(await Self.goesOn(s)) {
            // The pasting request's authority ended before the save's
            // decision, or the sign-in was cancelled: nothing was saved (C1).
            await end(s, state: "cancelled", message: Self.cancelledMessage, outcome: "cancelled")
            return
        }
        switch commit {
        case .saved, .savedUnconfirmed: break
        case .refused(let why), .failed(let why):
            await end(s, state: "failed", message: "ChatGPT sign-in not saved: " + why, outcome: "refused"); return
        case .uncertain(let why):
            await end(s, state: "failed", message: why, outcome: "error"); return
        }
        let store = s.signIn.store
        // Cancelled while the save ran (or the pasting request lost its
        // authority after the save's decision): the published login stays
        // (a save is route-neutral) but nothing is activated.
        guard await Self.goesOn(s) else {
            await end(s, final: Status(state: "cancelled", mode: s.mode, message: Self.savedNotSwitchedMessage, outcome: "saved"))
            return
        }
        guard result.tokens != nil else {
            await end(s, state: "done", message: SIWCError.planUsageOffMessage, outcome: "plan_usage_off")
            return
        }
        SIWCPlanState.signedIn(store, clientId: result.clientId)
        var message: String
        var outcome = "signed_in"
        var savedGeneration: String?
        if s.confirmedSharedSwitch != nil {
            guard case .saved(.saved(let id, let generation)) = commit, id == result.clientId else {
                await end(s, state: "done", message: Self.saveUnconfirmedMessage, outcome: "saved")
                return
            }
            savedGeneration = generation
        }
        let look = LastLook()
        var switched = await activate(store: store, clientId: result.clientId, origin: "siwc", validity: s.validity, decide: look.kept(s.authority),
                                      confirmedSharedSwitch: s.confirmedSharedSwitch, savedGeneration: savedGeneration)
        // The writer decides while it holds locks, so it can't wait for a
        // file in use. A switch that only met one was not made: once more.
        // (The login is saved once, above.)
        for _ in 0..<3 {
            guard case .failure = switched, look.saidNo, await Self.goesOn(s) else { break }
            switched = await activate(store: store, clientId: result.clientId, origin: "siwc", validity: s.validity,
                                      decide: look.kept(s.authority), confirmedSharedSwitch: s.confirmedSharedSwitch,
                                      savedGeneration: savedGeneration)
        }
        switch switched {
        case .success(let applied):
            message = applied ? "Signed in. Briglia now uses ChatGPT (Sign in with ChatGPT)."
                              : "Signed in. Briglia is busy with a task, so it switches to Sign in with ChatGPT when the task finishes."
            if !applied { outcome = "pending" }
        case .failure(let why):
            guard await Self.goesOn(s) else {
                await end(s, final: Status(state: "cancelled", mode: s.mode, message: Self.savedNotSwitchedMessage, outcome: "saved"))
                return
            }
            message = s.confirmedSharedSwitch == nil
                ? Self.notUsedYet.lead + why + Self.notUsedYet.end : Self.switchUnconfirmedMessage
            outcome = "saved"
        }
        if case .savedUnconfirmed = commit { message += " (The disk did not confirm the save; if ChatGPT asks you to sign in again, do so.)" }
        var final = Status(state: "done", mode: s.mode, message: message, outcome: outcome)
        final.firstUse = result.newRegistration
        final.legacyLoginKept = SIWCSurface.legacyLoginPresent()
        await end(s, final: final)
    }

    /// The pasting request still has its authority (true with none given).
    private static func authorized(_ s: Session) async -> Bool {
        if let settled = s.settled { return await settled() }
        guard let authority = s.authority else { return true }
        return (try? authority()) != nil
    }

    /// The same, and nobody cancelled the sign-in, not even meanwhile.
    private static func goesOn(_ s: Session) async -> Bool {
        guard !s.validity.isRevoked, await authorized(s) else { return false }
        return !s.validity.isRevoked
    }

    /// Whether the pasting request's own look is what refused the switch.
    private final class LastLook: @unchecked Sendable {
        private let lock = NSLock()
        private var refused = false
        var saidNo: Bool { lock.lock(); defer { lock.unlock() }; return refused }
        private func set(_ no: Bool) { lock.lock(); refused = no; lock.unlock() }

        func kept(_ authority: (@Sendable () throws -> Void)?) -> (@Sendable () throws -> Void)? {
            set(false)
            guard let authority else { return nil }
            return {
                self.set(true)
                try authority()
                self.set(false)
            }
        }
    }

    enum ActivationResult: Equatable { case success(applied: Bool), failure(String) }

    /// Selftests only: runs after a phone request's basis was checked and
    /// before the activation is committed (stage S8, Codex round 2, C4).
    nonisolated(unsafe) static var afterBasisForTesting: (@MainActor () async -> Void)?

    /// Activate the store's saved login for this assistant (D): applied now,
    /// or staged until idle. Model/effort: this assistant's SIWC choices, or
    /// the default for new sign-ins.
    func activate(store: SIWCStore = SIWCStore.resolved(), clientId: String? = nil, origin: String,
                  model newModel: String? = nil, effort newEffort: String? = nil, validity: Validity? = nil,
                  decide: (@Sendable () throws -> Void)? = nil,
                  confirmedSharedSwitch: String? = nil, savedGeneration: String? = nil,
                  basis: (([String: String]) throws -> Void)? = nil) async -> ActivationResult {
        let stored = KeychainHelper.loadSnapshot()
        let model = newModel ?? stored[ChatGPTRoute.siwcModelKey] ?? ResponsesAdapter.subscriptionDefaultModel
        var effort = newEffort ?? stored[ChatGPTRoute.siwcEffortKey] ?? "high"
        if !ResponsesAdapter.allowedEfforts(model: model).contains(effort) { effort = ResponsesAdapter.allowedEfforts(model: model).first ?? "high" }
        var change: PreparedChange
        do {
            change = try SIWCSettings.prepareActivation(store: store, clientId: clientId ?? SIWCSurface.savedTarget(store), model: model, effort: effort,
                                                        textOnly: stored[ChatGPTRoute.siwcTextOnlyKey] == "true",
                                                        origin: origin, acceptPending: true, confirmedSharedSwitch: confirmedSharedSwitch)
            if confirmedSharedSwitch != nil, change.siwc?.expectGeneration != savedGeneration {
                return .failure(SIWCSharedSwitch.refusal.message)
            }
        } catch { return .failure((error as? SIWCError)?.message ?? "\(error)") }
        // (Stage S8, R4; Codex round 2, C4) A phone request's basis, checked
        // against `stored`, the snapshot this activation was prepared from;
        // the writer then refuses it, at its decision point or from the
        // waiting slot, unless the store's route state is still that
        // snapshot's (`routeDigest`, compared under the store's lock with
        // no further read). (Not checked inside the decision point itself.)
        if let basis {
            do { try basis(stored) } catch { return .failure(SIWCFlow.cancelledMessage) }
            change.routeDigest = SettingsKeyRoles.routeDigest(stored)
        }
        if basis != nil, let hook = Self.afterBasisForTesting { await hook() }
        let check: (@Sendable () throws -> Void)?
        switch (validity, decide) {
        case (nil, nil): check = nil
        case (let v?, nil): check = { try v.check() }
        case (nil, let d?): check = d
        case (let v?, let d?): check = { try v.check(); try d() }
        }
        let r = await commitActivation(change, check)
        if let validity, validity.isRevoked, r.state != .applied, r.state != .pending { return .failure(Self.savedNotSwitchedMessage) }
        switch r.state {
        case .applied:
            if let id = clientId ?? SIWCSurface.savedTarget(store) { SIWCPlanState.userAction(store, clientId: id) }
            return .success(applied: true)
        case .pending: return .success(applied: false)
        default: return .failure(r.message ?? "not applied.")
        }
    }

    /// Cancel this process's waiting sign-in through the writer (S).
    func cancel(browserFailed: Bool = false) async -> Status {
        guard let s = session, !s.finished else {
            return Status(state: "idle", message: "No ChatGPT sign-in is waiting.")
        }
        // First: a save or activation still running for this session can no
        // longer switch Briglia to it (Codex D-R2).
        s.validity.revoke()
        // A publication in flight (exchange, save, activation) settles the
        // ONE definitive outcome itself — saved-not-switched or not saved —
        // and every consumer gets that result (Codex D-R2 round 2).
        if status.state == "finishing" || status.state == "cancelling" {
            // A settings command (Telegram or terminal /subscription cancel
            // or failed) holds the writer's commit token in this task; the
            // publication or cancellation it would wait for needs that very
            // token, so waiting here would never end (Codex 0.2.70 R1). The
            // revoked validity already decides the outcome (never switched);
            // that sign-in reports its own result.
            if SettingsClient.inProcessWriter?.gate.tokenHeldByCurrentTask != nil {
                var answer = Status(state: status.state, mode: s.mode, message: Self.cancelWhileFinishingMessage)
                answer.pending = s.attempt.pending
                return answer
            }
            return await waitForEnd(of: s)
        }
        status.state = "cancelling"   // a paste arriving now is refused
        s.task?.cancel()
        await s.listener?.stop()
        var result = SettingsCommitResult(state: .applied, message: nil)
        // (0.2.80) Exactly this attempt's marker: one a later attempt of the
        // same profile superseded it with is left alone.
        let pending = s.attempt.pending
        if let refusal = await writer.run({ result = await $0.commitSIWCCancel(store: s.signIn.store, pending: pending) }) {
            result = .refused(refusal)
        }
        // The attempt of this process is cancelled whatever the writer said
        // (its marker may stay until expiry; a late callback is inert).
        await s.signIn.cancel(s.attempt)
        let message = browserFailed ? Self.browserFailedHelp
            : (result.state == .applied || result.state == .partial ? "ChatGPT sign-in cancelled." : (result.message ?? "ChatGPT sign-in cancelled."))
        await end(s, state: browserFailed ? "failed" : "cancelled", message: message,
                  outcome: browserFailed ? "browser_failed" : "cancelled", cancelAttempt: false)
        // Another path may have ended it first (an expiry while cancelling):
        // that is its one definitive answer.
        return s.final ?? status
    }

    /// (0.2.80) The answer to a request that names an attempt.
    enum AttemptAnswer { case answer(Status), otherAttempt }

    /// Cancel (or report a browser failure for) the attempt `pending` names,
    /// decided on this actor before anything suspends:
    /// - the current attempt is that one and has not ended: cancelled, as
    ///   `cancel` does, answered with its final answer;
    /// - it is that one and has ended (its final is fixed, even while its
    ///   cleanup runs): that final answer, nothing more done;
    /// - otherwise (another live attempt, another ended one, none):
    ///   `otherAttempt`, nothing changes.
    func cancelAttempt(_ pending: String, browserFailed: Bool = false) async -> AttemptAnswer {
        switch which(pending) {
        case .live: return .answer(await cancel(browserFailed: browserFailed))
        case .ended(let final): return .answer(final)
        case .other: return .otherAttempt
        }
    }

    /// Paste for the attempt `pending` names: used only by that attempt
    /// while it waits; for another one, `otherAttempt` and the text is not
    /// used. That attempt ended: its final answer, with the fixed reply a
    /// paste gets when none is waiting.
    func pasteAttempt(_ pending: String, _ text: String, authority: (@Sendable () throws -> Void)? = nil) async -> (answer: AttemptAnswer, reply: String?) {
        switch which(pending) {
        case .live:
            let result = await pasteResult(text, authority: authority)
            return (.answer(result.status), result.reply)
        case .ended(let final): return (.answer(final), noneWaitingReply(text, after: final))
        case .other: return (.otherAttempt, nil)
        }
    }

    private enum Which { case live, ended(Status), other }

    /// Which attempt a named request is about (synchronous).
    private func which(_ pending: String) -> Which {
        if let s = session, s.attempt.pending == pending { return s.final.map { .ended($0) } ?? .live }
        if let s = session, !s.finished { return .other }
        if let last = lastFinal, last.pending == pending { return .ended(last) }
        return .other
    }

    /// Wait until the current session ends (setup-api wait mode). With
    /// `pending`: that attempt's final answer (at once when it already
    /// ended), never another attempt's.
    func waitForEnd(pending: String? = nil) async -> Status {
        guard let s = session, pending == nil || s.attempt.pending == pending else {
            if let pending, let last = lastFinal, last.pending == pending { return last }
            return status
        }
        return await waitForEnd(of: s)
    }

    /// The final answer of `s`, after its cleanup.
    private func waitForEnd(of s: Session) async -> Status {
        if let final = s.final, s.cleaned { return final }
        return await withCheckedContinuation { s.waiters.append($0) }
    }

    // MARK: End

    private func fail(_ message: String, outcome: String, keepSession: Bool = false) -> Status {
        let failed = Status(state: "failed", message: message, outcome: outcome)
        if !keepSession { status = failed }
        return failed
    }

    private func end(_ s: Session, state: String, message: String, outcome: String, cancelAttempt: Bool = true) async {
        await end(s, final: Status(state: state, mode: s.mode, message: message, outcome: outcome), cancelAttempt: cancelAttempt)
    }

    private func end(_ s: Session, final: Status, cancelAttempt: Bool = false) async {
        guard !s.finished else { return }
        // (0.2.80) The one final answer of this attempt, naming it, fixed
        // before anything suspends: every request about it now gets this.
        var final = final
        final.pending = s.attempt.pending
        s.final = final
        if session === s { status = final; lastFinal = final }
        if let hook = Self.suspendForTesting { await hook("end") }
        // (0.2.80) The cleanup runs in a task of its own, which inherits no
        // cancellation: when the watcher itself ends the attempt (expiry, a
        // browser error, a failed exchange), cancelling the watcher first
        // made the store's lock throw and left the marker behind. The
        // watcher is cancelled only after the cleanup; until then it cannot
        // act on the attempt (its final is fixed).
        // Always this attempt's exact, idempotent release (its marker only
        // while still its own, its reservation by its id): a publication
        // that replaced the token file and then threw before releasing the
        // reservation leaves nothing behind either. (`cancelAttempt` only
        // says the ending did not do it itself.)
        _ = cancelAttempt
        await Task { @MainActor in
            await s.listener?.stop()
            await s.signIn.cancel(s.attempt)
            SIWCActivity.shared.finish(s.attempt.id)
        }.value
        s.task?.cancel()
        s.cleaned = true
        for w in s.waiters { w.resume(returning: final) }
        s.waiters = []
        s.onFinish?(final)
    }

    /// Selftests: forget the session (its attempt must already be ended).
    func resetForTests() { session?.task?.cancel(); session = nil; status = Status(); lastFinal = nil; starting = false }
}
