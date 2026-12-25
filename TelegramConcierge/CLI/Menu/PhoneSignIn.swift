import BrigliaLink
import Foundation

// MARK: - Sign-in and provider lifecycle from the phone (experimental phone channel, stage S9b: plan §3.9)
//
// `siwc` (the official Sign in with ChatGPT, paste mode only),
// `chatgpt_computer_login` (a ChatGPT login made on the computer with the
// older route: `use` and `logout` only; it can never be started from the
// phone) and `remove`, each answered by one `provider_result {id, ok, code,
// status?, state?}`. Behind `BRIGLIA_EXPERIMENTAL_PHONE=1` like every phone
// file: nothing here runs without a phone link.
//
// - `siwc start` is `SIWCFlow.start` with `mode: paste` (never `browser`,
//   which would open a browser on the computer), the flow every surface
//   uses; the result carries the sign-in link and the attempt id.
//   `finish` is the flow's paste with the address the browser ended on (a
//   secret: never recorded, printed or sent back); `status` reads;
//   `cancel` is the flow's cancel. `finish` and `cancel` name the attempt
//   they belong to; `use` and `logout` name the login (route, registration
//   fingerprint, login generation), and the generation goes to the settings
//   writer, which checks it again under the sign-in store's lock.
// - `chatgpt_computer_login use` is a route change to that login (the
//   setup interface's `select` with the login's generation, which the
//   writer checks again); `logout` is the writer operation behind
//   `/subscription logout legacy`, with the generation as its basis.
// - `remove` is ONE writer transaction: when the entry is the one in use,
//   another configured provider is activated in the same prepared change
//   as the removal (refused `last_provider` when there is none).
//
// Every mutation carries its request's authority to the writer's decision
// point (or, for the Sign in with ChatGPT sign-out, to the writer's last
// decision before it interrupts anything). Errors never carry text: a
// result has codes only.

/// The login generation as the app sees it: the stores keep a generation
/// as text (a UUID); the wire carries a whole number. A 52-bit digest of
/// the text, so a new sign-in (a new generation) is a new number. Never
/// zero.
enum PhoneLoginGeneration {
    static func token(_ generation: String?) -> Int64? {
        guard let generation, !generation.isEmpty else { return nil }
        let hex = SettingsDigest.of("briglia-phone-login-generation-v1\u{0}" + generation)
        guard let value = Int64(String(hex.prefix(13)), radix: 16) else { return nil }
        return value == 0 ? 1 : value
    }
}

/// The ChatGPT logins and a sign-in in progress, as `state.providers`
/// shows them (stage S9b): what `siwc use`, `siwc logout`, `siwc cancel`,
/// `siwc finish` and `chatgpt_computer_login` name in `expect`. Read only.
enum PhoneSignInState {
    static func members(stored: [String: String], flow: SIWCFlow.Status) -> [LinkJSON.Member] {
        var logins: [LinkJSON] = []
        let store = SIWCStore.resolved()
        if let clientId = SIWCSurface.savedTarget(store) {
            let info = SIWCSurface.info(stored: stored, store: store)
            var members: [LinkJSON.Member] = [
                .init("route", .string("official")),
                .init("client", .string(SIWCEndpoint.registrationFingerprint(clientId: clientId))),
                .init("login", .string(info.login)),
                .init("selected", .bool(info.selected)),
            ]
            if let generation = PhoneLoginGeneration.token((try? store.readTokens())?.record(clientId)?.generation) {
                members.append(.init("generation", .integer(generation)))
            }
            if let plan = info.planState { members.append(.init("plan", .string(plan.rawValue))) }
            logins.append(.object(members))
        }
        if let legacy = try? SubscriptionAuthStore().read(), legacy.credential != nil || legacy.requiresLogin == true {
            var members: [LinkJSON.Member] = [
                .init("route", .string("computer")),
                .init("login", .string(legacy.requiresLogin == true ? "sign_in_required" : "signed_in")),
                .init("selected", .bool(stored[ProviderProfiles.activeProfileKey] == "chatgpt" && !SIWCSelection.selectsSIWC(stored))),
            ]
            if let generation = PhoneLoginGeneration.token(legacy.generation) { members.append(.init("generation", .integer(generation))) }
            logins.append(.object(members))
        }
        var out: [LinkJSON.Member] = [.init("logins", .array(logins))]
        if let attempt = PhoneSignIn.attemptJSON(flow) { out.append(.init("signin", attempt)) }
        return out
    }
}

/// What the app chat is told about Sign in with ChatGPT (stage S9b): the
/// app's own words, English or Italian (the computer's language, as the
/// update notices choose it). Never a slash command or a terminal command:
/// the app has none, it signs in and switches from its Settings. Telegram's
/// texts are not these and do not change.
enum PhoneSignInText {
    static func language() -> String { MenuEnvironment.defaultLanguage() }

    private static func L(_ lang: String, _ en: String, _ it: String) -> String { lang == "it" ? it : en }

