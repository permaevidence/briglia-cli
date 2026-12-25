import BrigliaLink
import Foundation

/// The side effects of the menu's Assistants page (MULTI_ASSISTANT_PLAN
/// §10.2, §28.3, §28.6), behind closures so the selftest drives the real
/// page flows with fakes. Live implementations use `AssistantControl`
/// (provisional create, lease-validated stop, supervisor/unit start) and, for
/// another assistant's settings, that profile's own `setup-api` child.
struct MenuAssistantsEnvironment {
    /// The page shows the Assistants section: default's menu, also with one
    /// assistant, not a settings page opened for another assistant.
    var enabled: () -> Bool = { AssistantProfile.isDefault && !MenuChild.active }
    /// Registry + lease probe (cheap); bot/model come from `details`.
    var cards: (_ details: (String) -> (botUsername: String?, model: String?)) -> [AssistantControl.Card] = { details in
        AssistantControl.cards(details: details)
    }
    var readRoster: () throws -> MachineDirectory.Roster = { try MachineDirectory().status() }
    /// `briglia --profile <n> setup-api status` for one extra (slow: run off
    /// the main actor, cached by the page).
    var readDetails: @Sendable (String) -> (botUsername: String?, model: String?) = { AssistantControl.readDetails(profile: $0) }
    var create: (AssistantControl.CreateRequest, _ validate: @escaping (String) async throws -> String?) async throws -> Void = { r, validate in
        try await AssistantControl.create(r, autostart: false, validate: validate)
    }
    /// Both answer in the language of the page.
    var start: @Sendable (_ profile: String, _ language: String) throws -> String = { try AssistantControl.start($0, language: $1) }
    var stop: @Sendable (_ profile: String, _ language: String) throws -> String = { try AssistantControl.stop($0, language: $1) }
    /// The Mac app looks after Briglia, and Briglia is off there.
    var offInApp: () -> Bool = {
        #if os(macOS)
        return ExtrasBoot.app() == .off
        #else
        return false
        #endif
    }
    var stayingOn: (_ service: Bool) -> [String] = { AssistantControl.stayingOn(service: $0) }
    /// Stop and delete another assistant, if it still has the name the user
    /// confirmed. Returns the folders that stay.
    var delete: @Sendable (_ profile: String, _ name: String) throws -> [String] = { profile, name in
        guard let record = try AssistantRegistry.read(.live)?.record(profile), record.displayName == name else {
            throw AssistantControl.DeleteRefusal.changed
        }
        return try AssistantControl.delete(profile, generation: record.generation)
    }
    /// Name and character of THIS (default) assistant; the live hub runs it in the barrier.
    var renameSelf: (String, AssistantCharacter?) throws -> String = { try AssistantName.set($0, character: $1) }
    /// Those of another assistant, through its own setup-api child: it holds
    /// that assistant's shared memory-replacement lock, and hands the change
    /// to the assistant if it runs.
    var renameOther: @Sendable (_ profile: String, _ name: String, _ character: AssistantCharacter?) -> [String: Any] = { profile, name, character in
        var assistant = ["name": name]
        if let character { assistant["character"] = character.rawValue }
        return MenuAssistantsEnvironment.setupAPIChild(profile: profile, verb: "apply", request: ["assistant": assistant])
    }
    var openSettings: @Sendable (String) throws -> Void = { try AssistantControl.openSettings($0) }
    /// getMe for a pasted token (validation inside the bot's reservation).
    var botInfo: (String) async throws -> ManagedBotAPI.BotInfo = { try await ManagedBotAPI.getMe(token: $0) }
    /// The owner's private chat (default's pairing): a new bot is paired with it.
    var ownerChatId: () -> String? = {
        let v = (KeychainHelper.load(key: KeychainHelper.telegramChatIdKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }
    var defaultName: () -> String = { AssistantName.current() }
    var defaultBotUsername: () -> String? = { KeychainHelper.load(key: KeychainHelper.telegramBotUsernameKey) }
    /// The live hub: a /deleteuserdata wipe or Mind import holds the restore
    /// gate (every Assistants action is refused meanwhile).
    var restoreGateUp: () -> Bool = { false }
    /// The live hub (Codex stage-4 S4-R1-6): an Assistants operation is
    /// admitted by the running assistant for its whole lifetime (refused
    /// while a wipe/import, a settings change or an update pause is on; those
    /// wait for it). Offline (no running Briglia) there is nothing to admit.
    var admit: () async -> Bool = { true }
    var release: () async -> Void = {}
    var existingProfiles: () -> Set<String> = {
        var names = Set(((try? AssistantRegistry.read(.live)) ?? nil)?.records.map(\.name) ?? [])
        names.formUnion(AssistantProfile.listExtras())
        return names
    }

    static func setupAPIChild(profile: String, verb: String, request: [String: Any]) -> [String: Any] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: AssistantControl.executable)
        p.arguments = ["--profile", profile, "setup-api", verb]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: AssistantProfile.environmentKey)
        env[AssistantProfile.experimentalKey] = "1"
        p.environment = env
        let input = Pipe(), out = Pipe()
        p.standardInput = input
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return SetupAPICore.errorResponse(code: "spawn", message: "\(error)") }
        input.fileHandleForWriting.write((try? JSONSerialization.data(withJSONObject: request)) ?? Data())
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
            ?? SetupAPICore.errorResponse(code: "child", message: "no answer from that assistant's settings")
    }
}

