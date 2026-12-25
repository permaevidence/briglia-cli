import Foundation

// The menu's Sign in with ChatGPT card (SIWC plan §2.1, §3.2 step 10, §3.10,
// §5, §5.1). The flow lives in the process that serves the page: the
// running daemon (live hub) or, with no daemon, this menu process (it then
// publishes through a short offline commit). The saved email is confined
// to an explicit local card request, separate from the page status.

extension MenuWorkflow {
    static let siwcActions: Set<String> = ["siwc_method", "siwc_account", "siwc_continue", "siwc_paste", "siwc_cancel", "siwc_failed",
                                           "siwc_logout", "siwc_use", "siwc_switch_legacy"]

    /// The card's data (merged into `chatgpt.siwc`).
    func siwcPayload() -> [String: Any] {
        let stored = KeychainHelper.loadSnapshot()
        let info = SIWCSurface.info(stored: stored)
        var out: [String: Any] = [
            "label": SIWCSurface.label, "legacy_label": SIWCSurface.legacyLabel,
            "opted_in": SIWCSurface.optedIn(stored), "route": SIWCSurface.route(stored) ?? "",
            "login": info.login, "selected": info.selected, "registrations": info.registrations,
            "manage_usage": SIWCSurface.manageUsageURL,
            "flow": siwcFlow.status.json,
        ]
        if let opening = siwcOpening, siwcFlow.isWaiting, siwcFlow.status.pending == opening {
            out["flow"] = ["state": "starting"]
        }
        // The flow's own outcome in the page's language, so a callback error,
        // the timeout or "saved but not switched" shows after polling too
        // (Codex D-R6), not only as an action's answer.
        if let message = siwcMessage(siwcFlow.status.message) { out["flow_message"] = message }
        if let invite = SIWCSurface.invitation(stored) { out["invitation"] = invite }
        if let state = info.planState, info.selected {
            var entry = SIWCPlanEntry(); entry.state = state; entry.reason = info.planReason
            out["plan_state"] = state.rawValue
            out["plan_text"] = planText(entry)
        }
        if info.twoEntriesNote { out["two_entries"] = L(SIWCSurface.twoEntriesMessage, "Questo account ora ha due voci Briglia in Impostazioni ChatGPT → Utilizzo, una per accesso.") }
        if info.login == "ambiguous" { out["notice"] = L(ChatGPTRoute.chooseAgainMessage, "Scegli di nuovo ChatGPT: la selezione di questo assistente è incompleta o è stata cambiata da un Briglia più vecchio. Non è stato inviato nulla.") }
        if let sharing = SubscriptionSharing.scopeStatus() { out["scope"] = sharing }
        out["legacy_login"] = SIWCSurface.legacyLoginPresent()
        if !Self.computerMenu { out["individual"] = true }
        return out
    }

    func planText(_ entry: SIWCPlanEntry) -> String {
        switch entry.state {
        case .ok: return L("Using ChatGPT plan", "Usa il piano ChatGPT")   // the Manage usage link follows
        case .limitReached: return L("Usage limit reached. Briglia is paused until your plan has room again. Review your plan or this app's limit in ChatGPT settings.",
                                     "Limite di utilizzo raggiunto. Briglia è in pausa finché il piano non ha di nuovo spazio. Controlla il piano o il limite di questa app nelle impostazioni di ChatGPT.")
        case .signInRequired: return L("Your ChatGPT sign-in for Briglia has expired or was revoked. Sign in again.",
                                       "L\u{2019}accesso a ChatGPT per Briglia è scaduto o è stato revocato. Accedi di nuovo.")
        case .notAvailable: return L("ChatGPT says this account or workspace can't use its plan in Briglia. Nothing will be retried.",
                                     "ChatGPT dice che questo account o spazio di lavoro non può usare il piano in Briglia. Non verrà ritentato nulla.")
        }
    }

