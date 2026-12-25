import BrigliaLink
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension Stage4Harness {
    func botCharacterSection() async {
        do {
            // Both the uninitialized solo case and first add need a clean home.
            if only == nil { try Stage4Selftest.reexecIsolated(only: "bot-character") }
            else { try await botCharacterChecks() }
        } catch {
            check("Bot character checks completed", false, String(describing: type(of: error)))
        }
    }

    private func botCharacterChecks() async throws {
        typealias MB = ManagedBots
        let paths = AssistantRegistry.Paths.live
        let fm = FileManager.default
        guard [paths.root, paths.machine, StoragePaths.configRoot, StoragePaths.dataRoot,
               AssistantProfile.extraConfigRoot("work"), AssistantProfile.extraDataRoot("work"),
               LandingZone.defaultExtraHome("work")].allSatisfy({ $0.path.contains(Stage4Selftest.rootPrefix) }),
              !AssistantRegistry.exists(), !fm.fileExists(atPath: paths.firstAssistant.path),
              TelegramBotService.transportOverrideForTesting != nil, AssistantControl.startOverride != nil
        else { throw MachineDirectory.Failure.unavailable }

        let oldBytes = Data(#"{"createdAt":100,"managerBotId":12,"name":"Work","ownerId":34,"phase":"waiting","profileId":"work","requestId":1,"suggestedUsername":"work_bot"}"#.utf8)
        var sample = try MB.decoder().decode(MB.Pending.self, from: oldBytes)
        let encoded = try MB.encoder().encode(sample)
        check("Legacy pending decodes and re-encodes with the same keys and bytes",
              sample.character == nil && encoded == oldBytes)
        sample.character = "ginger"
        let chosen = try MB.encoder().encode(sample)
        let decoded = try MB.decoder().decode(MB.Pending.self, from: chosen)
        check("Explicit pending round trips one additional slug",
              decoded == sample && String(decoding: chosen, as: UTF8.self).contains(#""character":"ginger""#))

        for name in ["character: ginger", "retry now", "cancel  tomorrow", "🏠  Casa", "Cafe\u{301} --character tofu"] {
            guard case .create(let saved, nil) = MB.newAssistantArgument(name) else {
                check("Single-line name accepted", false)
                continue
            }
            check("Single-line name keeps its exact UTF-8 bytes", saved.utf8.elementsEqual(name.utf8))
        }
        check("Standalone commands retain both spellings",
              MB.newAssistantArgument("Retry") == .retry && MB.newAssistantArgument("riprova") == .retry &&
              MB.newAssistantArgument("cancel") == .cancel && MB.newAssistantArgument("Annulla") == .cancel &&
              MB.newAssistantArgument("") == .help)
        for choice in AssistantCharacter.allCases {
            check("Both labels accept the exact id \(choice.rawValue)",
                  MB.newAssistantArgument("Work\ncharacter: \(choice.rawValue)") == .create("Work", choice) &&
                  MB.newAssistantArgument("Work\npersonaggio: \(choice.rawValue)") == .create("Work", choice))
        }
        let boundaries = ["\ncharacter: ginger", "  \ncharacter: ginger", "Work\n", "Work\ncharacter: ginger\n",
                          "Work\ncharacter: ginger ", "Work\rcharacter: ginger", "Work\u{2028}character: ginger"]
        check("Parser rejects missing names, empty lines and malformed boundaries", boundaries.allSatisfy {
            if case .invalid = MB.newAssistantArgument($0) { return true }
            return false
        })

        let token = S4FakeBotAPI.token(api.managerId)
        try KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: token,
                                      KeychainHelper.telegramChatIdKey: String(Self.ownerId)])
        // Configure the channel directly to avoid racing the startup getMe.
        @MainActor func manager() async -> ConversationManager {
            let m = ConversationManager()
            m.pairedChatId = Int(Self.ownerId)
            await m.telegramService.configure(token: token)
            m.channels[.telegram] = m.telegramService
            m.isTelegramConfigured = true
            return m
        }
        var m = await manager()
        var serial = 100
        @MainActor func send(_ text: String) async {
            serial += 1
            await m._testProcessUpdate(Self.update(serial, ["text": text]))
        }
        let directory = MachineDirectory()
        let read = ConversationManager.managedBotRoster
        defer { ConversationManager.managedBotRoster = read; api.onMethod = nil }
        var reads = 0
        ConversationManager.managedBotRoster = { reads += 1; return try directory.status() }
        let command = "/newassistant Work\ncharacter: verdi"
        let warning = "Give each assistant its own area, such as work, health or personal matters. They have separate memories and can write to each other, but if two of them work on the same files, one can undo the other's changes."
        await m._testProcessUpdate(Self.update(1, from: 55, ["text": command]))
        await m._testProcessUpdate(Self.update(2, chat: 55, ["text": "/newassistant"]))
        await m._testProcessUpdate(Self.update(3, ["text": command, "chat": ["id": Self.ownerId, "type": "group"]]))
        await m._testProcessUpdate(Self.update(4, ["text": command, "from": ["id": Self.ownerId, "is_bot": true, "first_name": "Bot"]]))
        let capture = await m.handleTerminalCommand(command)
        check("Private owner Telegram gate precedes all roster reads and API calls",
              capture?.joined().contains("from Telegram") == true && reads == 0 && api.sent.isEmpty && MB.loadPending() == nil)

        await send("/newassistant")
        let unavailable = api.texts().last ?? ""
        await send(command)
        check("Uninitialized solo help and explicit refusal never prepare or guess a character",
              unavailable.contains(warning) && unavailable.contains("can't read the list of characters") && !unavailable.contains("Free characters") &&
              api.sent.allSatisfy { $0.method == "sendMessage" } && MB.loadPending() == nil &&
              !fm.fileExists(atPath: paths.firstAssistant.path) && !AssistantRegistry.exists())
        let beforeLegacy = reads
        let literal = "retry  🏠 character: ginger"
        await send("/newassistant \(literal)")
        guard let original = MB.loadPending() else { throw MachineDirectory.Failure.unavailable }
        let originalBytes = try Data(contentsOf: MB.pendingURL())
        check("Automatic invitation keeps option-like text and the warning without a roster",
              original.name.utf8.elementsEqual(literal.utf8) && original.character == nil && reads == beforeLegacy &&
              api.texts().last?.contains(warning) == true && !String(decoding: originalBytes, as: UTF8.self).contains(#""character":"#))

        let solo = try directory.prepare()
        let first = try Data(contentsOf: paths.firstAssistant)
        await send("/nuovoassistente")
        let help = api.texts().last ?? ""
        check("Pending help shows the ordered free ids, two-line example and exact warning without writing",
              help.contains("ginger, tofu, domino, rigatoni, hugo, mango, verdi") &&
              help.contains("/newassistant Health\ncharacter: ginger") && help.contains(warning) && help.contains("briglia menu") &&
              (try? Data(contentsOf: paths.firstAssistant)) == first && !AssistantRegistry.exists())
        #if os(Linux)
        check("Help without a screen names the Terminal command in both languages",
              // Telegram gets the text without the backticks.
              help.contains("use briglia profiles there") && help.contains("usa lì briglia profiles"))
        #endif

        let malformedCommands = [
            "/newassistant \ncharacter: ginger",
            "  /nuovoassistente@\(api.managerUsername)   \npersonaggio: ginger",
            "/newassistant\n\ncharacter: ginger",
            "/nuovoassistente Work\n",
            "/newassistant Work\ncharacter: ginger\n",
            "/nuovoassistente Work\npersonaggio: ginger ",
            "/newassistant\nWork\ncharacter: ginger\t",
            "/newassistant \r\ncharacter: ginger",
            "/nuovoassistente\r\nWork\npersonaggio: ginger",
            "/newassistant Work\r\ncharacter: ginger",
            "/nuovoassistente Work\npersonaggio: ginger\u{2028}"
        ]
        for (index, text) in malformedCommands.enumerated() {
            let count = api.sent.count
            let before = reads
            await m._testProcessUpdate(Self.update(10 + index, ["text": text]))
            let replies = api.sent.dropFirst(count)
            check("Malformed command \(index) fails before roster or bot lookup and keeps the invitation",
                  reads == before && replies.map(\.method) == ["sendMessage"] &&
                  replies.first?.body["reply_markup"] == nil && api.texts().last?.contains("✖") == true &&
                  (try? Data(contentsOf: MB.pendingURL())) == originalBytes)
        }

        let bad = ["Work\ncharacter:", "Work\ncharacter: unknown", "Work\ncharacter: Ginger", "Work\ncharacter: bree",
                   "Work\nCharacter: ginger", "Work\n character: ginger", "Work\ncharacter:  ginger",
                   "Work\ncharacter:ginger", "Work\npersonaggio: ginger extra", "Work\nother: ginger",
                   "Work\n\ncharacter: ginger", "Work\ncharacter: ginger\ncharacter: tofu", "Work\ncharacter: ginger\nextra",
                   "cancel", "annulla", "Retry", "RIPROVA", "confirm", "bReE", "Bad\tName", String(repeating: "w", count: 41)]
        for (index, input) in bad.enumerated() {
            let count = api.sent.count
            let argument = input.contains("\n") ? input : input + "\ncharacter: ginger"
            await send("/newassistant \(argument)")
            let replies = api.sent.dropFirst(count)
            check("Refusal \(index) preserves the invitation before any bot lookup",
                  replies.count == 1 && replies.first?.method == "sendMessage" && replies.first?.body["reply_markup"] == nil &&
                  api.texts().last?.contains("✖") == true && (try? Data(contentsOf: MB.pendingURL())) == originalBytes)
        }
        let prior = api.sent.count
        ConversationManager.managedBotRoster = { [api] in
            if api.sent.dropFirst(prior).contains(where: { $0.method == "getMe" }) {
                throw AssistantRegistry.RegistryError("private-roster-detail")
            }
            return solo
        }
        await send(command)
        check("Lost roster after capability check preserves the previous invitation",
              api.sent.dropFirst(prior).map(\.method) == ["getMe", "sendMessage"] &&
              api.sent.last?.body["reply_markup"] == nil && (try? Data(contentsOf: MB.pendingURL())) == originalBytes)
        ConversationManager.managedBotRoster = read
        api.canManage = false
        await send(command)
        check("Bot management permission still required", api.texts().last?.contains("Bot Management") == true &&
              (try? Data(contentsOf: MB.pendingURL())) == originalBytes)
        api.canManage = true
        await send("/nuovoassistente annulla")
        await send("/newassistant")
        check("Ordinary help after cancellation", MB.loadPending() == nil && api.texts().last?.contains(warning) == true &&
              api.texts().last?.contains("character: ginger") == true)

        await m._testProcessUpdate(Self.update(29, ["text": "  /nuovoassistente@\(api.managerUsername)   "]))
        check("An addressed command with only spaces still shows help",
              MB.loadPending() == nil && api.texts().last?.contains(warning) == true)
        await m._testProcessUpdate(Self.update(30, ["text": "  /NEWASSISTANT@\(api.managerUsername)   character: ginger  "]))
        let singleLine = MB.loadPending()
        check("Trimmed single-line option text remains a literal automatic name",
              singleLine?.name == "character: ginger" && singleLine?.character == nil)
        await m._testProcessUpdate(Self.update(31, ["text": "/nuovoassistente\n  Casa  Mia  "]))
        let legacy = MB.loadPending()
        check("A single LF still separates the command from a legacy name",
              legacy?.name == "Casa  Mia" && legacy?.character == nil)
        await m._testProcessUpdate(Self.update(32, ["text": "  /newassistant@\(api.managerUsername)\n  Work  \ncharacter: ginger"]))
        let explicit = MB.loadPending()
        check("An addressed command accepts a trimmed name and an exact second-line option",
              explicit?.name == "Work" && explicit?.character == "ginger" && explicit?.phase == .waiting)
        await m._testProcessUpdate(Self.update(33, ["text": "/newassistant   Retry  "]))
        check("Trimmed retry remains a subcommand", MB.loadPending() == explicit &&
              api.texts().last?.contains("Nothing to retry") == true)
        await m._testProcessUpdate(Self.update(34, ["text": "/nuovoassistente   Annulla  "]))
        check("Trimmed cancel clears the invitation", MB.loadPending() == nil &&
              api.texts().last?.contains("Cancelled") == true)

        await send("/nuovoassistente Work\npersonaggio: verdi")
        guard let p = MB.loadPending() else { throw MachineDirectory.Failure.unavailable }
        let markup = api.sent.last?.body["reply_markup"] as? [String: Any]
        let button = (markup?["inline_keyboard"] as? [[[String: Any]]])?.first?.first
        check("Explicit invitation keeps the original button and URL",
              p.character == "verdi" && p.name == "Work" && api.texts().last?.contains(warning) == true &&
              api.texts().last?.contains("character: verdi") == true && button?["text"] as? String == "➕ Create «Work»" &&
              button?["url"] as? String == "https://t.me/newbot/\(api.managerUsername)/\(p.suggestedUsername)?name=Work")
        await send("/newassistant")
        check("Both pending status surfaces show the selection", api.texts().last?.contains("character: verdi") == true &&
              m.managedBotStatusLine()?.contains("character: verdi") == true)
        let bot: Int64 = 8211
        api.tokens[bot] = S4FakeBotAPI.token(bot)
        await m._testProcessUpdate(Self.created(200, bot: bot, username: "ginger_bot", from: 55))
        check("Foreign creation cannot bind the choice", MB.loadPending() == p)
        await m._testProcessUpdate(Self.created(201, bot: bot, username: "ginger_bot"))
        let yes = MB.confirmData(yes: true, requestId: p.requestId, botId: bot)
        await m._testProcessUpdate(Self.callback(202, data: yes, from: 55))
        await m._testProcessUpdate(Self.callback(203, data: yes + "\ncharacter: ginger"))
        check("Edited bot name and unauthorized or malformed callbacks leave the choice pending",
              MB.loadPending()?.phase == .confirm && MB.loadPending()?.character == "verdi" && registry() == nil)
        api.tokenFailures = 3
        await m._testProcessUpdate(Self.callback(204, data: yes))
        await m.managedBotCreationTask?.value
        check("Failed token fetch keeps the confirmed choice for retry",
              MB.loadPending()?.phase == .claimed && MB.loadPending()?.failed == true &&
              MB.loadPending()?.character == "verdi" && registry() == nil)
        m = await manager()
        await send("/nuovoassistente riprova")
        await m.managedBotCreationTask?.value
        guard let work = registry()?.record("work") else { throw MachineDirectory.Failure.unavailable }
        check("Restart and retry commit the exact character with the reserved bot and owner-only access",
              work.state == "active" && work.character == "verdi" && work.bot.current == AssistantRegistry.digest(.bot, S4FakeBotAPI.token(bot)) &&
              MB.loadKnown().bots[String(bot)]?.generation == work.generation && MB.loadPending() == nil &&
              api.accessCalls.count == 1 && api.accessCalls.first?.1 == true && startedProfiles == ["work"])
        await send("/newassistant")
        check("Help removes assigned characters", api.texts().last?.contains("ginger, tofu, domino, rigatoni, hugo, mango.") == true &&
              api.texts().last?.contains("verdi") == false)

        await m._testProcessUpdate(Self.update(205, [
            "text": "/newassistant Health",
            "from": ["id": Self.ownerId, "is_bot": false, "first_name": "Owner\ncharacter: tofu"]
        ]))
        guard let automatic = MB.loadPending() else { throw MachineDirectory.Failure.unavailable }
        api.tokens[8212] = S4FakeBotAPI.token(8212)
        let event: [String: Any] = ["id": 8212, "is_bot": true, "first_name": "Bot\ncharacter: tofu",
                                    "username": automatic.suggestedUsername]
        await m._testProcessUpdate(Self.update(206, ["managed_bot_created": ["bot": event],
                                                    "text": "/newassistant Other\ncharacter: tofu"]))
        await m.managedBotCreationTask?.value
        check("Direct claim uses automatic assignment even with options in user and bot metadata or event text",
              automatic.character == nil && registry()?.record("health")?.character == "ginger" && MB.loadPending() == nil)

        try await botCharacterConflicts(m)
        let sent = api.sent.map { String(describing: $0.body) }.joined()
        let sensitive = ["AAsynthetic", "private-roster-detail", "Bad Request:", paths.root.path, solo.members[0].generation,
                         work.generation, work.bot.current ?? "missing-digest"]
        check("Replies and keyboards disclose no secrets, directory identities or raw failures",
              !sensitive.contains(where: { sent.contains($0) }))
    }

    private func botCharacterConflicts(_ m: ConversationManager) async throws {
        let directory = MachineDirectory()
        let before = startedProfiles
        let access = api.accessCalls.count
        @MainActor func invite(_ id: Int) async throws -> ManagedBots.Pending {
            await m._testProcessUpdate(Self.update(id, ["text": "/newassistant Probe\ncharacter: domino"]))
            guard let p = ManagedBots.loadPending(), p.phase == .waiting, p.character == "domino" else {
                throw MachineDirectory.Failure.unavailable
            }
            return p
        }
        @MainActor func unchanged(_ snapshot: AssistantRegistry.Document?, since count: Int) -> Bool {
            let pending = ManagedBots.loadPending()
            return pending?.failed == true && pending?.character == "domino" && pending?.phase == .claimed &&
                registry() == snapshot && startedProfiles == before && api.accessCalls.count == access &&
                !api.sent.dropFirst(count).contains { $0.method == "getManagedBotToken" }
        }
        let bot: Int64 = 8213
        api.tokens[bot] = S4FakeBotAPI.token(bot)
        let stale = try await invite(301)
        let roster = try directory.status()
        try directory.edit(roster.members[0], revision: roster.revision, character: .domino)
        let occupied = registry()
        let calls = api.sent.count
        await m._testProcessUpdate(Self.created(302, bot: bot, username: stale.suggestedUsername))
        await m.managedBotCreationTask?.value
        check("Taken after invitation stops before token lookup without changing any assistant", unchanged(occupied, since: calls))
        await m._testProcessUpdate(Self.update(303, ["text": "/newassistant retry"]))
        await m.managedBotCreationTask?.value
        check("Retry cannot substitute another free character", unchanged(occupied, since: calls))
        await m._testProcessUpdate(Self.update(304, ["text": "/newassistant cancel"]))
        let current = try directory.status()
        try directory.edit(current.members[0], revision: current.revision, character: .bree)

        let reserved = try await invite(305)
        let snapshot = registry()
        let reservation = try AssistantRegistry.begin(profile: "work", kind: .bot, rawValue: S4FakeBotAPI.token(bot))
        let held = registry()
        let count = api.sent.count
        await m._testProcessUpdate(Self.created(306, bot: bot, username: reserved.suggestedUsername))
        await m.managedBotCreationTask?.value
        check("Another assistant's pending bot reservation blocks token lookup", unchanged(held, since: count))
        reservation.abort()
        await m._testProcessUpdate(Self.update(307, ["text": "/newassistant cancel"]))

        // Simulate an interrupted request meeting an existing profile and
        // bot whose character differs. It must not be reconfigured or started.
        var interrupted = try await invite(308)
        interrupted.phase = .claimed
        interrupted.profileId = "work"
        interrupted.botId = 8211
        try ManagedBots.savePending(interrupted)
        let known = ManagedBots.loadKnown()
        m.startManagedBotCreationIfPossible()
        await m.managedBotCreationTask?.value
        check("Restart cannot repurpose an existing assistant", unchanged(snapshot, since: count) &&
              ManagedBots.loadKnown() == known)
        await m._testProcessUpdate(Self.update(309, ["text": "/newassistant cancel"]))

        // Change the real isolated registry after preflight. The locked add
        // must reject this request even though other characters are available.
        let last = try await invite(310)
        let won = S4Flag()
        api.onMethod = { method in
            guard method == "getManagedBotToken" else { return }
            do {
                let directory = MachineDirectory()
                let current = try directory.status()
                try directory.edit(current.members[0], revision: current.revision, character: .domino)
                won.set(true)
            } catch { won.set(false) }
        }
        await m._testProcessUpdate(Self.created(311, bot: bot, username: last.suggestedUsername))
        await m.managedBotCreationTask?.value
        api.onMethod = nil
        let after = registry()
        check("Locked provisioning loses the race without substitution, deletion, or bot changes",
              won.value && after?.record("default")?.character == "domino" && after?.record("probe") == nil &&
              after?.record("work") == snapshot?.record("work") && after?.record("health") == snapshot?.record("health") &&
              ManagedBots.loadPending()?.failed == true && ManagedBots.loadPending()?.character == "domino" &&
              ManagedBots.loadKnown() == known && api.accessCalls.count == access && startedProfiles == before &&
              !FileManager.default.fileExists(atPath: AssistantProfile.extraConfigRoot("probe").path))
    }
}