extension MenuWorkflow {
    static let assistantTemplates: [(id: String, en: String, it: String)] = [
        ("health", "Health", "Salute"), ("work", "Work", "Lavoro"),
        ("personal", "Personal", "Personale"), ("coder", "Coder", "Programmatore"),
    ]

    var assistantsEnabled: Bool { env.assistants.enabled() }

    /// Cards are sorted for display, independently of directory order. Only
    /// publish choices from a complete, matching read. A solo installation
    /// has no registry cards and must already have a readable main identity.
    private func characterChoices(for cards: [AssistantControl.Card]) -> (free: [AssistantCharacter], basis: String, names: Set<String>)? {
        guard assistantsEnabled, let members = try? env.assistants.readRoster().members,
              members.first?.id == AssistantProfile.defaultName,
              Set(members.map(\.id)).count == members.count else { return nil }
        if cards.isEmpty {
            guard members.count == 1, members[0].name.utf8.elementsEqual(env.assistants.defaultName().utf8) else { return nil }
        } else {
            guard cards.count == members.count, Set(cards.map(\.profile)).count == cards.count else { return nil }
            for card in cards {
                guard card.state == "active", card.isDefault == (card.profile == AssistantProfile.defaultName),
                      let member = members.first(where: { $0.id == card.profile }),
                      member.name.utf8.elementsEqual(card.name.utf8) else { return nil }
            }
        }
        let used = Set(members.map(\.character))
        // An opaque comparison for a form left open across a rename, swap
        // or id reuse. No member identities or directory metadata on the wire.
        let rows = members.map { [$0.id, $0.generation, $0.name, $0.character.rawValue] }
        guard used.count == members.count, let data = try? JSONEncoder().encode(rows) else { return nil }
        return (AssistantCharacter.allCases.filter { !used.contains($0) }, RuntimeFS.sha256(data),
                Set(members.map { $0.name.lowercased() }))
    }

    /// The `assistants` block of the page status (nil when hidden).
    func assistantsStatus() -> [String: Any]? {
        guard assistantsEnabled else { return nil }
        refreshAssistantDetails(force: false)
        let cards = env.assistants.cards { [weak self] profile in
            if profile == AssistantProfile.defaultName {
                return (self?.env.assistants.defaultBotUsername(), self?.defaultModelLabel())
            }
            let d = self?.assistantDetails[profile]
            return (d?.botUsername, d?.model)
        }
        var out: [String: Any] = [
            "cards": cards.map { c -> [String: Any] in
                var d: [String: Any] = ["profile": c.profile, "name": c.name, "state": c.state, "running": c.running,
                                        "autostart": c.autostart, "has_bot": c.hasBot, "is_default": c.isDefault]
                if let b = c.botUsername, !b.isEmpty { d["bot"] = "@" + b }
                if let m = c.model, !m.isEmpty { d["model"] = m }
                if let own = c.character { d["character"] = own }
                if c.failed { d["failed"] = true }
                if c.older { d["older"] = true }
                if c.running {
                    if assistantTurningOff == c.profile { d["stopping"] = true }
                } else if c.autostart, !c.failed, let at = assistantTurnedOnAt[c.profile], now().timeIntervalSince(at) < 60 {
                    d["starting"] = true
                }
                return d
            },
            "max": AssistantProfile.maxProfiles,
            "templates": Self.assistantTemplates.map { ["id": $0.id, "name": lang == "it" ? $0.it : $0.en] },
            "gate": env.assistants.restoreGateUp(),
            "owner_paired": env.assistants.ownerChatId() != nil,
        ]
        if let choices = characterChoices(for: cards) {
            out["free_characters"] = choices.free.map(\.rawValue)
            out["character_basis"] = choices.basis
        }
        if let busy = assistantsBusy { out["busy"] = busy }
        if closing == "stop", let note = AssistantControl.stayingOnNote(env.assistants.stayingOn(env.live?.mode == "service"), lang) {
            out["stays_on"] = note
        }
        return out
    }