    /// Fixed English/Italian text for a flow message (the flow's own strings
    /// are English; known ones are translated, the rest shown as is).
    func siwcMessage(_ text: String?) -> String? {
        guard let text else { return nil }
        let it: [String: String] = [
            SIWCSharedSwitch.refusal.message: "Controlla l’account ChatGPT condiviso e gli assistenti interessati, poi conferma di nuovo il cambio.",
            SIWCFlow.browserFailedHelp: "Se ChatGPT ha mostrato una pagina di errore, il messaggio lì spiega il motivo (per esempio una regola dell\u{2019}account o dello spazio di lavoro). Briglia non ha ricevuto un motivo. Puoi riprovare, usare un altro account o scegliere un altro metodo nelle impostazioni.",
            SIWCFlow.cancelledInBrowser: "L\u{2019}accesso è stato annullato nel browser.",
            SIWCFlow.policyDenied: "ChatGPT ha rifiutato questo accesso per una regola dell\u{2019}account o dello spazio di lavoro (3p_delegated_access_policy_denied). Briglia non ha cambiato nulla. Puoi provare un altro account ChatGPT, chiedere all\u{2019}amministratore o scegliere un altro metodo nelle impostazioni.",
            SIWCFlow.unrecognizedRefusal: "ChatGPT ha rifiutato questo accesso (motivo non riconosciuto). Briglia non ha cambiato nulla.",
            SIWCFlow.firstUseNotice: "Stai usando il tuo piano ChatGPT. Briglia compare in Impostazioni ChatGPT → Utilizzo, dove puoi impostarne il limite. Se “usa i crediti dopo aver raggiunto i limiti del piano” è attivo per Briglia, ChatGPT può continuare a rispondere con i crediti e Briglia non può saperlo.",
            "Signed in. Briglia now uses ChatGPT (Sign in with ChatGPT).": "Accesso fatto. Ora Briglia usa ChatGPT (Accedi con ChatGPT).",
            SIWCError.planUsageOffMessage: "Questo accesso a ChatGPT non include l\u{2019}uso del piano. Attiva l\u{2019}uso del piano (accedi di nuovo e consentilo) o scegli un altro metodo.",
            "ChatGPT sign-in cancelled.": "Accesso a ChatGPT annullato.",
            CallbackPaste.Rejection.expired.rawValue + " " + SIWCFlow.browserFailedHelp: "Questo link di accesso è scaduto. Se ChatGPT ha mostrato una pagina di errore, il messaggio lì spiega il motivo. Briglia non ha ricevuto un motivo. Puoi riprovare, usare un altro account o scegliere un altro metodo nelle impostazioni.",
            CallbackPaste.Rejection.expired.rawValue: "Questo link di accesso è scaduto.",
            SIWCFlow.savedNotSwitchedMessage: "Accesso annullato. ChatGPT aveva già restituito l\u{2019}accesso, quindi è salvato, ma Briglia non è passato a usarlo. Usa “Usa ChatGPT per Briglia” se lo vuoi.",
            SIWCFlow.saveUnconfirmedMessage: "Briglia non ha potuto confermare il salvataggio dell\u{2019}accesso. Gli assistenti usano ancora l\u{2019}account ChatGPT precedente.",
            SIWCFlow.switchUnconfirmedMessage: "Hai effettuato l\u{2019}accesso, ma non è confermato che tutti gli assistenti usino il nuovo account. Controlla ChatGPT in briglia menu.",
            SIWCFlow.cancelledElsewhere: "Questo accesso a ChatGPT è stato annullato (da un\u{2019}operazione sulla memoria o da un ripristino). Ricomincia.",
            SIWCFlow.ownerChangedMessage: "Briglia si è avviato mentre accedevi, quindi questo accesso non è stato salvato. Accedi di nuovo dal Briglia in funzione.",
            "Signed in. Briglia is busy with a task, so it switches to Sign in with ChatGPT when the task finishes.": "Accesso fatto. Briglia è occupato, quindi passerà ad Accedi con ChatGPT quando finisce il lavoro in corso.",
            "Signed out of ChatGPT (Sign in with ChatGPT).": "Disconnesso da ChatGPT (Accedi con ChatGPT).",
            SIWCLogoutOutcome.unconfirmedMessage: "Disconnesso su questo computer; la disconnessione remota non è confermata. Scollega Briglia in Impostazioni ChatGPT → Utilizzo (chatgpt.com/settings/usage).",
        ]
        guard lang == "it" else { return text }
        return it[text] ?? text
            .replacingOccurrences(of: SIWCFlow.notUsedYet.lead, with: "Hai effettuato l\u{2019}accesso, ma questo assistente non usa ancora ChatGPT: ")
            .replacingOccurrences(of: SIWCFlow.notUsedYet.end, with: " Scegli “Usa ChatGPT per Briglia” in briglia menu, oppure invia /subscription use.")
    }

