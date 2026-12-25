import BrigliaLink
import Foundation

extension Stage4Harness {
    func menuCharacterSection() async {
        typealias Registry = AssistantRegistry
        let token = S4FakeBotAPI.token(8107)
        var main = Registry.newRecord(name: "default", displayName: "Tofu",
                                      generation: "00000000-0000-4000-8000-000000000001")
        main.character = "mango"
        var work = Registry.newRecord(name: "work", displayName: "Studio",
                                      generation: "00000000-0000-4000-8000-000000000002")
        work.character = "ginger"
        var doc = Registry.Document(version: 1, records: [main, work], directory: .init())
        func card(_ row: Registry.Record) -> AssistantControl.Card {
            .init(profile: row.name, name: row.displayName, state: row.state, running: false, autostart: false,
                  botUsername: nil, hasBot: false, model: nil, isDefault: row.name == "default")
        }
        let original = [card(work), card(main)]
        var cards = original
        var enabled = false, readable = true, restore = false, admit = true
        var reads = 0, admissions = 0, releases = 0, validations = 0
        var attempts: [AssistantControl.CreateRequest] = []
        var race = false, failValidation = false
        var env = MenuEnvironment()
        env.language = "en"
        env.assistants.enabled = { enabled }
        env.assistants.cards = { _ in cards }
        env.assistants.defaultName = { main.displayName }
        env.assistants.defaultBotUsername = { nil }
        env.assistants.readDetails = { _ in (nil, nil) }
        env.assistants.readRoster = {
            reads += 1
            guard readable else { throw Registry.RegistryError("private-directory-detail") }
            return try MachineDirectory.roster(doc)
        }
        env.assistants.existingProfiles = { ["default", "work"] }
        env.assistants.ownerChatId = { "424242" }
        env.assistants.restoreGateUp = { restore }
        env.assistants.admit = {
            if admit { admissions += 1 }
            return admit
        }
        env.assistants.release = { releases += 1 }
        env.assistants.botInfo = { value in
            validations += 1
            if failValidation { throw AssistantControl.ControlError("failed for \(value)") }
            return ManagedBotAPI.BotInfo(id: 8107, username: "test_bot", firstName: "Test", canManageBots: false)
        }
        env.assistants.create = { request, validate in
            attempts.append(request)
            // Race between the menu read and the provisioning check. Use the
            // real availability rule on the new in-memory registry snapshot.
            if race { doc.records[1].character = "verdi" }
            _ = try MachineDirectory.available(request.character, in: doc)
            if let value = request.botToken { _ = try await validate(value) }
        }
        var saved: [[String]] = []
        env.snapshot = { MenuSnapshot() }
        env.assistants.renameSelf = { name, character in
            saved.append(["default", name, character?.rawValue ?? "-"])
            return name
        }
        env.assistants.renameOther = { profile, name, character in
            saved.append([profile, name, character?.rawValue ?? "-"])
            return ["ok": true]
        }
        let menu = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
        // Exercise the page's actual section and dispatcher without loading
        // unrelated settings or starting the rest of the menu.
        let picked: [String: Any] = ["name": "Notes", "character": "verdi", "token": token]
        @MainActor func add(_ body: [String: Any]) async -> (Bool, String?)? {
            try? await menu.performAssistantAction("assistant_add", body, checkpoint: {})
        }
        func clean(_ response: [String: Any]?) -> Bool {
            guard let response, let data = try? JSONSerialization.data(withJSONObject: response) else { return false }
            let text = String(decoding: data, as: UTF8.self)
            return ![token, main.generation, work.generation, "private-directory-detail"].contains { text.contains($0) }
        }
        @MainActor func refused(_ label: String, _ body: [String: Any]) async {
            let count = attempts.count, probes = validations
            let result = await add(body)
            check(label, result?.0 == false && clean(["message": result?.1 ?? ""]) && attempts.count == count
                  && validations == probes && admissions == releases)
        }

        await refused("MC1 hidden menu refuses Add", picked)
        check("MC2 hidden section never reads the directory", menu.assistantsStatus() == nil && reads == 0)
        enabled = true
        menu.validity.authCheck = { _ in throw MenuValidity.Voided.revoked }
        let revoked = await menu.handle(["action": "assistant_add", "name": "Notes", "character": "verdi"])
        check("MC3 unauthorized request never reaches the directory or admission", revoked == nil && reads == 0 && admissions == 0)
        menu.validity.authCheck = { _ in }
        restore = true
        await refused("MC4 restore gate", picked)
        restore = false
        admit = false
        await refused("MC5 operation admission", picked)
        admit = true
        let block = menu.assistantsStatus()
        let free = ["bree", "tofu", "domino", "rigatoni", "hugo", "verdi"]
        let basis = block?["character_basis"] as? String ?? ""
        check("MC6 renamed main uses Mango, the name Tofu reserves no character, cards can be reordered",
              block?["free_characters"] as? [String] == free && !basis.isEmpty && clean(block))
        check("MC7 only public menu fields", Set(block?.keys.map { $0 } ?? []) ==
              Set(["cards", "max", "templates", "gate", "owner_paired", "free_characters", "character_basis"]))
        cards[0].profile = "other"
        check("MC8 same name with a different id hides choices", menu.assistantsStatus()?["free_characters"] == nil)
        await refused("MC9 mismatched membership", picked)
        cards = original
        cards[1].name = "Former"
        await refused("MC10 mismatched main spelling", picked)
        cards = [card(main)]
        await refused("MC11 missing card", picked)
        cards = [card(main), card(main)]
        await refused("MC12 duplicate cards", picked)
        cards = []
        await refused("MC12a missing cards cannot represent multiple members", picked)
        cards = original
        cards[0].state = "removing"
        await refused("MC12b transitional card", picked)
        cards = original
        readable = false
        let unavailable = menu.assistantsStatus()
        check("MC13 unavailable reads publish neither a guess nor diagnostics",
              unavailable?["free_characters"] == nil && unavailable?["character_basis"] == nil && clean(unavailable))
        await refused("MC14 unavailable choice", picked)
        let beforeLegacy = reads
        let legacy = await add(["name": "Verdi"])
        check("MC15 omission still auto-assigns without a roster or a bot", legacy?.0 == true && reads == beforeLegacy
              && attempts.count == 1 && attempts.last?.character == nil && attempts.last?.copyKeys == true
              && attempts.last?.botToken == nil && attempts.last?.chatId == nil && validations == 0)
        readable = true
        let invalid: [Any] = [NSNull(), false, 1, ["verdi"], ["id": "verdi"], "", " ", "Verdi", "verdi\n",
                              " verdi", "verdi ", "unknown", "ginger", "mango"]
        for (index, field) in invalid.enumerated() {
            var body = picked
            body["character"] = field
            await refused("MC16.\(index) invalid or occupied choice stops before creation and token validation", body)
        }
        var stale = picked
        stale["character_basis"] = basis
        var brokenBasis = picked
        brokenBasis["character_basis"] = NSNull()
        await refused("MC16a malformed comparison cannot disable the freshness check", brokenBasis)
        doc.records[1].generation = "00000000-0000-4000-8000-000000000003"
        await refused("MC17 same names and slugs, replaced member invalidates the displayed choices", stale)
        doc.records[1] = work
        doc.records[1].character = "verdi"
        await refused("MC18 fresh check refuses a newly occupied character even without a basis", picked)
        doc.records[1] = work
        var duplicate = picked
        duplicate["name"] = "TOFU"
        await refused("MC19 conflicting display name", duplicate)
        var malformed = picked
        malformed["token"] = "nope"
        await refused("MC20 existing bot format check", malformed)
        do {
            _ = try await menu.performAssistantAction("assistant_add", picked, checkpoint: { throw MenuValidity.Voided.revoked })
            check("MC20a revocation must propagate", false)
        } catch {
            check("MC20a revoked before creation releases admission", error as? MenuValidity.Voided == .revoked
                  && admissions == releases && attempts.count == 1 && validations == 0)
        }
        race = true
        let raced = await add(stale)
        check("MC21 lost race is one failed attempt with the requested character, no validation or fallback",
              raced?.0 == false && clean(["message": raced?.1 ?? ""]) && attempts.count == 2
              && attempts.last?.character == .verdi && validations == 0 && admissions == releases)
        race = false
        doc.records[1] = work
        failValidation = true
        let failed = await add(picked)
        check("MC22 token validation failure is scrubbed", failed?.0 == false && clean(["message": failed?.1 ?? ""])
              && attempts.count == 3 && validations == 1 && admissions == releases)
        failValidation = false
        let edited = await add(["name": "My Office", "profile": "office", "character": "bree",
                                "character_basis": basis, "token": token, "template": "work", "copy_keys": false])
        let request = attempts.last
        check("MC23 explicit character with edited name, id, template, opt-out and paired bot",
              edited?.0 == true && clean(["message": edited?.1 ?? ""]) && attempts.count == 4 && validations == 2
              && request?.character == .bree && request?.displayName == "My Office" && request?.profile == "office"
              && request?.template == "work" && request?.inheritance == .disabled
              && request?.chatId == "424242" && request?.botToken == token)
        // An existing assistant's name and character.
        cards = original
        @MainActor func rename(_ body: [String: Any]) async -> Bool {
            let result = try? await menu.performAssistantAction("assistant_rename", body, checkpoint: {})
            return result?.0 == true
        }
        let both = await rename(["profile": "work", "name": "Office", "character": "verdi"])
        let nameOnly = await rename(["profile": "work", "name": "Office"])
        let own = await rename(["profile": "default", "name": "Tofu", "character": "tofu"])
        let used = await rename(["profile": "work", "name": "Office", "character": "mango"])
        let unknown = await rename(["profile": "work", "name": "Office", "character": "Verdi"])
        check("MC25 the edit row changes name and character together, never to a character another assistant has",
              both && nameOnly && own && !used && !unknown && admissions == releases
              && saved == [["work", "Office", "verdi"], ["work", "Office", "-"], ["default", "Tofu", "tofu"]], "\(saved)")
        cards = []
        doc.records = [main]
        doc.records[0].displayName = "Changed"
        await refused("MC23a solo name disagrees with main", picked)
        doc.records[0] = main
        let solo = await add(["name": "Health", "template": "health", "character": "hugo"])
        check("MC24 known solo identity, tokenless choice keeps derived id and inheritance",
              solo?.0 == true && attempts.count == 5 && attempts.last?.character == .hugo
              && attempts.last?.profile == "health" && attempts.last?.template == "health" && attempts.last?.copyKeys == true
              && attempts.last?.botToken == nil && attempts.last?.chatId == nil && validations == 2 && admissions == releases)
        let alone = await rename(["profile": "default", "name": "Tofu", "character": "hugo"])
        check("MC26 the only assistant can change its character too", alone && saved.last == ["default", "Tofu", "hugo"])
        // A refusal that also goes to a chat has both languages; the page
        // shows the reader's.
        func refusal(_ language: String) async -> String {
            _ = await menu.handle(["action": "lang", "lang": language])
            return await menu.handle(["action": "assistant_rename", "profile": "work", "name": " "])?["message"] as? String ?? ""
        }
        let english = await refusal("en"), italian = await refusal("it")
        let stopped = AssistantControl.DeleteRefusal.notStopped("It is busy. / È occupato."), name = AssistantName.takenMessage("A. / B")
        check("MC27 a refusal on the page is in the page's language only; one that can't be split stays whole",
              english == "The name can't be empty." && italian == "Il nome non può essere vuoto."
              && stopped.text("en").hasSuffix("Nothing was deleted. It is busy.") && stopped.text("it").hasSuffix("Non è stato eliminato nulla. È occupato.")
              && MenuEnvironment.oneLanguage(name, "it") == name, "\(english) \(italian)")
        await menu.assistantDetailsTask?.value
        await menu.shutdown()
    }