    static func invitation(_ lang: String) -> String {
        L(lang, "Use your ChatGPT plan in Briglia: sign in with ChatGPT in Settings › ChatGPT. Your current ChatGPT sign-in keeps working until you do.",
          "Usa il tuo piano ChatGPT in Briglia: accedi con ChatGPT in Impostazioni › ChatGPT. L’accesso ChatGPT attuale continua a funzionare finché non lo fai.")
    }

    static func signInAgain(_ lang: String) -> String {
        L(lang, "ChatGPT sign-in for Briglia has expired or was revoked. Sign in again in Settings › ChatGPT.",
          "L’accesso a ChatGPT per Briglia è scaduto o è stato revocato. Accedi di nuovo in Impostazioni › ChatGPT.")
    }

    static func limitReached(_ lang: String) -> String {
        L(lang, "ChatGPT usage limit reached for Briglia. Paused until your plan has room again. You can manage it at chatgpt.com/settings/usage.",
          "Limite di utilizzo di ChatGPT raggiunto per Briglia. In pausa finché il piano non ha di nuovo spazio. Puoi gestirlo su chatgpt.com/settings/usage.")
    }

    static func notAvailable(_ lang: String, reason: String?) -> String {
        let code = reason.map { " (\($0))" } ?? ""
        return L(lang, "ChatGPT says this account or workspace can’t use its plan in Briglia\(code). Nothing will be retried.",
                 "ChatGPT dice che questo account o workspace non può usare il piano in Briglia\(code). Non verrà ritentato nulla.")
    }

    static func working(_ lang: String) -> String {
        L(lang, "✅ ChatGPT plan working again.", "✅ Il piano ChatGPT funziona di nuovo.")
    }