    /// ChatGPT model/effort/use on the SIWC route (nil = not this route).
    func performSIWCRouteEdit(_ action: String, _ body: [String: Any]) async -> (Bool, String?)? {
        // Stage S8 (Codex round 1, R3): a phone choosing ChatGPT again while
        // this assistant's saved ChatGPT selection is on Sign in with
        // ChatGPT re-activates that route (never the legacy login's).
        let reactivate = action == "chatgpt_use" && body["route"] as? String == "siwc"
            && SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot())
        guard reactivate || SIWCSurface.route() == "siwc" else { return nil }
        // (A phone request's scope is checked at the writer's decision point.)
        let scope = Self.requestScope
        // (Its authority at the writer's decision point, which runs under
        // the store's lock: a flag, no store read. Its basis against the
        // snapshot the activation is prepared from, outside that lock; the
        // writer then requires the route to be that snapshot's: Codex
        // round 2, C4.)
        let decide: (@Sendable () throws -> Void)? = scope.map { s in { try s.check() } }
        let basis: (([String: String]) throws -> Void)? = scope.map { s in { store in try s.checkBasis(against: store) } }
        let result: SIWCFlow.ActivationResult
        switch action {
        case "chatgpt_model":
            let model = str(body, "model")
            guard ResponsesAdapter.subscriptionKnownModels.contains(where: { $0.id == model }) else { return (false, L("Unknown model.", "Modello sconosciuto.")) }
            result = await siwcFlow.activate(origin: origin, model: model, effort: requestedEffort(body, model: model), decide: decide, basis: basis)
        case "effort" where activeLane == .chatgpt:
            let effort = str(body, "effort")
            let model = KeychainHelper.load(key: ChatGPTRoute.siwcModelKey) ?? ResponsesAdapter.subscriptionDefaultModel
            guard ResponsesAdapter.allowedEfforts(model: model).contains(effort) else { return (false, L("This model doesn\u{2019}t take that effort.", "Questo modello non accetta quel livello.")) }
            result = await siwcFlow.activate(origin: origin, effort: effort, decide: decide, basis: basis)
        case "chatgpt_use", "chatgpt_browser", "chatgpt_code":
            guard action == "chatgpt_use" else { return nil }
            result = await siwcFlow.activate(origin: origin, decide: decide, basis: basis)
        default: return nil
        }
        await reload()
        switch result {
        case .success(let applied):
            siwcEditPending = !applied
            if !applied { scope?.markPending() }
            return (true, applied ? L("Saved.", "Salvato.") : L("Saved. Briglia applies it when its current task finishes.", "Salvato. Briglia lo applica quando finisce il lavoro in corso."))
        case .failure(let why): return (false, why)
        }
    }

    // The local router supplies a positive generation after checking the
    // cookie and POST headers. Terminal calls use zero, phone calls carry
    // a task-local scope. Neither is supplied by the request body.
    private static var computerMenu: Bool { AssistantProfile.isDefault && !MenuChild.active }
    var siwcAccountRefusal: String {
        L("Check the ChatGPT account and assistants again before continuing.",
          "Controlla di nuovo l’account ChatGPT e gli assistenti prima di continuare.")
    }

    struct MenuSIWCAccount {
        let login: String
        let choice: SIWCSurface.AccountChoice
        let basis: String
        let reusableID: String?

        var json: [String: Any] {
            var out: [String: Any] = ["login": login, "basis": basis, "switch_required": choice.switchRequired]
            if login == "signed_out" || login == "sign_in_required" { out["email"] = choice.email }
            if let proposal = choice.proposal {
                out["names"] = proposal.names
                out["name_count"] = proposal.names.count
                out["switch_confirmation"] = proposal.confirmation
            }
            return out
        }
    }

    func siwcAccountCard(_ admission: MenuValidity.Ticket) throws -> MenuSIWCAccount {
        guard admission.generation > 0, validity.authCheck != nil, Self.requestScope == nil, origin == "menu", Self.computerMenu,
              closing == nil, !env.assistants.restoreGateUp(), validity.isValid(admission),
              !["waiting", "finishing", "cancelling"].contains(siwcFlow.status.state) else { throw SIWCSharedSwitch.refusal }
        let store = SIWCStore.resolved()
        let stored = try KeychainHelper.strictSnapshot()
        let info = SIWCSurface.info(stored: stored, store: store)
        guard SIWCSurface.optedIn(stored), try SIWCSurface.checkedScope(store) == .shared,
              ["signed_out", "sign_in_required", "invalid_client", "plan_usage_off"].contains(info.login)
                || (info.login == "signed_in" && info.selected) else { throw SIWCSharedSwitch.refusal }
        let choice = SIWCSurface.accountChoice(store: store)
        let regs = try store.readRegistrations(), file = try store.readTokens()
        let saved = SIWCSurface.reusableRegistration(regs, tokens: file)
        guard choice.email == saved.flatMap(SIWCSurface.displayEmail),
              (saved == nil) == (info.login == "invalid_client") else { throw SIWCSharedSwitch.refusal }
        // A comparison value for this page and this exact reusable login,
        // even in solo mode or when no displayable email is available.
        // The switch itself always requires the flow's own evidence.
        let id = saved?.clientId ?? regs?.active ?? ""
        let fields: [String] = [siwcCardNonce.uuidString, String(admission.generation), String(admission.epoch),
                      info.login, id, saved?.sub ?? "", file?.record(id)?.generation ?? "",
                      choice.email ?? "", String(choice.switchRequired), choice.proposal?.confirmation ?? ""]
        return MenuSIWCAccount(login: info.login, choice: choice,
                               basis: RuntimeFS.sha256(try SIWCStore.encode(fields)), reusableID: saved?.clientId)
    }

    struct MenuSIWCStart {
        let pending: String
        let client: String
    }

    private func siwcContinue(_ body: [String: Any], _ admission: MenuValidity.Ticket) async -> (Bool, String?) {
        let refused = (false, Optional(siwcAccountRefusal))
        guard let request = SIWCRemote.Start(body), request.opensLink == nil,
              !env.assistants.restoreGateUp() else { return refused }
        let fresh = request.new == true
        let store = SIWCStore.resolved()
        let client: String
        if body["account_basis"] != nil || fresh {
            guard let card = try? siwcAccountCard(admission), body["account_basis"] as? String == card.basis else { return refused }
            if fresh {
                if card.choice.switchRequired {
                    guard let proposal = card.choice.proposal, !proposal.names.isEmpty,
                          request.confirmation == proposal.confirmation else { return refused }
                } else if request.confirmation != nil { return refused }
                client = SIWCEndpoint.dynamicClient
            } else {
                guard card.login != "signed_in", let id = card.reusableID else { return refused }
                client = id
            }
        } else {
            // First use has no account card. A missing flag must never
            // silently register a replacement for a broken saved client.
            do {
                let regs = try store.readRegistrations(), file = try store.readTokens()
                if let regs, !regs.registrations.isEmpty {
                    guard admission.generation == 0 || !Self.computerMenu,
                          let saved = SIWCSurface.reusableRegistration(regs, tokens: file) else { return refused }
                    client = saved.clientId
                } else {
                    guard Self.computerMenu else { return refused }
                    client = SIWCEndpoint.dynamicClient
                }
            } catch { return refused }
        }
        guard validity.isValid(admission) else { return refused }
        siwcCardNonce = UUID()
        let mode: SIWCFlow.Mode = request.mode == "paste" || !env.browserLikely ? .paste : .browser
        let status = await siwcFlow.start(mode: mode, consent: body["consent"] as? Bool == true,
                                         newRegistration: fresh, confirmedSharedSwitch: request.confirmation)
        guard status.state == "waiting", let pending = status.pending else {
            return (false, siwcMessage(status.message))
        }
        Self.requestPending?.siwcStart = MenuSIWCStart(pending: pending, client: client)
        siwcOpening = pending
        if request.confirmation != nil { siwcMenuSwitch = pending }
        if validity.isValid(admission) {
            _ = await SIWCSurface.setOptIn(true, origin: "menu")
            await reload()
        }
        return (true, nil)
    }

    /// Recheck after start and reload have suspended. Only the exact
    /// unexpired attempt we are returning may occupy the pending slot.
    /// The flow and writer independently check the proposal at activation.
    func siwcCanOpen(_ start: MenuSIWCStart, confirmation: String?) -> Bool {
        let status = siwcFlow.status
        guard siwcFlow.isWaiting, status.pending == start.pending, !env.assistants.restoreGateUp(),
              let url = status.url, let items = URLComponents(string: url)?.queryItems,
              items.first(where: { $0.name == "client_id" })?.value == start.client else { return false }
        do {
            let store = SIWCStore.resolved()
            let scope = try SIWCSurface.checkedScope(store)
            let regs = try store.readRegistrations()
            guard var file = try store.readTokens(), store.pendingIsCurrent(file, start.pending),
                  (file.pendingLoginBy ?? AssistantProfile.defaultName) == AssistantProfile.selectedName else { return false }
            if start.client != SIWCEndpoint.dynamicClient {
                return SIWCSurface.reusableRegistration(regs, tokens: file)?.clientId == start.client
            }
            guard scope == .shared, Self.computerMenu else { return false }
            guard let regs, regs.active != nil else { return confirmation == nil }
            guard try SIWCSharedSwitch.requiresConfirmation() else { return confirmation == nil }
            guard let confirmation else { return false }
            // Read-only copy for comparing the pre-start proposal. Never
            // clear a live marker or ignore another attempt's reservation.
            file.pendingLogin = nil
            file.pendingLoginBy = nil
            file.pendingExpiresAt = nil
            return try SIWCSharedSwitch.proposal(store: store, registrations: regs, file: file).confirmation == confirmation
        } catch { return false }
    }

    func performSIWC(_ action: String, _ body: [String: Any], _ admission: MenuValidity.Ticket) async -> (Bool, String?) {
        guard Self.requestScope == nil, origin == "menu" else { return (false, nil) }
        if admission.generation > 0, ["siwc_paste", "siwc_cancel", "siwc_failed"].contains(action) {
            guard let pending = body["pending"] as? String, pending == siwcFlow.status.pending else {
                return (false, siwcAccountRefusal)
            }
        }
        switch action {
        case "siwc_account":
            guard admission.generation > 0, Self.computerMenu else { return (false, nil) }
            Self.requestPending?.wantsSIWCAccount = true
            return (true, nil)
        case "siwc_method":
            // Opening the selector or choosing in it switches nothing: it
            // only shows that method's sign-in (§2.1 "Choose sign-in method").
            let route = str(body, "route")
            guard route == "siwc" || route == "legacy" else { return (false, L("Unknown choice.", "Scelta sconosciuta.")) }
            // On the SIWC route, choosing legacy only shows its sign-in; the
            // route and the login stay until the user completes the switch
            // there (Codex D-R7).
            if route == "legacy", SIWCSurface.route() == "siwc" { return (true, nil) }
            let r = await SIWCSurface.setOptIn(route == "siwc", origin: "menu")
            await reload()
            return r.state == .applied ? (true, nil) : (false, r.message ?? L("Not saved.", "Non salvato."))
        case "siwc_continue":
            return await siwcContinue(body, admission)
        case "siwc_paste":
            // (0.2.80) Decided on the result of the attempt this paste acted
            // on, not on the flow's status after the reload's suspension.
            let validity = self.validity
            let result = await siwcFlow.pasteResult(str(body, "text"), authority: { try validity.check(admission) })
            // An idle paste can see a previous final, complete with its id.
            // Only the paste that ended the attempt owns its extra outcome.
            if result.endedAttempt, ["done", "failed", "cancelled"].contains(result.status.state),
               let pending = result.status.pending, !pending.isEmpty,
               let box = Self.requestPending { box.pasteOutcome = result.status }
            await reload()
            // A finished flow's outcome is shown once, by the card itself
            // (flow_message); only a refused paste or a success answers here.
            switch result.status.state {
            case "waiting": return (false, siwcMessage(result.reply))
            case "done" where result.status.outcome == "signed_in": return (true, siwcMessage(result.status.message))
            default: return (true, nil)
            }
        case "siwc_cancel", "siwc_failed":
            if let pending = body["pending"] as? String {
                _ = await siwcFlow.cancelAttempt(pending, browserFailed: action == "siwc_failed")
            } else {
                _ = await siwcFlow.cancel(browserFailed: action == "siwc_failed")
            }
            await reload()
            return (true, nil)   // the card shows the outcome (flow_message), once
        case "siwc_logout":
            let r = await SIWCSurface.logout(writer: siwcFlow.writer)
            await reload()
            return (r.ok, siwcMessage(r.message))
        case "siwc_use":
            let r = await siwcFlow.activate(origin: "menu")
            await reload()
            switch r {
            case .success(let applied):
                return (true, applied ? L("Briglia now uses ChatGPT (Sign in with ChatGPT).", "Ora Briglia usa ChatGPT (Accedi con ChatGPT).")
                                      : L("Saved. Briglia switches when its current task finishes.", "Salvato. Briglia passa al nuovo accesso quando finisce il lavoro in corso."))
            case .failure(let why): return (false, why)
            }
        case "siwc_switch_legacy":
            // The explicit switch back: the legacy selection (it removes the
            // SIWC selection keys, stage C), then the opt-in is cleared.
            guard SIWCSurface.legacyLoginPresent() else {
                return (false, L("Sign in with the legacy method first.", "Accedi prima con il metodo precedente."))
            }
            let stored = KeychainHelper.loadSnapshot()
            let saved = stored[ChatGPTRoute.siwcModelKey] ?? ResponsesAdapter.subscriptionDefaultModel
            // A saved retired model (0.2.80) is kept, never replaced by the default.
            let model = ResponsesAdapter.subscriptionKnownModels.contains { $0.id == saved } ? saved : ResponsesAdapter.subscriptionDefaultModel
            var effort = stored[ChatGPTRoute.siwcEffortKey] ?? "high"
            if !ResponsesAdapter.allowedEfforts(model: model).contains(effort) { effort = "high" }
            let result = await env.subscription(["action": "select", "model": model, "effort": effort], {})
            guard result["ok"] as? Bool == true else { await reload(); return (false, applyError(result)) }
            _ = await SIWCSurface.setOptIn(false, origin: "menu")
            await reload()
            return (true, result["state"] as? String == "pending"
                    ? L("Saved. Briglia switches to the legacy sign-in when its current task finishes.", "Salvato. Briglia passa all\u{2019}accesso precedente quando finisce il lavoro in corso.")
                    : L("Briglia now uses ChatGPT (legacy Codex sign-in).", "Ora Briglia usa ChatGPT (accesso Codex precedente)."))
        default:
            return (false, L("Unknown action.", "Azione sconosciuta."))
        }
    }

    /// (0.2.80) A paste's own final outcome, for its response
    /// (`siwc_outcome`): the page shows its message unless it already shows
    /// the response's own message or renders that same final in the official
    /// sign-in panel (marked `data-siwc-final`), which only the page knows.
    /// A login that was saved is `ok`.
    func pasteOutcomeJSON(_ outcome: SIWCFlow.Status) -> [String: Any] {
        var out: [String: Any] = ["state": outcome.state, "ok": ["signed_in", "pending", "saved"].contains(outcome.outcome ?? "")]
        if let pending = outcome.pending { out["pending"] = pending }
        if let value = outcome.outcome { out["outcome"] = value }
        if let message = siwcMessage(outcome.message) { out["message"] = message }
        return out
    }
}