    /// What a card says of an assistant on its way on or off.
    func menuPowerSection() async {
        var row = AssistantControl.Card(profile: "work", name: "Work", state: "active", running: false, autostart: false,
                                        botUsername: nil, hasBot: false, model: nil, isDefault: false)
        let slow = DispatchSemaphore(value: 0), stopping = S4Flag(), appOff = S4Flag(), broken = S4Flag()
        var env = MenuEnvironment()
        env.language = "en"
        env.assistants.enabled = { true }
        env.assistants.cards = { _ in [row] }
        env.assistants.readDetails = { _ in (nil, nil) }
        env.assistants.readRoster = { throw AssistantRegistry.RegistryError("not needed") }
        env.assistants.ownerChatId = { nil }
        env.assistants.start = { _, language in
            if broken.value { throw AssistantControl.ControlError("It can't be started.") }
            return appOff.value ? AssistantControl.startsWithApp(language) : AssistantControl.starting(language) + " A note."
        }
        env.assistants.stop = { _, _ in
            stopping.set(true)
            slow.wait()
            throw AssistantControl.ControlError("It is busy.")
        }
        let menu = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
        var clock = Date()
        menu.now = { clock }
        @MainActor func act(_ action: String) async -> (Bool, String?)? {
            try? await menu.performAssistantAction(action, ["profile": "work"], checkpoint: {})
        }
        @MainActor func shown() -> String {
            let card = (menu.assistantsStatus()?["cards"] as? [[String: Any]])?.first ?? [:]
            return ["starting", "stopping", "failed", "older"].filter { card[$0] as? Bool == true }.joined(separator: ",")
        }
        let started = await act("assistant_start")
        row.autostart = true
        let onItsWay = shown()
        row.failed = true
        let gaveUp = shown()
        row.failed = false
        clock += 61
        let late = shown()
        check("PW1 a card says it is starting until it is on, didn't start or a minute has passed; the message has only what is left to say",
              started?.0 == true && started?.1 == "A note." && onItsWay == "starting" && gaveUp == "failed" && late == "", "\(onItsWay) \(gaveUp) \(late)")
        appOff.set(true)
        let waits = await act("assistant_start")
        let waiting = shown()
        broken.set(true)
        let refusedStart = await act("assistant_start")
        broken.set(false)
        check("PW2 it isn't starting if that waits for the Mac app or couldn't be done",
              waits?.1 == AssistantControl.startsWithApp("en") && waiting == "" && refusedStart?.0 == false && shown() == "")

        appOff.set(false)
        _ = await act("assistant_start")
        row.running = true
        let on = shown()
        let turningOff = Task { @MainActor in await act("assistant_stop") }
        for _ in 0..<500 where !stopping.value { try? await Task.sleep(nanoseconds: 10_000_000) }
        let during = shown()
        slow.signal()
        let refused = await turningOff.value
        check("PW3 a card says it is being turned off for as long as that takes, and is on again if it fails",
              on == "" && during == "stopping" && refused?.0 == false && shown() == "", "\(on) \(during)")
        await menu.assistantDetailsTask?.value
        await menu.shutdown()
        olderCheck()
        await menuCreateStartsSection(env)
    }