    /// A plan-state notice (§5.1 of the SIWC plan) for the app chat.
    static func plan(_ notice: SIWCPlanState.PendingNotice, _ lang: String) -> String {
        if notice.recovery { return working(lang) }
        switch notice.state {
        case .ok: return working(lang)
        case .limitReached: return limitReached(lang)
        case .signInRequired: return signInAgain(lang)
        case .notAvailable:
            let reason = notice.text.range(of: #"\(([a-z0-9_]+)\)"#, options: .regularExpression).map { String(notice.text[$0].dropFirst().dropLast()) }
            return notAvailable(lang, reason: reason)
        }
    }

    /// The end of a sign-in a phone started, by its outcome.
    static func end(_ final: SIWCFlow.Status, _ lang: String) -> String {
        var text: String
        switch final.outcome {
        case "signed_in":
            text = L(lang, "Signed in. Briglia now uses ChatGPT (Sign in with ChatGPT).", "Accesso fatto. Ora Briglia usa ChatGPT (Accedi con ChatGPT).")
        case "pending":
            text = L(lang, "Signed in. Briglia is busy with a task, so it switches to ChatGPT when the task finishes.",
                     "Accesso fatto. Briglia sta lavorando: passa a ChatGPT quando ha finito.")
        case "saved":
            text = L(lang, "Your ChatGPT sign-in is saved, but Briglia didn’t switch to it. To use it, choose ChatGPT in Settings.",
                     "L’accesso a ChatGPT è salvato, ma Briglia non è passata a ChatGPT. Per usarlo, scegli ChatGPT nelle Impostazioni.")
        case "plan_usage_off":
            text = L(lang, "The sign-in finished, but plan usage for Briglia is off, so nothing changed. Sign in again in Settings › ChatGPT and allow plan usage.",
                     "L’accesso è finito, ma l’uso del piano per Briglia è disattivato, quindi non è cambiato nulla. Accedi di nuovo in Impostazioni › ChatGPT e consenti l’uso del piano.")
        case "cancelled":
            text = L(lang, "ChatGPT sign-in cancelled.", "Accesso a ChatGPT annullato.")
        case "expired":
            text = L(lang, "The ChatGPT sign-in expired before it was finished. Start it again in Settings › ChatGPT.",
                     "L’accesso a ChatGPT è scaduto prima di essere completato. Ricomincia in Impostazioni › ChatGPT.")
        case "browser_error", "browser_failed":
            text = L(lang, "ChatGPT didn’t complete the sign-in; the page in your browser says why. Nothing changed.",
                     "ChatGPT non ha completato l’accesso; la pagina nel browser spiega il motivo. Non è cambiato nulla.")
        default:
            text = L(lang, "The ChatGPT sign-in didn’t finish; nothing changed. You can try again in Settings › ChatGPT.",
                     "L’accesso a ChatGPT non è stato completato; non è cambiato nulla. Puoi riprovare in Impostazioni › ChatGPT.")
        }
        if final.firstUse, final.outcome == "signed_in" || final.outcome == "pending" {
            text += "\n\n" + L(lang, "You’re using your ChatGPT plan. Briglia appears in ChatGPT Settings › Usage, where you can set its limit.",
                                "Stai usando il tuo piano ChatGPT. Briglia compare in ChatGPT, Impostazioni › Utilizzo, dove puoi impostarne il limite.")
        }
        return text
    }

    /// Whether a text names a slash command (`/subscription`, `/provider`,
    /// …) or the computer's `briglia` command: what the app's words never do.
    static func namesCommand(_ text: String) -> Bool {
        text.range(of: #"(^|[\s(“"'])/[A-Za-z]"#, options: .regularExpression) != nil
            || text.range(of: #"\bbriglia (menu|setup|subscription|chat)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

@MainActor
struct PhoneSignIn {
    weak var manager: ConversationManager?
    let context: PhoneRequestContext

    /// The attempt a phone's `finish` or `cancel` is ending right now: that
    /// sign-in's own end notice is not sent (the request's result carries
    /// it).
    nonisolated(unsafe) static var finishingByRequest: String?
    /// Selftests only: awaited before the request's work starts (after its
    /// basis was read) and before a commit.
    nonisolated(unsafe) static var beforeWorkForTesting: (@MainActor (String) async -> Void)?
    nonisolated(unsafe) static var beforeCommitForTesting: (@MainActor (String) async -> Void)?

    private var validity: PhoneRequestValidity { context.validity }

    func run(_ request: ControlMessage) async -> PhoneProviderResult {
        guard validity.isValid else { return .refused("revoked") }
        switch request.type {
        case .signIn:
            switch request.text("action") ?? "" {
            case "start": return await start(request)
            case "finish": return await finish(request)
            case "status": return status()
            case "cancel": return await cancel(request)
            case "use": return await useOfficial(request)
            case "logout": return await logoutOfficial(request)
            default: return .refused("bad_request")
            }
        case .computerLogin:
            switch request.text("action") ?? "" {
            case "use": return await useComputer(request)
            case "logout": return await logoutComputer(request)
            default: return .refused("bad_request")
            }
        case .removal:
            return await remove(request)
        default:
            return .refused(PhoneLinkService.unsupportedCode)
        }
    }

    private func expect(_ request: ControlMessage, _ name: String) -> LinkJSON? {
        request.value("expect")?.members?.first(where: { $0.name == name })?.value
    }

    private static func checkpoint(_ validity: PhoneRequestValidity) -> @Sendable () throws -> Void {
        { if !validity.isValid { throw SetupAPICore.CheckpointRevoked("the phone request lost its authority") } }
    }

    private func hold(_ request: ControlMessage) async {
        if let hook = Self.beforeWorkForTesting { await hook(request.requestID ?? "") }
    }

    // MARK: siwc start, finish, status, cancel

    /// The attempt in progress, as `state` and the results show it.
    nonisolated static func attemptJSON(_ status: SIWCFlow.Status) -> LinkJSON? {
        guard ["waiting", "finishing", "cancelling"].contains(status.state), let attempt = status.pending else { return nil }
        var members: [LinkJSON.Member] = [.init("attempt", .string(attempt)), .init("state", .string(status.state))]
        if let mode = status.mode { members.append(.init("mode", .string(mode.rawValue))) }
        if let expires = status.expiresAt { members.append(.init("expires_at", .integer(Int64(expires)))) }
        if status.state == "waiting", let url = status.url { members.append(.init("url", .string(url))) }
        return .object(members)
    }

    /// The code of a sign-in that ended (or did not start).
    nonisolated static func code(_ status: SIWCFlow.Status) -> String {
        switch status.outcome {
        case "signed_in": return "applied"
        case "pending": return "pending"
        case "saved", "plan_usage_off", "browser_error", "browser_failed", "expired", "cancelled", "error": return status.outcome ?? "error"
        default: return "refused"
        }
    }

    private func start(_ request: ControlMessage) async -> PhoneProviderResult {
        guard let manager else { return .refused("error") }
        guard !manager.isRestoringMind else { return .refused("busy") }
        await hold(request)
        guard validity.isValid else { return .refused("revoked") }
        let flow = SIWCFlow.shared
        if flow.isWaiting || ["finishing", "cancelling"].contains(flow.status.state) { return .refused("already_waiting") }
        // Where this sign-in's end is reported when no `finish` of a phone
        // ends it (it expires, is cancelled elsewhere): the app chat as it
        // is now, and only while it stays that (plan §3.4).
        let identity = manager.phoneLink?.noticeIdentity
        let box = PhoneAttemptBox()
        let status = await flow.start(mode: .paste, onFinish: { [weak manager] final in
            // Decided when the sign-in ends (synchronously): a `finish` of
            // a phone that ended it carries the outcome in its own result.
            if let attempt = box.attempt, Self.finishingByRequest == attempt { return }
            Task { @MainActor in await manager?.reportPhoneSignInFinish(final, identity: identity) }
        })
        box.attempt = status.pending
        guard status.state == "waiting", let attempt = status.pending else {
            return .refused(status.message == SIWCFlow.alreadyWaitingMessage ? "already_waiting"
                            : status.message == SIWCEndpoint.disabledMessage ? "unavailable" : "refused")
        }
        // Started for a request that lost its authority meanwhile: ended
        // again, nothing waits for a phone that is gone.
        guard await validity.settled() else {
            _ = await flow.cancelAttempt(attempt)
            return .refused("revoked")
        }
        _ = await SIWCSurface.setOptIn(true, origin: "phone")
        guard flow.status.pending == attempt, let json = Self.attemptJSON(flow.status) else { return .refused("refused") }
        return PhoneProviderResult(ok: true, code: "waiting", state: json)
    }

    /// The address the browser ended on: handed to the waiting sign-in of
    /// the attempt it names, never kept. The request's authority goes with
    /// it to the save's last write-free decision and to the activation's
    /// decision point (Codex S9b round 1, C1): a save that crossed its
    /// decision may finish (the login stays saved), but nothing is saved,
    /// and nothing is switched to, once the phone is removed. (`SIWCFlow`
    /// also checks it after the exchange, and then revokes what the
    /// exchange returned. The 50 ms watcher that cancelled the sign-in
    /// while it ran was removed in stage S10, Codex S9b round 2, Q8: it
    /// decided nothing those checks do not.)
    private func finish(_ request: ControlMessage) async -> PhoneProviderResult {
        guard let address = request.text("address"), !address.isEmpty,
              let attempt = expect(request, "attempt")?.stringValue else { return .refused("bad_request") }
        let flow = SIWCFlow.shared
        await hold(request)
        guard await validity.settled() else { return .refused("revoked") }
        guard flow.isWaiting, flow.status.pending == attempt else { return .refused("stale") }
        Self.finishingByRequest = attempt
        // (0.2.80) The result of the attempt this paste acted on (checked
        // above, with no suspension in between), never a later attempt's.
        let result = await flow.pasteResult(address, authority: Self.checkpoint(validity),
                                            settled: { [validity] in await validity.settled() })
        if Self.finishingByRequest == attempt { Self.finishingByRequest = nil }
        // An address the flow refused (another attempt's, malformed, …):
        // the sign-in still waits.
        if result.status.state == "waiting" { return .refused("bad_address") }
        // The login may be saved by now: a busy lock must not deny that. The
        // answer is given only after another look at the authority.
        guard await validity.settled() || !validity.isRevoked else { return .refused("revoked") }
        let final = result.status
        let code = Self.code(final)
        let ok = ["applied", "pending", "saved"].contains(code)
        var members: [LinkJSON.Member] = [.init("attempt", .string(attempt)), .init("state", .string(final.state))]
        if final.firstUse { members.append(.init("first_use", .bool(true))) }
        return PhoneProviderResult(ok: ok, code: code, status: code == "applied" || code == "pending" ? code : nil,
                                   state: .object(members))
    }

    private func status() -> PhoneProviderResult {
        let flow = SIWCFlow.shared
        var members: [LinkJSON.Member] = [.init("state", .string(flow.status.state))]
        if let attempt = Self.attemptJSON(flow.status) { members.append(.init("signin", attempt)) }
        if let outcome = flow.status.outcome, !flow.isWaiting { members.append(.init("outcome", .string(outcome))) }
        members.append(contentsOf: PhoneSignInState.members(stored: KeychainHelper.loadSnapshot(), flow: flow.status).filter { $0.name == "logins" })
        return PhoneProviderResult(ok: true, code: "status", state: .object(members))
    }

    private func cancel(_ request: ControlMessage) async -> PhoneProviderResult {
        guard let attempt = expect(request, "attempt")?.stringValue else { return .refused("bad_request") }
        await hold(request)
        guard validity.isValid else { return .refused("revoked") }
        let flow = SIWCFlow.shared
        guard ["waiting", "finishing"].contains(flow.status.state), flow.status.pending == attempt else { return .refused("stale") }
        // (Its own result says so: no end notice as well.)
        Self.finishingByRequest = attempt
        // (0.2.80) This attempt exactly, by its id (checked above with no
        // suspension in between).
        let answer = await flow.cancelAttempt(attempt)
        if Self.finishingByRequest == attempt { Self.finishingByRequest = nil }
        guard case .answer(let final) = answer else { return .refused("stale") }
        let members: [LinkJSON.Member] = [.init("attempt", .string(attempt)), .init("state", .string(final.state))]
        // (0.2.80) A cancellation that won answers as before (a login saved
        // without switching says so). One that lost, while the attempt was
        // finishing, to another result (an exchange that failed, an
        // activation already decided) reports that result as `finish` does.
        if final.state == "cancelled" {
            return PhoneProviderResult(ok: true, code: final.outcome == "saved" ? "saved" : "cancelled", state: .object(members))
        }
        let code = Self.code(final)
        return PhoneProviderResult(ok: ["applied", "pending", "saved"].contains(code), code: code,
                                   status: code == "applied" || code == "pending" ? code : nil, state: .object(members))
    }

    // MARK: siwc use, logout (the official route)

    /// The registration a request names (its fingerprint) and the login's
    /// stored generation, when the generation is the one named.
    private enum OfficialTarget { case found(clientId: String, generation: String), refused(String) }

    private func officialTarget(_ request: ControlMessage) -> OfficialTarget {
        guard expect(request, "route")?.stringValue == "official", let client = expect(request, "client")?.stringValue,
              let generation = expect(request, "generation")?.integerValue else { return .refused("bad_request") }
        let store = SIWCStore.resolved()
        let registrations: SIWCRegistrationsFile?, tokens: SIWCTokenFile?
        do { registrations = try store.readRegistrations(); tokens = try store.readTokens() } catch { return .refused("error") }
        guard let registration = registrations?.registrations.first(where: {
            SIWCEndpoint.registrationFingerprint(clientId: $0.clientId) == client
        }) else { return .refused("not_found") }
        guard let record = tokens?.record(registration.clientId) else { return .refused("not_found") }
        guard PhoneLoginGeneration.token(record.generation) == generation else { return .refused("stale") }
        return .found(clientId: registration.clientId, generation: record.generation)
    }

    private func useOfficial(_ request: ControlMessage) async -> PhoneProviderResult {
        guard let manager else { return .refused("error") }
        let clientId: String, generation: String
        switch officialTarget(request) {
        case .found(let id, let found): clientId = id; generation = found
        case .refused(let code): return .refused(code)
        }
        await hold(request)
        guard validity.isValid else { return .refused("revoked") }
        // The model and effort as the flow's activation chooses them.
        let stored = KeychainHelper.loadSnapshot()
        let model = stored[ChatGPTRoute.siwcModelKey] ?? ResponsesAdapter.subscriptionDefaultModel
        var effort = stored[ChatGPTRoute.siwcEffortKey] ?? "high"
        if !ResponsesAdapter.allowedEfforts(model: model).contains(effort) { effort = ResponsesAdapter.allowedEfforts(model: model).first ?? "high" }
        let store = SIWCStore.resolved()
        let change: PreparedChange
        do {
            change = try SIWCSettings.prepareActivation(store: store, clientId: clientId, model: model, effort: effort,
                                                        textOnly: stored[ChatGPTRoute.siwcTextOnlyKey] == "true",
                                                        origin: "phone", acceptPending: true)
        } catch { return .refused("sign_in_required") }
        // The login the activation was prepared from is the one named: the
        // writer checks this generation again under the store's lock.
        guard let op = change.siwc, op.clientId == clientId else { return .refused("refused") }
        guard let expected = op.expectGeneration else { return .refused("busy") }
        guard expected == generation else { return .refused("stale") }
        if let hook = Self.beforeCommitForTesting { await hook(request.requestID ?? "") }
        guard validity.isValid else { return .refused("revoked") }
        let still = UncheckedCheckpoint(Self.checkpoint(validity))
        let result = await manager.settingsWriter.commit(change, stillValid: { try still.call() })
        switch result.state {
        case .applied:
            SIWCPlanState.userAction(store, clientId: clientId)
            return PhoneProviderResult(ok: true, code: "applied", status: "applied")
        case .pending:
            return PhoneProviderResult(ok: true, code: "pending", status: "pending")
        default:
            // (The writer refuses a login generation that moved since the
            // preparation as a conflict: `stale`, `writerCode`.)
            return .refused(Self.writerCode(result, validity: validity))
        }
    }

    private func logoutOfficial(_ request: ControlMessage) async -> PhoneProviderResult {
        let clientId: String, generation: String
        switch officialTarget(request) {
        case .found(let id, let found): clientId = id; generation = found
        case .refused(let code): return .refused(code)
        }
        await hold(request)
        guard validity.isValid else { return .refused("revoked") }
        let store = SIWCStore.resolved()
        let validity = self.validity
        var outcome: SIWCLogoutOutcome = .refused("")
        // (The revocation as `SIWCSurface.logout` makes it.)
        let requestID = request.requestID ?? ""
        if let refusal = await SIWCWriterAccess.live.run({ w in
            if let hook = Self.beforeCommitForTesting { await hook(requestID) }
            outcome = await w.commitSIWCLogout(store: store, clientId: clientId, expectedGeneration: generation, revoke: { tombstone in
                SIWCActivity.shared.beginRevoke(); defer { SIWCActivity.shared.endRevoke() }
                return await SIWCSignIn(store: store).revokeAll(tombstone)
            }, stillValid: { try validity.check() })
        }) {
            _ = refusal
            return .refused(validity.isValid ? "busy" : "revoked")
        }
        switch outcome {
        case .signedOut:
            return PhoneProviderResult(ok: true, code: "applied", status: "applied")
        case .partial:
            return .refused("partial")
        case .refused(let why):
            if !validity.isValid || why == SettingsWriter.revokedLogoutMessage { return .refused("revoked") }
            if why.contains("changed meanwhile") { return .refused("stale") }
            return .refused("refused")
        }
    }

    // MARK: chatgpt_computer_login use, logout

    /// The older route's login, when the generation named is its own.
    private func computerGeneration(_ request: ControlMessage) -> (String?, String?) {
        guard expect(request, "route")?.stringValue == "computer", let generation = expect(request, "generation")?.integerValue else {
            return (nil, "bad_request")
        }
        guard let state = try? SubscriptionAuthStore().read() else { return (nil, "not_found") }
        guard state.credential != nil || state.requiresLogin == true else { return (nil, "not_found") }
        guard PhoneLoginGeneration.token(state.generation) == generation else { return (nil, "stale") }
        return (state.generation, nil)
    }

    private func useComputer(_ request: ControlMessage) async -> PhoneProviderResult {
        let (generation, refusal) = computerGeneration(request)
        guard let generation else { return .refused(refusal ?? "error") }
        await hold(request)
        guard validity.isValid else { return .refused("revoked") }
        let stored = KeychainHelper.loadSnapshot()
        let model = stored[ProviderProfiles.subscriptionModelKey] ?? ResponsesAdapter.subscriptionDefaultModel
        let wanted = stored[ProviderProfiles.subscriptionEffortKey] ?? "high"
        let effort = ResponsesAdapter.allowedEfforts(model: model).contains(wanted) ? wanted
            : (ResponsesAdapter.compatibleEffort(wanted, model: model) ?? ResponsesAdapter.allowedEfforts(model: model).first ?? "high")
        let checkpoint = Self.checkpoint(validity)
        let outcome = await commit(label: "ChatGPT (computer login)", request: request) {
            // The setup interface's selection, with the login's generation:
            // refused when the login changed since the request was read;
            // the writer checks the generation again at its commit.
            let result = await SubscriptionSetup().perform(["action": "select", "model": model, "effort": effort,
                                                            "generation": generation, "activate": true],
                                                           ownsLease: true, checkpoint: checkpoint)
            if result["ok"] as? Bool != true {
                let message = ((result["error"] as? [String: Any])?["message"] as? String) ?? ""
                return SetupAPICore.errorResponse(code: message.contains("Login changed") ? "stale" : "sign_in_required", message: "")
            }
            return result
        }
        return outcome
    }

    private func logoutComputer(_ request: ControlMessage) async -> PhoneProviderResult {
        let (generation, refusal) = computerGeneration(request)
        guard let generation else { return .refused(refusal ?? "error") }
        await hold(request)
        guard validity.isValid else { return .refused("revoked") }
        let checkpoint = Self.checkpoint(validity)
        return await commit(label: "ChatGPT sign-out (computer login)", request: request, acceptPending: false) {
            // Against the login as this preparation reads it (the read is
            // the change's basis, checked again under the store's lock).
            guard let state = try? SubscriptionAuthStore().read(), state.generation == generation else {
                return SetupAPICore.errorResponse(code: "stale", message: "")
            }
            do { try await SubscriptionAuthStore().logout(checkpoint: checkpoint) } catch {
                return SetupAPICore.errorResponse(code: "refused", message: "")
            }
            return ["ok": true]
        }
    }

    // MARK: remove

    private func remove(_ request: ControlMessage) async -> PhoneProviderResult {
        guard let revision = expect(request, "revision")?.stringValue else { return .refused("bad_request") }
        let providerName = request.text("provider")
        let serverID = request.text("server")
        let profile = providerName.flatMap(ProviderProfiles.Profile.init(rawValue:))
        if let providerName {
            // ChatGPT is signed out, not removed (`siwc logout`,
            // `chatgpt_computer_login logout`).
            if providerName == "chatgpt" { return .refused(PhoneLinkService.unsupportedCode) }
            guard let profile, PhoneProviderEntry.keyed.contains(profile) else { return .refused("bad_request") }
        } else if serverID == nil {
            return .refused("bad_request")
        }
        ProviderProfiles.ensureMigrated()
        guard let store = try? KeychainHelper.strictSnapshot() else { return .refused("error") }
        guard validity.isValid else { return .refused("revoked") }
        // The basis at the preparation's start.
        let active: Bool
        if let profile {
            guard let credential = PhoneProviderEntry.credentialKey(profile), !(store[credential] ?? "").isEmpty else { return .refused("not_found") }
            guard PhoneProviderEntry.revision(profile, store: store) == revision else { return .refused("stale") }
            active = store[ProviderProfiles.activeProfileKey] == profile.rawValue
        } else {
            guard let list = ProviderServers.list(store) else { return .refused("servers_damaged") }
            guard let server = list.first(where: { $0.id == serverID }) else { return .refused("not_found") }
            guard PhoneProviderEntry.revision(server) == revision else { return .refused("stale") }
            active = ProviderServers.activeServerID(store) == server.id && Self.serverLaneActive(store)
        }
        // The answer when no other provider can replace the one in use,
        // decided from the basis (the change itself is built from the
        // store the preparation captures, below).
        if active {
            switch Self.replacement(store: store, excludingProfile: profile, excludingServer: serverID) {
            case .payload: break
            case .onlyChatGPT: return .refused("switch_first")
            case .none: return .refused("last_provider")
            }
        }
        await hold(request)
        guard validity.isValid else { return .refused("revoked") }
        let checkpoint = Self.checkpoint(validity)
        let removal: [String: Any] = profile.map { ["provider": ["profile": $0.rawValue, "remove": true] as [String: Any]] }
            ?? ["server": ["action": "remove", "id": serverID ?? ""] as [String: Any]]
        let activeBefore = store[ProviderProfiles.activeProfileKey]
        let activeServerBefore = ProviderServers.activeServerID(store)
        let outcome = await commit(label: "AI provider removal", request: request) {
            // Against the very store this preparation captured: the entry's
            // keys read here, and the provider in use, become the change's
            // preconditions. A switch made elsewhere since the basis was
            // read is not undone by this removal's own switch: stale.
            guard KeychainHelper.load(key: ProviderProfiles.activeProfileKey) == activeBefore,
                  ProviderServers.activeServerID(KeychainHelper.loadSnapshot()) == activeServerBefore else {
                return SetupAPICore.errorResponse(code: "stale", message: "")
            }
            if let profile {
                var entry: [String: String] = [:]
                for name in PhoneProviderEntry.keys(profile) { if let value = KeychainHelper.load(key: name) { entry[name] = value } }
                guard let credential = PhoneProviderEntry.credentialKey(profile), !(entry[credential] ?? "").isEmpty else {
                    return SetupAPICore.errorResponse(code: "not_found", message: "")
                }
                guard PhoneProviderEntry.revision(profile, store: entry) == revision else {
                    return SetupAPICore.errorResponse(code: "stale", message: "")
                }
            } else {
                guard let now = ProviderServers.list()?.first(where: { $0.id == serverID }) else {
                    return SetupAPICore.errorResponse(code: "not_found", message: "")
                }
                guard PhoneProviderEntry.revision(now) == revision else { return SetupAPICore.errorResponse(code: "stale", message: "") }
            }
            // One prepared change: the switch to another provider (when the
            // entry is in use) and the removal. The replacement and its
            // settings (model, effort, image mode) are read from the store
            // this preparation captured, so they are its preconditions: a
            // newer choice made meanwhile is used, or a change made after
            // the capture refuses the commit (Codex S9b round 1, C2). One
            // that no longer has a replacement is `stale`.
            if active {
                let replacement: [String: Any]
                switch Self.replacement(store: KeychainHelper.loadSnapshot(), excludingProfile: profile, excludingServer: serverID) {
                case .payload(let payload): replacement = payload
                case .onlyChatGPT, .none: return SetupAPICore.errorResponse(code: "stale", message: "")
                }
                let switched = await SetupAPICore.apply(replacement, ownsLease: true, checkpoint: checkpoint)
                guard switched["ok"] as? Bool == true else { return switched }
            }
            return await SetupAPICore.apply(removal, ownsLease: true, checkpoint: checkpoint)
        }
        guard outcome.ok else { return outcome }
        let after = KeychainHelper.loadSnapshot()
        let route = PhoneRoute.current(after)
        var members: [LinkJSON.Member] = [.init("removed", .string(profile?.rawValue ?? serverID ?? ""))]
        if let provider = route.provider { members.append(.init("active", .string(provider))) }
        if let server = route.server { members.append(.init("active_server", .string(server))) }
        return PhoneProviderResult(ok: true, code: outcome.code, status: outcome.status, state: .object(members))
    }

    /// Whether a server is the lane in use (its carrier profile is active).
    nonisolated static func serverLaneActive(_ store: [String: String]) -> Bool {
        let active = store[ProviderProfiles.activeProfileKey]
        return active == ProviderProfiles.Profile.custom.rawValue || active == ProviderProfiles.Profile.local.rawValue
    }

    enum Replacement { case payload([String: Any]), onlyChatGPT, none }

    /// The provider a removal of the one in use switches to, in a fixed
    /// order: OpenRouter, OpenCode Go, the OpenAI API, then the servers in
    /// their saved order. Only a configured one, and, as the menu's
    /// selector, a lane that needs the OpenAI key (OpenCode Go, a server)
    /// only when that key is saved. ChatGPT is never switched to here (its
    /// activation is a sign-in route of its own): when it is the only
    /// other provider, the phone is asked to switch first.
    nonisolated static func replacement(store: [String: String], excludingProfile: ProviderProfiles.Profile?,
                                        excludingServer: String?) -> Replacement {
        func value(_ key: String) -> String? {
            let trimmed = store[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty ?? true) ? nil : trimmed
        }
        let openAIKey = value(KeychainHelper.openAITranscriptionApiKeyKey) != nil
        var extra: [String: Any] = [:]
        if openAIKey { extra["web_search_backend"] = WebSearchBackend.openai.rawValue }
        for profile in [ProviderProfiles.Profile.openrouter, .opencode, .openai] where profile != excludingProfile {
            var section: [String: Any] = ["profile": profile.rawValue, "activate": true]
            switch profile {
            case .openrouter:
                guard value(KeychainHelper.openRouterApiKeyKey) != nil else { continue }
                let model = value(KeychainHelper.openRouterModelKey) ?? OpenRouterPinMap.implicitDefaultModel
                section["model"] = model
                section["effort"] = value(KeychainHelper.openRouterReasoningEffortKey) ?? "high"
                section["text_only"] = store[ProviderProfiles.openrouterTextOnlyKey] == "true"
                section["host_listing"] = ["skip": true]
                let orStore = MenuSnapshot.orStore(from: store)
                section["expected_basis"] = SetupAPICore.basisJSON(OpenRouterPinMap.RoutingBasis.of(orStore),
                                                                   settings: OpenRouterPinMap.broken(30) ? nil : OpenRouterProviderPin.settingsDigest(orStore))
            case .opencode:
                guard openAIKey, let model = value(ProviderProfiles.opencodeModelKey), value(ProviderProfiles.opencodeApiKeyKey) != nil else { continue }
                section["model"] = model
                section["effort"] = value(ProviderProfiles.opencodeReasoningEffortKey) ?? "high"
                section["text_only"] = store[ProviderProfiles.opencodeTextOnlyKey] == "true"
            default:
                guard let model = value(ProviderProfiles.openaiModelKey), value(ProviderProfiles.openaiApiKeyKey) != nil else { continue }
                section["model"] = model
                if let effort = value(ProviderProfiles.openaiEffortKey) { section["effort"] = effort }
                section["text_only"] = store[ProviderProfiles.openaiTextOnlyKey] == "true"
            }
            return .payload(extra.merging(["provider": section]) { _, new in new })
        }
        if openAIKey, let server = (ProviderServers.list(store) ?? []).first(where: { $0.id != excludingServer }) {
            return .payload(extra.merging(["server": ["action": "use", "id": server.id] as [String: Any]]) { _, new in new })
        }
        if excludingProfile != .chatgpt, ProviderProfiles.isConfigured(.chatgpt) { return .onlyChatGPT }
        return .none
    }

    // MARK: The commit

    /// Prepares `body` (setup-api code inside the capture) and commits it
    /// through this assistant's writer with the request's authority at the
    /// writer's decision point and before staging.
    private func commit(label: String, request: ControlMessage, acceptPending: Bool = true,
                        _ body: () async -> [String: Any]) async -> PhoneProviderResult {
        guard let manager else { return .refused("error") }
        let (change, prepared) = await SettingsCapture.prepare(origin: "phone", label: label, acceptPending: acceptPending, body)
        guard let change else {
            let code = (prepared["error"] as? [String: Any])?["code"] as? String ?? "refused"
            switch code {
            case "exists", "stale", "not_found", "servers_damaged", "sign_in_required", "last_provider": return .refused(code)
            default: return .refused(validity.isValid ? "refused" : "revoked")
            }
        }
        guard validity.isValid else { return .refused("revoked") }
        if change.isNoop { return PhoneProviderResult(ok: true, code: "applied", status: "applied") }
        if let hook = Self.beforeCommitForTesting { await hook(request.requestID ?? "") }
        guard validity.isValid else { return .refused("revoked") }
        let still = UncheckedCheckpoint(Self.checkpoint(validity))
        let result = await manager.settingsWriter.commit(change, stillValid: { try still.call() })
        switch result.state {
        case .applied: return PhoneProviderResult(ok: true, code: "applied", status: "applied")
        case .pending: return PhoneProviderResult(ok: true, code: "pending", status: "pending")
        default: return .refused(Self.writerCode(result, validity: validity))
        }
    }

    static func writerCode(_ result: SettingsCommitResult, validity: PhoneRequestValidity) -> String {
        switch result.state {
        case .busy: return "busy"
        case .uncertain: return "uncertain"
        case .partial: return "partial"
        case .refused:
            if result.code == "conflict" { return "stale" }
            if result.code == "busy" { return "busy" }
            if result.code == "admission" { return validity.isValid ? "busy" : "revoked" }
            return validity.isValid ? "refused" : "revoked"
        case .error: return result.code == "busy" ? "busy" : "error"
        default: return "refused"
        }
    }
}

/// The attempt a phone's `start` opened, known once `start` returns (the
/// sign-in's end callback is given before).
final class PhoneAttemptBox: @unchecked Sendable {
    var attempt: String?
}