    private func defaultModelLabel() -> String? {
        let ai = aiStatus()
        return (ai["model_label"] as? String) ?? (ai["model"] as? String)
    }

    /// Re-read every extra's bot/model in the background (at most every
    /// 60 s unless forced, e.g. after an action).
    func refreshAssistantDetails(force: Bool) {
        guard assistantsEnabled, assistantDetailsTask == nil else { return }
        if !force, let at = assistantDetailsAt, now().timeIntervalSince(at) < 60 { return }
        assistantDetailsAt = now()
        let names = env.assistants.cards { _ in (nil, nil) }.filter { !$0.isDefault && $0.state == "active" }.map(\.profile)
        let read = env.assistants.readDetails
        assistantDetailsTask = Task { @MainActor [weak self] in
            let results = await Task.detached { () -> [String: (botUsername: String?, model: String?)] in
                var out: [String: (botUsername: String?, model: String?)] = [:]
                for n in names { out[n] = read(n) }
                return out
            }.value
            guard let self else { return }
            for (k, v) in results { self.assistantDetails[k] = MenuWorkflow.AssistantDetail(botUsername: v.botUsername, model: v.model) }
            self.assistantDetailsTask = nil
        }
    }

    var assistantGateMessage: String {
        L("Briglia is replacing its memory, applying settings or updating right now. Try again in a moment.",
          "Briglia sta sostituendo la sua memoria, applicando impostazioni o aggiornandosi. Riprova tra un momento.")
    }

    /// The Assistants actions. Nil = not an Assistants action.
    func performAssistantAction(_ action: String, _ body: [String: Any], checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?)? {
        guard action.hasPrefix("assistant_") else { return nil }
        guard assistantsEnabled else { return (false, L("Several assistants aren't available here.", "Più assistenti non sono disponibili qui.")) }
        guard !env.assistants.restoreGateUp() else { return (false, assistantGateMessage) }
        // (Phone polish Part B, R6 sweep) the default's own rename is admitted
        // like the others: it writes this assistant's name directly, and the
        // live hub's settings barrier excludes nothing.
        guard await env.assistants.admit() else { return (false, assistantGateMessage) }
        do {
            let result = try await assistantActionBody(action, body, checkpoint: checkpoint)
            await env.assistants.release()
            return result
        } catch {
            await env.assistants.release()
            throw error
        }
    }

    /// Whether it is starting now, which its card says for as long as it is
    /// true, and what else there is to say.
    private func turnOn(_ profile: String) async throws -> (starting: Bool, said: String) {
        let start = env.assistants.start, language = lang
        assistantTurnedOnAt[profile] = now()
        do {
            let said = try await Task.detached { try start(profile, language) }.value
            refreshAssistantDetails(force: true)
            let starting = AssistantControl.starting(language)
            assistantTurnedOnAt[profile] = said.hasPrefix(starting) ? now() : nil
            guard said.hasPrefix(starting) else { return (false, said) }
            return (true, said.dropFirst(starting.count).trimmingCharacters(in: .whitespaces))
        } catch {
            assistantTurnedOnAt[profile] = nil
            throw error
        }
    }

