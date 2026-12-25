import Foundation
#if canImport(Glibc)
import Glibc
#endif

// Phone polish plan v9, Part B (§1): starting with no AI provider.
//
// One readiness rule for the main AI provider, read from one settings
// snapshot. It decides the startup mode (setup or full), the backstop in
// front of every model request (`SessionAffinity.headers` / `decorate`),
// the `/status` and doctor lines, and — with explicit login facts — the
// policy that a running Briglia never lets the last usable provider be
// removed through Briglia (§1.4).

/// The run mode of a ConversationManager (§1.2, §1.3). `.setup` can become
/// `.full` once, through `.starting`; never the reverse.
enum RunMode: String {
    case setup
    case starting
    case full
}

/// A model request refused before it was built further: no usable main AI
/// provider is set up (§1.5). Thrown by the backstop only.
struct ProviderNotReady: LocalizedError, Equatable {
    /// The readiness rule that failed (one of today's configure() texts).
    let reason: String
    var errorDescription: String? { "No AI provider is set up now (\(reason))" }
}

enum ProviderReadiness {
    // MARK: The rule (§1.1)

    /// Today's three startup rules of `configure()` and their texts, on one
    /// settings snapshot (the Sign in with ChatGPT route needs no runtime
    /// key, SIWC plan §3.8, D25). nil = ready.
    static func problem(stored: [String: String]) -> String? {
        if stored[ProviderAccounts.bindingKey] != nil { return ProviderAccounts.unavailable }
        func value(_ key: String) -> String { (stored[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        switch LLMProvider.fromStoredValue(stored[KeychainHelper.llmProviderKey]) {
        case .openRouter:
            return value(KeychainHelper.openRouterApiKeyKey).isEmpty ? "Please configure your OpenRouter API key" : nil
        case .lmStudio:
            return value(KeychainHelper.lmStudioModelKey).isEmpty ? "Please configure your local model name" : nil
        case .openAICompatible:
            if value(KeychainHelper.openAICompatibleBaseURLKey).isEmpty { return "Please configure your OpenAI-compatible endpoint URL" }
            if value(KeychainHelper.openAICompatibleModelKey).isEmpty { return "Please configure your OpenAI-compatible model name" }
            if value(KeychainHelper.openAICompatibleApiKeyKey).isEmpty && !ChatGPTRoute.isSIWCSelected(stored: stored) {
                return "Please configure your OpenAI-compatible API key"
            }
            return nil
        }
    }

    static func isReady(_ stored: [String: String]) -> Bool { problem(stored: stored) == nil }

    // MARK: Removal policy (§1.4)

    /// The login facts the removal rule takes as explicit inputs.
    struct LoginFacts: Equatable {
        /// A legacy ChatGPT login (credential, not "sign in again") is in
        /// this assistant's auth store.
        var legacyLogin: Bool
        /// A Sign in with ChatGPT login is present and enabled (usable) for
        /// this assistant's selection.
        var siwcLogin: Bool

        static let none = LoginFacts(legacyLogin: false, siwcLogin: false)
    }

    static let removalRefusalText = "This is the AI provider Briglia is using, and no other is set up. Add or choose another one first."

    /// Ready for the removal rule only: the §1.1 rules, and — for this rule
    /// only — a ChatGPT route needs a usable login on the route it selects.
    static func readyForRemoval(stored: [String: String], login: LoginFacts) -> Bool {
        guard isReady(stored) else { return false }
        guard stored[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.chatgpt.rawValue else { return true }
        return ChatGPTRoute.isSIWCSelected(stored: stored) ? login.siwcLogin : login.legacyLogin
    }

    /// A change that would make a ready provider unready in a running
    /// Briglia is refused (the text), writing nothing. nil = allowed.
    static func removalRefusal(before: [String: String], after: [String: String],
                               auth: (before: LoginFacts, after: LoginFacts)) -> String? {
        guard enforcesRemoval else { return nil }
        guard readyForRemoval(stored: before, login: auth.before),
              !readyForRemoval(stored: after, login: auth.after) else { return nil }
        return removalRefusalText
    }

    /// The rule for a direct write of `changes` (nil = delete) to the store
    /// as it is now, the login facts read from the auth files (unchanged by
    /// such a write).
    static func removalRefusal(applying changes: [String: String?], to before: [String: String] = KeychainHelper.loadSnapshot()) -> String? {
        guard enforcesRemoval else { return nil }
        var after = before
        for (key, value) in changes { if let value { after[key] = value } else { after.removeValue(forKey: key) } }
        return removalRefusal(before: before, after: after,
                              auth: (currentLoginFacts(stored: before), currentLoginFacts(stored: after)))
    }

    /// Only a running Briglia (the settings owner) enforces the rule; the
    /// offline menu and setup-api may remove the last provider (the next
    /// start is setup mode).
    nonisolated(unsafe) static var enforcesRemovalForTesting: Bool?
    static var enforcesRemoval: Bool { enforcesRemovalForTesting ?? ProcessKind.isDaemon }

    /// The login facts of this assistant as the store and the auth files
    /// are now (reads only).
    static func currentLoginFacts(stored: [String: String]) -> LoginFacts {
        // The settings owner can already hold secrets.lock here. An extra
        // assistant's scope must come from the supplied snapshot too.
        let directory = SubscriptionSharing.storeDirectory(stored: stored)
        let legacy: Bool
        if let state = try? SubscriptionAuthStore(directory: directory).read(),
           state.credential != nil, state.requiresLogin != true {
            legacy = true
        } else {
            legacy = false
        }
        // The SIWC login of THIS selection, usable now: the same capture the
        // request path makes at operation start, without its rebind (reads only).
        let siwc: Bool
        let store = SIWCStore(directory: directory)
        if case .siwc(let selection) = ChatGPTRoute.resolve(stored: stored),
           (try? ChatGPTRoute.capture(selection, store: store, rebind: false)) != nil ||
            SIWCSelection.approvedLogin(selection, store: store) {
            siwc = true
        } else {
            siwc = false
        }
        return LoginFacts(legacyLogin: legacy, siwcLogin: siwc)
    }

    // MARK: The backstop (§1.5)

    /// Every lane but `.probe` (a setup check of a key or server the user is
    /// adding) is refused when readiness fails, before anything of the
    /// request or the affinity state is touched. One log line per refusal.
    static func backstop(lane: AffinityLane) throws {
        if case .probe = lane { return }
        let stored = backstopSettingsForTesting ?? KeychainHelper.loadSnapshot()
        guard let problem = problem(stored: stored) else {
            noteReady()
            return
        }
        print("[ProviderReadiness] refused a model request (\(laneKind(lane))): no AI provider is set up — \(problem)")
        refusalsForTesting += 1
        noteRefusal()
        throw ProviderNotReady(reason: problem)
    }

    static func laneKind(_ lane: AffinityLane) -> String {
        switch lane {
        case .main: return "main"
        case .archive: return "archive"
        case .subagent: return "subagent"
        case .ephemeral: return "ephemeral"
        case .probe: return "probe"
        }
    }

    nonisolated(unsafe) static var refusalsForTesting = 0
    /// Selftests that build requests from explicit contexts, with no settings
    /// store of their own: the settings the backstop judges instead of the
    /// stored ones (so no test writes a provider into a store). Only the
    /// backstop reads it; never set outside selftests.
    nonisolated(unsafe) static var backstopSettingsForTesting: [String: String]?

    // MARK: The full-mode alert (§1.5): one state change each way

    private static let alertLock = NSLock()
    nonisolated(unsafe) private static var alertsArmed = false
    nonisolated(unsafe) private static var alertOpen = false
    /// Selftests: what the alert center was told (`failure` / `success`).
    nonisolated(unsafe) static var alertEventForTesting: ((String) -> Void)?

    static let alertText = "No AI provider is set up now: restart Briglia"

    /// Set when the manager reaches full mode: from then on a refusal is
    /// reported once (setup mode expects refusals and says so itself).
    static func armAlerts(_ armed: Bool) {
        alertLock.lock(); alertsArmed = armed; if !armed { alertOpen = false }; alertLock.unlock()
    }

    private static func noteRefusal() {
        alertLock.lock()
        let fire = alertsArmed && !alertOpen
        if fire { alertOpen = true }
        alertLock.unlock()
        guard fire else { return }
        alertEventForTesting?("failure")
        Task { _ = await MaintenanceAlertCenter.shared.reportFailure(.providerReadiness, error: alertText, deterministic: true) }
    }

    private static func noteReady() {
        alertLock.lock()
        let clear = alertOpen
        alertOpen = false
        alertLock.unlock()
        guard clear else { return }
        alertEventForTesting?("success")
        Task { _ = await MaintenanceAlertCenter.shared.reportSuccess(.providerReadiness) }
    }

    /// Readiness came back while no request was made (the poll loop's look):
    /// the open alert is cleared the same way.
    static func noteReadinessReturned() { noteReady() }

    /// Whether the full-mode alert is open now (the poll loop looks only then).
    static var alertIsOpen: Bool { alertLock.lock(); defer { alertLock.unlock() }; return alertOpen }
}

/// The fixed texts of setup mode (§1.2, §1.4, §1.5, §1.6).
enum SetupModeText {
    /// The reply to a message while no provider is set up: one message, EN
    /// then IT, with the app sentence only when a phone is paired (the
    /// switch on and a known, non-empty list of phones: `setupTextPhoneOn`).
    ///
    /// `hosted`: a Briglia that the Briglia app on the computer runs (host
    /// contract) points to that app's settings instead of a command typed
    /// in a terminal; every other Briglia says what it always said.
    static func reply(phoneOn: Bool, hosted: Bool = HostContext.isHosted) -> String {
        if hosted {
            let en = "I can't answer yet: no AI provider is set up. On the computer, open Briglia’s settings from the Briglia app and add one (OpenRouter is the quickest)."
                + (phoneOn ? " You can also add one in the Briglia app on your phone: Settings → Provider." : "")
            let it = "Non posso ancora rispondere: nessun fornitore AI è configurato. Sul computer, apri le impostazioni di Briglia dall’app Briglia e aggiungine uno (OpenRouter è il più rapido)."
                + (phoneOn ? " Puoi aggiungerlo anche nell'app Briglia sul telefono: Impostazioni → Fornitore." : "")
            return en + "\n\n" + it
        }
        let en = "I can't answer yet: no AI provider is set up. On the computer, run `\(AssistantProfile.commandPrefix) menu` and add one (OpenRouter is the quickest)."
            + (phoneOn ? " You can also add one in the Briglia app: Settings → Provider." : "")
        let it = "Non posso ancora rispondere: nessun fornitore AI è configurato. Sul computer esegui `\(AssistantProfile.commandPrefix) menu` e aggiungine uno (OpenRouter è il più rapido)."
            + (phoneOn ? " Puoi aggiungerlo anche nell'app Briglia: Impostazioni → Fornitore." : "")
        return en + "\n\n" + it
    }

    static var startupLine: String { startupLine(hosted: HostContext.isHosted) }
    static func startupLine(hosted: Bool) -> String {
        hosted
            ? "⚠ No AI provider is set up yet: Briglia runs in setup mode. Messages get a short reply saying how to add one (Briglia’s settings, from the Briglia app)."
            : "⚠ No AI provider is set up yet: Briglia runs in setup mode. Messages get a short reply saying how to add one (`\(AssistantProfile.commandPrefix) menu`)."
    }

    static let pruneRefusal = "No AI provider is set up yet, so there is nothing to summarize."

    /// `/status` first line in setup mode.
    static func statusSetupLine(phoneOn: Bool, hosted: Bool = HostContext.isHosted) -> String {
        if hosted {
            return "⚠️ No AI provider set up yet — Briglia is in setup mode. Open Briglia’s settings from the Briglia app on the computer"
                + (phoneOn ? ", or Settings → Provider in the phone app" : "")
        }
        return "⚠️ No AI provider set up yet — Briglia is in setup mode. Run `\(AssistantProfile.commandPrefix) menu` on the computer" + (phoneOn ? " or Settings → Provider in the app" : "")
    }

    /// `/status` and doctor after a kind-(a) change in full mode.
    static let notReadyNowEN = "No AI provider set up now: restart Briglia (it will start in setup mode)"
    static let notReadyNowIT = "Nessun fornitore AI configurato ora: riavvia Briglia (si avvierà in modalità di configurazione)"

    /// The turn's failure text for `ProviderNotReady` (§1.5).
    static var turnFailure: String { turnFailure(hosted: HostContext.isHosted) }
    static func turnFailure(hosted: Bool) -> String {
        "No AI provider is set up now. " + restartToSetUpEN(hosted) + "\n\n"
            + "Ora non c'è nessun fornitore AI configurato. " + restartToSetUpIT(hosted)
    }

    /// How to get a provider back: restart (it starts in setup mode), then
    /// the settings, as this Briglia reaches them.
    private static func restartToSetUpEN(_ hosted: Bool) -> String {
        hosted ? "Turn Briglia off and on again in the Briglia app to set one up (it starts in setup mode: then add one in Briglia’s settings, from the app)."
               : "Restart Briglia to set one up (it starts in setup mode: run `\(AssistantProfile.commandPrefix) menu`)."
    }
    private static func restartToSetUpIT(_ hosted: Bool) -> String {
        hosted ? "Spegni e riaccendi Briglia dall’app Briglia per configurarne uno (si avvia in modalità di configurazione: poi aggiungine uno nelle impostazioni di Briglia, dall’app)."
               : "Riavvia Briglia per configurarne uno (si avvia in modalità di configurazione: esegui `\(AssistantProfile.commandPrefix) menu`)."
    }

    /// The wipe's added lines (§1.4).
    static var wipeSignedOutStillReady: String { wipeSignedOutStillReady(hosted: HostContext.isHosted) }
    static func wipeSignedOutStillReady(hosted: Bool) -> String {
        hosted
            ? "ChatGPT was signed out. To keep using Briglia, sign in again or choose another provider in Briglia’s settings, from the Briglia app.\n\n"
                + "ChatGPT è stato disconnesso. Per continuare a usare Briglia, accedi di nuovo o scegli un altro fornitore nelle impostazioni di Briglia, dall’app Briglia."
            : "ChatGPT was signed out. To keep using Briglia, sign in again or choose another provider with `\(AssistantProfile.commandPrefix) menu`.\n\n"
                + "ChatGPT è stato disconnesso. Per continuare a usare Briglia, accedi di nuovo o scegli un altro fornitore con `\(AssistantProfile.commandPrefix) menu`."
    }
    static var wipeSelectionCleared: String { wipeSelectionCleared(hosted: HostContext.isHosted) }
    static func wipeSelectionCleared(hosted: Bool) -> String {
        "This assistant no longer uses the shared ChatGPT login, so no AI provider is set up now. " + restartToSetUpEN(hosted) + "\n\n"
            + "Questo assistente non usa più l'accesso ChatGPT condiviso, quindi ora non c'è nessun fornitore AI configurato. " + restartToSetUpIT(hosted)
    }
    static var wipeSignedOutAndCleared: String { wipeSignedOutAndCleared(hosted: HostContext.isHosted) }
    static func wipeSignedOutAndCleared(hosted: Bool) -> String {
        "ChatGPT was signed out and this assistant no longer uses it, so no AI provider is set up now. " + restartToSetUpEN(hosted) + "\n\n"
            + "ChatGPT è stato disconnesso e questo assistente non lo usa più, quindi ora non c'è nessun fornitore AI configurato. " + restartToSetUpIT(hosted)
    }

    /// The wipe's added line, if any (§1.4): only when ChatGPT was the
    /// active provider and its step reported no failure; the kind is
    /// decided by the resulting readiness, the wording by what the step did.
    static func wipeLine(chatgptWasActive: Bool, onSIWC: Bool, outcome: SubscriptionSharing.WipeOutcome,
                         after: [String: String]) -> String? {
        guard chatgptWasActive, !outcome.failed else { return nil }
        let facts = outcome.forRoute(siwc: onSIWC)
        if ProviderReadiness.isReady(after) {
            return facts.signedOut ? wipeSignedOutStillReady : nil
        }
        switch (facts.signedOut, facts.selectionCleared) {
        case (true, true): return wipeSignedOutAndCleared
        // (Codex Part B R1-3) "no longer uses the shared login" only when a
        // usable login really stays for the others; no login found adds nothing.
        case (false, true): return facts.loginKept ? wipeSelectionCleared : nil
        default: return nil
        }
    }
}

/// What the running daemon's mode is, for `briglia doctor` (another
/// process): a small file in the data root, the pid and the mode.
enum RunModeFile {
    static var url: URL { StoragePaths.dataRoot.appendingPathComponent("run-mode") }

    static func write(_ mode: RunMode) {
        // (Under a host a third word says so, for another process's
        // wording; without a host the file is what it always was.)
        let text = HostContext.isHosted ? "\(getpid()) \(mode.rawValue) host\n" : "\(getpid()) \(mode.rawValue)\n"
        _ = try? PrivateStorage.writeAtomically(Data(text.utf8), to: url)
    }

    /// Whether the live daemon was started by a host (the Briglia app).
    static func liveIsHosted() -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
        guard parts.count >= 3, parts[2] == "host", let pid = Int32(parts[0]), pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return false }
        return true
    }

    /// The mode of a live daemon, nil when none runs (or the file is stale).
    static func readLive() -> RunMode? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
        guard parts.count >= 2, let pid = Int32(parts[0]), let mode = RunMode(rawValue: String(parts[1])) else { return nil }
        guard pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return mode
    }
}
