import Foundation

/// The pairing code a menu page is showing.
struct MenuPhoneCode {
    let payload: String
    let expiresAt: Int64
    let qr: [String]
    /// The phones that were paired when the code was made (their ids). A
    /// phone that appears in the list while the code is showing is
    /// reported as paired; whose code it used is not known (another
    /// surface's newer code may have paired it).
    let before: [String]
    /// The offer's number in the running assistant: the code is shown
    /// only while the assistant says that offer is the open one. The
    /// number says which offer is open; it is not an identity of a
    /// completed pairing, and the assistant forgets it at every recovery
    /// of its phone link (the code may then still be good).
    var serial = 0
}

/// The side effects of the menu's Phone app card (phone channel, stage S6;
/// always shown since PHONE_MENU_DEFAULT_ON_PLAN §3.3), behind closures so
/// the selftest drives the page flows with fakes.
///
/// Pairing starts only on the computer, and only while Briglia runs: the
/// running assistant owns the phone link and its relay connections, and the
/// live menu (served by that assistant) asks it directly. A menu opened
/// while Briglia is stopped shows the card and says so.
struct MenuPhoneEnvironment {
    /// The card is shown (always, on or off), except on a settings page
    /// opened for another assistant: that page's remote would be the first
    /// assistant's, so it points at the assistant's own menu instead.
    var enabled: () -> Bool = { !MenuChild.active }
    /// The profile serving this menu owns the phone link.
    var isExtra = AssistantProfile.isExtra
    /// The running assistant's phone surface
    /// (`ConversationManager.phoneRemote`); nil when no assistant runs.
    var remote: (([String: Any]) -> [String: Any])?
    /// The running assistant's switch state (`phoneSwitchState()`), read on
    /// or off; nil when no assistant runs. Never the gated `remote`.
    var switchState: (() -> [String: Any])?
    /// The saved choice now (a live read, for display).
    var saved: () -> (on: Bool, source: PhoneAppSwitch.Source) = { PhoneAppSwitch.saved() }
    /// Linux, Briglia stopped: whether an installed service unit still
    /// forces the app on (it would decide at the next start).
    var unitForcesOn: () -> Bool = {
        #if os(Linux)
        return !AgentServiceSupport.unitsForcingPhone().isEmpty
        #else
        return false
        #endif
    }
}

extension MenuWorkflow {
    private var phonePairWarning: String? {
        guard env.phone.isExtra else { return nil }
        return L(PhoneCommand.pairingWarning,
                 "Esegui l’abbinamento solo con una persona di cui ti fidi. Questo assistente può leggere tutti i messaggi nella stanza condivisa, compresi quelli indirizzati ad altri assistenti. Potrebbe anche essere in grado di leggere i file su questo computer.")
    }