    private func assistantActionBody(_ action: String, _ body: [String: Any], checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        func s(_ k: String) -> String { ((body[k] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let profile = s("profile")
        switch action {
        case "assistant_add":
            guard assistantsBusy == nil else { return (false, L("Another assistant is being set up \u{2014} one moment.", "Un altro assistente è in preparazione: un momento.")) }
            let name = s("name")
            let validation = AssistantName.validate(name)
            guard case .valid(let display) = validation else {
                if validation == .tooManyBytes { return (false, AssistantName.invalidMessage(validation)) }
                return (false, L("Give the assistant a name (up to 40 characters).", "Dai un nome all\u{2019}assistente (fino a 40 caratteri)."))
            }
            let taken = env.assistants.existingProfiles()
            var id = s("profile").lowercased()
            if id.isEmpty { id = ManagedBots.profileId(fromName: display, taken: taken) }
            guard AssistantProfile.isUsableExtraName(id) else {
                return (false, L("The short name may use lower-case letters without accents, digits and -, up to 24 (not default, all, shared or profiles).",
                                 "Il nome breve può usare lettere minuscole senza accenti, cifre e -, fino a 24 (non default, all, shared o profiles)."))
            }
            guard !taken.contains(id) else { return (false, L("The short name ‘\(id)’ is already used; choose another.", "Il nome breve ‘\(id)’ è già usato; scegline un altro.")) }
            // Omission keeps automatic assignment, even without a readable
            // roster. Never normalize or downgrade an explicit choice.
            var character: AssistantCharacter?
            if let field = body["character"] {
                guard let raw = field as? String, let choice = AssistantCharacter(rawValue: raw) else {
                    return (false, L("Choose a listed character or select “Assign automatically”.",
                                     "Scegli un personaggio in elenco o seleziona “Assegna automaticamente”."))
                }
                let cards = env.assistants.cards { _ in (nil, nil) }
                guard let choices = characterChoices(for: cards), choices.free.contains(choice),
                      body["character_basis"] == nil || body["character_basis"] as? String == choices.basis else {
                    return (false, L("The character list changed or is unavailable. Choose again or select “Assign automatically”.",
                                     "L’elenco dei personaggi è cambiato o non è disponibile. Scegli di nuovo o seleziona “Assegna automaticamente”."))
                }
                guard !choices.names.contains(display.lowercased()) else {
                    return (false, L("That name is already in use. Choose another name.",
                                     "Questo nome è già in uso. Scegli un altro nome."))
                }
                // Provisioning checks this exact choice again under the registry lock.
                character = choice
            }
            let token = s("token")
            guard token.isEmpty || AssistantRegistry.digest(.bot, token) != nil else {
                return (false, L("That doesn't look like a bot token (123456789:AA…, from @BotFather).", "Non sembra un token di bot (123456789:AA…, da @BotFather)."))
            }
            let template = s("template")
            let request = AssistantControl.CreateRequest(
                profile: id, displayName: display, botToken: token.isEmpty ? nil : token,
                inheritance: (body["copy_keys"] as? Bool ?? true) ? .inherit : .disabled,
                chatId: token.isEmpty ? nil : env.assistants.ownerChatId(),
                template: Self.assistantTemplates.contains { $0.id == template } ? template : nil,
                character: character)
            let info = env.assistants.botInfo
            try checkpoint()
            assistantsBusy = "adding"
            defer { assistantsBusy = nil }
            do {
                try await env.assistants.create(request) { token in
                    try checkpoint()
                    let me = try await info(token)
                    try checkpoint()
                    return me.username
                }
            } catch let voided as MenuValidity.Voided {
                throw voided
            } catch {
                return (false, ManagedBotAPI.scrub("\(error)", token: token))
            }
            refreshAssistantDetails(force: true)
            let added = L("Added ‘\(display)’", "Aggiunto ‘\(display)’")
            let later = token.isEmpty
                ? L(" You can write to it from the phone app, or give it a Telegram bot in its Settings.", " Puoi scrivergli dall’app per il telefono, o dargli un bot Telegram nelle sue Impostazioni.")
                : env.assistants.ownerChatId() == nil
                    ? L(" To use it on Telegram, connect its chat in its Settings.", " Per usarlo su Telegram, collega la sua chat nelle sue Impostazioni.")
                    : L(" To use it on Telegram, open its bot and press Start once.", " Per usarlo su Telegram, apri il suo bot e premi Avvia una volta.")
            // Then what Turn on does. Creating never turns Briglia on: while
            // it is off, the new assistant stays off too. The others can go
            // on without the first one, whose page this then isn't.
            guard env.live != nil || env.assistants.offInApp() || !env.assistants.stayingOn(false).isEmpty else {
                return (true, added + L(". It’s still off, because Briglia isn’t running. Turn it on with the button on its card.",
                                        ". È ancora spento, perché Briglia non è in funzione. Accendilo con il pulsante sulla sua scheda.") + later)
            }
            // Stop pressed meanwhile: it is there, and stays off. A second
            // Create doesn't count, because it is refused while this one runs.
            do { try checkpoint() } catch MenuValidity.Voided.superseded {}
            do {
                let (starting, said) = try await turnOn(id)
                guard starting else { return (true, added + ". " + said + later) }
                return (true, added + L(". It’s starting: its card shows when it’s on.", ". Si sta avviando: la sua scheda mostra quando è acceso.")
                    + later + (said.isEmpty ? "" : " " + said))
            } catch {
                return (true, added + L(", but it isn’t on yet. ", ", ma non è ancora acceso. ") + MenuEnvironment.oneLanguage("\(error)", lang)
                    + L(" Try again with the button on its card.", " Riprova con il pulsante sulla sua scheda."))
            }

        case "assistant_start", "assistant_stop":
            guard AssistantProfile.isUsableExtraName(profile) else {
                return (false, L("The first assistant is started and stopped with the button at the top right.", "Il primo assistente si avvia e si ferma con il pulsante in alto a destra."))
            }
            try checkpoint()
            do {
                if action == "assistant_start" {
                    let said = try await turnOn(profile).said
                    return (true, said.isEmpty ? nil : said)
                }
                let stop = env.assistants.stop, language = lang
                assistantTurnedOnAt[profile] = nil
                assistantTurningOff = profile
                defer { assistantTurningOff = nil }
                let said = try await Task.detached { try stop(profile, language) }.value
                refreshAssistantDetails(force: true)
                return (true, said)
            } catch {
                return (false, "\(error)")
            }

        case "assistant_delete":
            guard AssistantProfile.isUsableExtraName(profile) else {
                return (false, AssistantControl.DeleteRefusal.first.text(lang))
            }
            let name = s("name")
            try checkpoint()
            let delete = env.assistants.delete
            assistantTurningOff = profile
            defer { assistantTurningOff = nil }
            do {
                let kept = try await Task.detached { try delete(profile, name) }.value
                assistantDetails[profile] = nil
                refreshAssistantDetails(force: true)
                return (true, L("Assistant deleted.", "Assistente eliminato.")
                    + kept.map { L(" Its files stay in: \($0)", " I suoi file restano in: \($0)") }.joined())
            } catch let refusal as AssistantControl.DeleteRefusal {
                return (false, refusal.text(lang))
            } catch { return (false, "\(error)") }

        case "assistant_rename":
            let name = s("name")
            guard case .valid = AssistantName.validate(name) else { return (false, AssistantName.invalidMessage(AssistantName.validate(name))) }
            // Sent only when it changes. The registry checks it again.
            var character: AssistantCharacter?
            if let field = body["character"] {
                guard let choice = (field as? String).flatMap(AssistantCharacter.init(rawValue:)),
                      characterChoices(for: env.assistants.cards { _ in (nil, nil) })?.free.contains(choice) == true else {
                    return (false, L("The character list changed. Choose again.", "L’elenco dei personaggi è cambiato. Scegli di nuovo."))
                }
                character = choice
            }
            let picked = character
            func saved(_ name: String) -> String {
                picked == nil ? L("Renamed to ‘\(name)’.", "Rinominato in ‘\(name)’.") : L("Name and character saved.", "Nome e personaggio salvati.")
            }
            try checkpoint()
            if profile == AssistantProfile.defaultName {
                var said = ""
                var failure: String?
                let rename = env.assistants.renameSelf
                let ran = try await env.barrier(5) {
                    try checkpoint()
                    do { said = try rename(name, picked) } catch { failure = "\(error)" }
                }
                guard ran else { return (false, MenuHost.busyText(lang)) }
                if let failure { return (false, failure) }
                await reload()
                return (true, saved(said))
            }
            guard AssistantProfile.isUsableExtraName(profile) else { return (false, nil) }
            let other = env.assistants.renameOther
            let result = await Task.detached { other(profile, name, picked) }.value
            try checkpoint()
            guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
            refreshAssistantDetails(force: true)
            return (true, saved(name))

        case "assistant_settings":
            guard AssistantProfile.isUsableExtraName(profile) else { return (false, nil) }
            try checkpoint()
            let open = env.assistants.openSettings
            do {
                try await Task.detached { try open(profile) }.value
                return (true, L("Its settings open in a new browser tab.", "Le sue impostazioni si aprono in una nuova scheda del browser."))
            } catch { return (false, "\(error)") }

        default:
            return (false, L("Unknown action.", "Azione sconosciuta."))
        }
    }
}

extension MenuHost {
    nonisolated static func busyText(_ lang: String) -> String {
        lang == "it" ? "Briglia sta rispondendo a un messaggio. Riprova quando ha finito."
                     : "Briglia is busy with a message right now. Try again when it has answered."
    }
}