    /// Create turns the new assistant on, unless Briglia itself is off.
    private func menuCreateStartsSection(_ base: MenuEnvironment) async {
        @MainActor func create(running: Bool, offInApp: Bool = false, others: [String] = [], voided: MenuValidity.Voided? = nil,
                               start: @escaping @Sendable (String) throws -> String) async -> (ok: Bool, message: String, card: [String: Any], asked: [String]) {
            var rows: [AssistantControl.Card] = []
            let asked = S4Names(), created = S4Flag()
            var env = base
            if running { env.live = MenuLive(mode: "terminal", stop: {}) }
            env.assistants.cards = { _ in rows }
            env.assistants.existingProfiles = { ["default"] }
            env.assistants.offInApp = { offInApp }
            env.assistants.stayingOn = { _ in others }
            env.assistants.create = { request, _ in
                rows = [AssistantControl.Card(profile: request.profile, name: request.displayName, state: "active", running: false,
                                              autostart: true, botUsername: nil, hasBot: false, model: nil, isDefault: false)]
                created.set(true)
            }
            env.assistants.start = { profile, language in
                asked.add(profile)
                return try start(language)
            }
            let menu = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
            let result = try? await menu.performAssistantAction("assistant_add", ["name": "Work"], checkpoint: {
                if let voided, created.value { throw voided }
            })
            let card = (menu.assistantsStatus()?["cards"] as? [[String: Any]])?.first ?? [:]
            await menu.assistantDetailsTask?.value
            await menu.shutdown()
            return (result?.0 == true, result?.1 ?? "", card, asked.all)
        }
        let on = await create(running: true) { AssistantControl.starting($0) + " A note." }
        check("PW5 a new assistant is turned on at once, and its card says so",
              on.ok && on.asked == ["work"] && on.card["starting"] as? Bool == true && on.message.hasSuffix(" A note."), on.message)
        let failed = await create(running: true) { _ in throw AssistantControl.ControlError("The reason. / Il motivo.") }
        check("PW6 if that fails it stays, with the reason, and can be turned on",
              failed.ok && failed.asked == ["work"] && failed.card["profile"] as? String == "work" && failed.card["starting"] == nil
              && failed.message.contains("The reason.") && !failed.message.contains("Il motivo"), failed.message)
        let off = await create(running: false) { AssistantControl.starting($0) }
        check("PW7 while Briglia is off the new assistant stays off too: nothing is started",
              off.ok && off.asked.isEmpty && off.card["profile"] as? String == "work" && off.card["starting"] == nil, off.message)
        let app = await create(running: false, offInApp: true) { AssistantControl.startsWithApp($0) }
        check("PW8 if it is off in the Mac app, the new one waits for the app",
              app.ok && app.asked == ["work"] && app.card["starting"] == nil
              && app.message.contains(AssistantControl.startsWithApp("en")), app.message)
        let beside = await create(running: false, others: ["Home"]) { AssistantControl.starting($0) }
        check("PW10 if only the first one is off and others are on, the new one is turned on too",
              beside.ok && beside.asked == ["work"] && beside.card["starting"] as? Bool == true, beside.message)
        let stopped = await create(running: true, voided: .revoked) { AssistantControl.starting($0) }
        let second = await create(running: true, voided: .superseded) { AssistantControl.starting($0) }
        check("PW9 Stop during Create leaves the new one off; a second Create, which is refused, doesn't",
              stopped.asked.isEmpty && stopped.card["profile"] as? String == "work" && stopped.card["starting"] == nil
              && second.ok && second.asked == ["work"], "\(stopped.asked) \(second.asked)")
    }

    private func olderCheck() {
        let paths = AssistantRegistry.Paths(root: scratch("older"))
        let work = AssistantRegistry.newRecord(name: "older", displayName: "Older")
        _ = try? AssistantRegistry.withLock(paths) { doc in
            doc = AssistantRegistry.Document(version: 1, records: [AssistantRegistry.newRecord(name: "default", displayName: "Bree"), work])
        }
        let folder = MemberLeases.extraDirectory(work.name, generation: work.generation)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        guard let lease = try? MemberLease.create(in: folder, role: "assistant", sessionKind: "daemon", profile: work.name) else {
            return check("PW4 lease", false)
        }
        defer { lease.release() }
        func card() -> AssistantControl.Card? { AssistantControl.cards(registryPaths: paths).first { $0.profile == work.name } }
        let current = card()
        try? lease.update { $0.releaseSequence = ReleaseSequence.compiled - 1 }
        let left = card()
        check("PW4 an assistant that didn't change to the installed version with an update is known by its card",
              current?.running == true && current?.older == false && left?.running == true && left?.older == true)
    }
}