    /// The `phone` block of the page status (PHONE_MENU_DEFAULT_ON_PLAN §3.3).
    /// `saved` is the saved choice; `switch_running` and `pending` come from
    /// the running assistant's own answer; the pairing status is asked only
    /// while that assistant runs with the app on.
    func phoneStatus() -> [String: Any]? {
        guard env.phone.enabled() else {
            phoneCode = nil
            return MenuChild.active ? ["child": true, "profile": AssistantProfile.selectedName] : nil
        }
        let saved = env.phone.saved()
        let savedBlock: [String: Any] = ["on": saved.on, "source": saved.source.rawValue]
        guard let remote = env.phone.remote, let switchState = env.phone.switchState else {
            phoneCode = nil
            return ["running": false, "saved": savedBlock, "unit_forces_on": env.phone.unitForcesOn()]
        }
        let state = switchState()
        let running = state["running"] as? [String: Any] ?? [:]
        let runningOn = running["on"] as? Bool ?? false
        var out: [String: Any] = [:]
        if runningOn {
            out = (remote(["action": "status"])["status"] as? [String: Any]) ?? [:]
        } else {
            phoneCode = nil
        }
        out["running"] = true
        out["saved"] = state["saved"] ?? savedBlock
        out["switch_running"] = running
        out["pending"] = state["pending"] as? Bool ?? false
        out["applies_on_restart"] = state["applies_on_restart"] as? Bool ?? runningOn
        guard runningOn else { return out }
        if let warning = phonePairWarning { out["pair_warning"] = warning }
        if let code = phoneCode {
            let open = out["pairing_open"] as? Bool ?? false
            let ids = ((out["phones"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
            let serial = (out["pairing_serial"] as? NSNumber)?.intValue ?? 0
            if let joined = ids.first(where: { !code.before.contains($0) }) {
                // A phone appeared while the code was showing: the page
                // says which phone was paired. (Not a statement about
                // whose code it used: see `MenuPhoneCode.before`.)
                phoneCode = nil
                out["just_paired"] = joined
            } else if !open || Int64(now().timeIntervalSince1970) >= code.expiresAt || (serial != 0 && serial != code.serial) {
                // Run out, cancelled, used up, or ended by a newer code
                // that another surface made: this page's code is dead and
                // is not shown.
                phoneCode = nil
                out["code_ended"] = true
            } else if serial != code.serial {
                // A code is open and the assistant no longer knows its
                // number (it recovered its phone link from its files, or
                // was started again): this page cannot tell whether the
                // open code is the one it shows. It stops showing it and
                // says that, not that the code is dead: after a save that
                // failed with the file as it was, the code is still good.
                phoneCode = nil
                out["code_untracked"] = true
            } else {
                out["code"] = ["payload": code.payload, "expires_at": code.expiresAt, "qr": code.qr,
                               "seconds_left": max(0, code.expiresAt - Int64(now().timeIntervalSince1970))] as [String: Any]
            }
        }
        return out
    }

    /// The page's words for a refusal of the assistant, in its language;
    /// the assistant's own (English) words for anything it has no
    /// translation for.
    private func phoneRefusalText(_ reply: [String: Any]) -> String {
        switch reply["code"] as? String ?? "" {
        case "restoring":
            return L("Briglia is replacing its memory right now. Try again in a moment.",
                     "Briglia sta sostituendo la sua memoria. Riprova tra un momento.")
        case "updating":
            return L("Briglia is updating. Try again in a moment.", "Briglia si sta aggiornando. Riprova tra un momento.")
        case "files" where reply["message"] as? String == ConversationManager.phoneOrphanedFilesText:
            // (0.2.80) Trying again cannot help: the key the pairings were
            // made with is missing.
            return L("The phone link\u{2019}s files belong to a phone key that is missing, so a new pairing cannot use them. Use \u{201c}Reset phone link\u{2026}\u{201d} below, then pair the phones again.",
                     "I file del collegamento con il telefono appartengono a una chiave che non c\u{2019}\u{00e8} pi\u{00f9}, quindi un nuovo abbinamento non pu\u{00f2} usarli. Usa \u{201c}Azzera il collegamento\u{2026}\u{201d} qui sotto, poi abbina di nuovo i telefoni.")
        case "files":
            return L("The list of phones cannot be read right now. Try again in a moment.",
                     "L\u{2019}elenco dei telefoni non si pu\u{00f2} leggere in questo momento. Riprova tra un momento.")
        case "storage":
            return L("Could not save to disk. Nothing was changed. Try again.",
                     "Impossibile salvare su disco. Non \u{00e8} cambiato nulla. Riprova.")
        case "code_storage":
            return L("Could not save to disk, so no new code was made. A code that was showing before may have stopped working. Try again.",
                     "Impossibile salvare su disco, quindi non \u{00e8} stato creato un nuovo codice. Un codice mostrato prima potrebbe non funzionare pi\u{00f9}. Riprova.")
        case "busy":
            return L("A message from the phone is arriving right now. Try again in a moment.",
                     "Sta arrivando un messaggio dal telefono. Riprova tra un momento.")
        case "too_many":
            return L("No more phones can be paired. Remove one first.", "Non si possono abbinare altri telefoni. Rimuovine prima uno.")
        case "gone":
            return L("That phone is not paired any more.", "Quel telefono non \u{00e8} pi\u{00f9} abbinato.")
        case "unknown_outcome":
            return L("The disk reported a problem and the result is not certain. Look at the list again in a moment.",
                     "Il disco ha segnalato un problema e il risultato non \u{00e8} certo. Riguarda l\u{2019}elenco tra un momento.")
        default:
            return (reply["message"] as? String) ?? L("Something went wrong. Try again.", "Qualcosa \u{00e8} andato storto. Riprova.")
        }
    }

    /// The Phone app card's actions; nil for any other action.
    ///
    /// `checkpoint` throws when the request may no longer act (its link
    /// was replaced, the page was closed, the menu is shutting down, a
    /// newer phone action replaced it). It is called immediately before
    /// every request that changes something in the running assistant, in
    /// the same step of the main actor: the page's request reaches this
    /// function through a task that runs after the request was admitted,
    /// and nothing is suspended between the check and the change.
    func performPhoneAction(
        _ action: String, _ body: [String: Any], checkpoint: () throws -> Void
    ) throws -> (Bool, String?)? {
        guard ["phone_pair", "phone_pair_cancel", "phone_remove", "phone_reset", "phone_relay_add", "phone_relay_reset"].contains(action) else { return nil }
        guard env.phone.enabled() else { return (false, nil) }
        guard let remote = env.phone.remote else {
            return (false, L("Briglia is not running. Start it (top right), then pair the phone.",
                             "Briglia non \u{00e8} in funzione. Avvialo (in alto a destra), poi abbina il telefono."))
        }
        /// A request that changes the assistant: checked, then made.
        func change(_ request: [String: Any]) throws -> [String: Any] {
            try checkpoint()
            return remote(request)
        }
        switch action {
        case "phone_pair":
            // Only the menu consumes this choice. Never save it or forward
            // it to the phone link, even when replacing an existing code.
            if let warning = phonePairWarning, body["pair_confirmation"] as? String != "show_code" {
                return (false, warning)
            }
            let before = ((remote(["action": "status"])["status"] as? [String: Any])?["phones"] as? [[String: Any]] ?? [])
                .compactMap { $0["id"] as? String }
            let reply = try change(["action": "pair"])
            guard reply["ok"] as? Bool == true, let payload = reply["payload"] as? String, let expires = reply["expires_at"] as? Int64,
                  let qr = reply["qr"] as? [String] else {
                phoneCode = nil
                return (false, phoneRefusalText(reply))
            }
            phoneCode = MenuPhoneCode(
                payload: payload, expiresAt: expires, qr: qr, before: before, serial: (reply["serial"] as? NSNumber)?.intValue ?? 0)
            return (true, nil)
        case "phone_pair_cancel":
            // Only this page's own code (a newer one of another surface
            // stays). With no code on the page nothing is asked of the
            // assistant, and there is nothing to check.
            if let code = phoneCode { _ = try change(["action": "pair_cancel", "serial": code.serial]) }
            phoneCode = nil
            return (true, nil)
        case "phone_remove":
            let erase = body["erase"] as? Bool ?? false
            let name = str(body, "name")
            // (0.2.80) The confirmation carries the row's pairing id: exactly
            // that phone, never another with the same short id.
            let reply = try change(["action": "unpair", "pairing": str(body, "pairing"), "erase": erase])
            guard reply["ok"] as? Bool == true else { return (false, phoneRefusalText(reply)) }
            return (true, erase
                ? L("Removed \u{201c}\(name)\u{201d}. When that phone is next online, Briglia tells it to erase its messages. Briglia keeps trying for 30 days, unless you reset the phone link.",
                    "\u{201c}\(name)\u{201d} \u{00e8} stato rimosso. Quando quel telefono torner\u{00e0} online, Briglia gli dir\u{00e0} di cancellare i suoi messaggi. Briglia continua a provarci per 30 giorni, a meno che tu non azzeri il collegamento con i telefoni.")
                : L("Removed \u{201c}\(name)\u{201d}. What it has received stays readable on that phone.",
                    "\u{201c}\(name)\u{201d} \u{00e8} stato rimosso. Ci\u{00f2} che ha ricevuto resta leggibile su quel telefono."))
        case "phone_relay_add", "phone_relay_reset":
            // (Stage S11) The user's own relay: the running assistant
            // announces the new list to the paired phones first.
            let add = action == "phone_relay_add"
            let reply = try change(["action": "relays", "verb": add ? "add" : "reset", "address": str(body, "address")])
            guard reply["ok"] as? Bool == true else {
                switch reply["code"] as? String ?? "" {
                case "address":
                    return (false, L("That is not a relay address Briglia can use. Give a wss:// address, for example wss://relay.example.org",
                                     "Questo non \u{00e8} un indirizzo di relay che Briglia pu\u{00f2} usare. Indica un indirizzo wss://, per esempio wss://relay.example.org"))
                case "too_many":
                    return (false, L("At most 8 relays. Remove one first.", "Al massimo 8 relay. Rimuovine prima uno."))
                case "relays_not_known":
                    // (Codex S11 round 1, R1) The outcome is not known: never "nothing was changed".
                    return (false, L("The relay list could not be saved or read back, so it is not known yet whether the change took effect. What the paired phones need to find this computer is kept, and delivery resumes once the list can be read again. Check the list again in a moment.",
                                     "Non \u{00e8} stato possibile salvare o rileggere l\u{2019}elenco dei relay, quindi non si sa ancora se la modifica ha avuto effetto. Ci\u{00f2} che serve ai telefoni abbinati per trovare questo computer viene conservato, e la consegna riprende appena l\u{2019}elenco torna leggibile. Ricontrolla l\u{2019}elenco tra un momento."))
                default:
                    return (false, phoneRefusalText(reply))
                }
            }
            return (true, add
                ? L("Relay added. Paired phones are told the new list; the old relays stay until each phone has it.",
                    "Relay aggiunto. Ai telefoni abbinati viene comunicato il nuovo elenco; i relay precedenti restano finch\u{00e9} ogni telefono non l\u{2019}ha ricevuto.")
                : L("Back to the default relays. Paired phones are told the new list first.",
                    "Tornati ai relay predefiniti. Ai telefoni abbinati viene comunicato prima il nuovo elenco."))
        default:
            let reply = try change(["action": "reset"])
            guard reply["ok"] as? Bool == true else {
                // (0.2.80) A refused reset changed nothing: an open code
                // still works and stays. After an uncertain one the page's
                // usual serial and status checks decide whether it shows.
                if reply["code"] as? String == "unknown_outcome" {
                    return (false, L("The reset did not finish (the disk reported a problem). Run it again.",
                                     "L\u{2019}azzeramento non \u{00e8} finito (il disco ha segnalato un problema). Eseguilo di nuovo."))
                }
                return (false, phoneRefusalText(reply))
            }
            phoneCode = nil
            let everywhere = env.phone.isExtra ? "" : L(" for all assistants on this computer", " per tutti gli assistenti su questo computer")
            return (true, L("The phone link was reset\(everywhere). Every phone was removed; pair them again to use the app.",
                            "Il collegamento con i telefoni \u{00e8} stato azzerato\(everywhere). Tutti i telefoni sono stati rimossi: abbinali di nuovo per usare l\u{2019}app."))
        }
    }
}
