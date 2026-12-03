import Foundation

extension MidturnHarness {
    // MARK: equivalence with a full start (§1.3)

    func smEquivalenceSection() async throws {
        let points = SMLog()
        ConversationManager.startPointForTesting = { points.add($0) }
        let full = await smManager(provider: true)
        ConversationManager.startPointForTesting = { points.add($0) }
        await full.startPolling()
        full.stopPolling()
        let fullStart = points.items
        let setup = await smManager(provider: false)
        points.clear()
        ConversationManager.startPointForTesting = { points.add($0) }
        await setup.startPolling()
        let setupStart = points.items
        try configureProvider()
        points.clear()
        let entered = await setup.enterFullMode()
        let switchPoints = points.items
        let expected = ["archiveBlock", "email", "upgradePreset", "attachments", "midTurnQueue",
                        "ambientTriggers", "jobReconcile", "wake", "resume"]
        check("SX10 a full start reaches every start point setup mode skips, in boot order",
              fullStart == expected, "\(fullStart)")
        check("SX11 a setup start reaches none of them", setupStart.isEmpty, "\(setupStart)")
        check("SX12 setup start + enterFullMode() reaches the same set, in the same order, as a full start",
              entered && switchPoints == fullStart && setup.runMode == .full, "\(switchPoints)")
        points.clear()
        let second = await setup.enterFullMode()
        check("SX13 enterFullMode() a second time does nothing", !second && points.items.isEmpty && setup.runMode == .full)
        check("SX14 the credentials were refreshed for the new settings before resumed work",
              setup.serviceConfigStamp == ConversationManager.serviceCredentialDigest(KeychainHelper.loadSnapshot()))
        setup.stopPolling()
        ConversationManager.startPointForTesting = nil
    }

    // MARK: the triggers (§1.3)

    func smTriggersSection() async throws {
        let api = TGFakeBotAPI()
        let manager = await smManager(provider: false, api: api)
        await manager.startPolling()
        let (change, _) = await SettingsCapture.prepare(origin: "selftest", label: "AI provider") {
            for (key, value) in self.smProviderSettings() { try? KeychainHelper.save(key: key, value: value) }
            return ["ok": true]
        }
        let result: SettingsCommitResult? = await { () async -> SettingsCommitResult? in
            guard let change else { return nil }
            return await manager.settingsWriter.commit(change)
        }()
        // At once (the writer's release schedules it), not at a later look
        // of the poll loop (two looks are about a second apart).
        let switched = await waitUntil(timeout: 0.8) { manager.runMode == .full }
        check("SX15 a settings commit (the writer, like menu, setup-api and the phone) switches to full mode in process, at once",
              result?.state == .applied && switched, "\(String(describing: result?.state)) \(manager.runMode)")
        api.clear(); server.clear()
        server.script([Self.chatText("the first real answer")])
        await smTelegramText(manager, 6501, "the first real question")
        _ = await manager._testAwaitIdle(timeout: 20)
        _ = await waitUntil(timeout: 5) { api.sent.contains("the first real answer") }
        check("SX16 the next message reaches the provider and is answered",
              server.completeRequests.count == 1 && api.sent.contains("the first real answer"), "\(api.sent)")
        manager.stopPolling()

        // A hand edit (no writer): two looks of the poll loop.
        let edited = await smManager(provider: false)
        await edited.startPolling()
        try configureProvider()
        let early = edited.runMode
        let later = await waitUntil(timeout: 8) { edited.runMode == .full }
        check("SX17 a hand edit is picked up by the poll loop's looks (not at once), then full mode",
              early == .setup && later)
        edited.stopPolling()
    }

    func smProviderSettings() -> [String: String] {
        [KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue,
         KeychainHelper.openAICompatibleBaseURLKey: "http://127.0.0.1:\(server.port)/v1",
         KeychainHelper.openAICompatibleApiKeyKey: apiKey,
         KeychainHelper.openAICompatibleModelKey: "glm-5.3"]
    }

    // MARK: admission (§1.3): never under the token, a restore gate, a stall, an exit, an update

    func smAdmissionSection() async throws {
        // Each blocker on its own: the switch is refused (and every look
        // with it) while it holds; once it goes the next look switches.
        let blockers: [(String, (ConversationManager) async -> (() async -> Void))] = [
            ("SX18 an admitted /restart or /upgrade (exit pending)", { m in
                m.archiveExitPending = true
                return { m.archiveExitPending = false } }),
            ("SX19 paused admission (an update)", { m in
                m.admissionPaused = true
                return { m.admissionPaused = false } }),
            ("SX20 the settings token held", { m in
                let token = await m.settingsWriter.gate.acquire()
                return { if let token { m.settingsWriter.gate.release(token) } } }),
            ("SX21 a Mind restore / wipe holding the restore gate", { m in
                m.isRestoringMind = true
                return { m.isRestoringMind = false } }),
            ("SX22 a storage stall", { m in
                m._svSetStalledConfirm(1)
                return { m._svSetStalledConfirm(nil) } }),
            ("SX23 an update barrier the upgrade monitor serves", { _ in
                let paths = UpgradeBarrier.Paths.live
                try? FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
                let record = UpgradeBarrier.Record(id: "sm-barrier", state: .open, targetVersion: "9.9.9", targetSequence: 999, openedAt: Date(),
                                                   coordinator: .init(lease: "none", pid: 1, processStartTime: "x"),
                                                   participants: [], committedBinarySHA256: nil, reason: nil)
                try? UpgradeBarrier.writeBarrier(record, paths)
                return { try? FileManager.default.removeItem(at: paths.barrier) } }),
        ]
        for (label, block) in blockers {
            let manager = await smManager(provider: false)
            await manager.startPolling()
            let release = await block(manager)
            try configureProvider()
            let direct = await manager.enterFullMode()
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            let held = !direct && manager.runMode == .setup
            await release()
            manager.kickSettingsApply()
            let after = await waitUntil(timeout: 8) { manager.runMode == .full }
            check("\(label): refused while it holds, then full mode", held && after, "direct \(direct) mode \(manager.runMode)")
            manager.stopPolling()
        }
    }

    // MARK: .starting (§1.3): a held switch with concurrent intake and lifecycle attempts

    func smStartingSection() async throws {
        let api = TGFakeBotAPI()
        let manager = await smManager(provider: false, api: api)
        await manager.startPolling()
        manager._testSeedHistory(manager._testMessages + [user("kept through the attempts")])
        let hold = SMFlag(true)
        ConversationManager.fullModeHoldForTesting = { step in
            guard step == "archive" else { return }
            while hold.on { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        defer { ConversationManager.fullModeHoldForTesting = nil; hold.on = false }
        try configureProvider()
        manager.scheduleFullModeEntry()
        let starting = await waitUntil(timeout: 5) { manager.runMode == .starting }
        check("SX24 the switch claims .starting and holds inside its archive step", starting)
        api.clear(); server.clear()
        let reply = SetupModeText.reply(phoneOn: false)
        let sentReply = Self.smTelegramText(reply)
        await smTelegramText(manager, 6601, "a message while starting")
        _ = await waitUntil(timeout: 5) { api.sent.contains(sentReply) }
        let app = await manager.sendFromApp(text: "an app message while starting", attachments: [])
        let phone = await manager.savePhoneCarrier(id: UUID().uuidString, text: "a phone message while starting")
        let appOK: Bool = { if case .accepted = app { return true }; return false }()
        check("SX25 Telegram, app and phone messages keep setup behaviour while .starting (fixed reply, no request)",
              api.sent.contains(sentReply) && appOK && phone == .saved(.message)
              && manager._testMessages.filter { $0.content == reply }.count == 3 && server.completeRequests.isEmpty)
        let restore = manager.beginMindRestore()
        if restore { manager.endMindRestore() }
        check("SX26 a Mind restore is refused while .starting", !restore)
        check("SX27 settings commits wait while .starting (admission refusal)", manager.admissionRefusal() == ConversationManager.startingRefusal)
        // Codex R1-1: the direct settings commands (terminal/app/phone and
        // Telegram) refuse too, writing nothing.
        let modelBefore = KeychainHelper.load(key: KeychainHelper.openAICompatibleModelKey)
        let terminalModel = (await manager.handleTerminalCommand("/model starting-terminal-model") ?? []).joined(separator: "\n")
        check("SX35 a terminal /model while .starting is refused and writes nothing",
              terminalModel.contains(ConversationManager.startingRefusal)
              && KeychainHelper.load(key: KeychainHelper.openAICompatibleModelKey) == modelBefore, terminalModel)
        api.clear()
        await smTelegramText(manager, 6602, "/model starting-telegram-model")
        let refusedOnTelegram = await waitUntil(timeout: 5) { api.sent.contains { $0.contains(ConversationManager.startingRefusal) } }
        check("SX36 a Telegram /model while .starting is refused and writes nothing",
              refusedOnTelegram && KeychainHelper.load(key: KeychainHelper.openAICompatibleModelKey) == modelBefore, "\(api.sent)")
        // Codex R2-1: commands outside the settings-token list, which write
        // directly, refuse too and change nothing.
        let dailyBefore = KeychainHelper.load(key: KeychainHelper.openRouterToolSpendLimitDailyUSDKey)
        let spend = (await manager.handleTerminalCommand("/spend daily 1") ?? []).joined(separator: "\n")
        check("SX38 /spend while .starting is refused and the limit is unchanged",
              spend.contains(ConversationManager.startingRefusal)
              && KeychainHelper.load(key: KeychainHelper.openRouterToolSpendLimitDailyUSDKey) == dailyBefore, spend)
        manager.pendingUserNameProposal = "Starting Name"
        let nameBefore = KeychainHelper.load(key: KeychainHelper.userNameKey)
        let setName = (await manager.handleTerminalCommand("/setname confirm") ?? []).joined(separator: "\n")
        check("SX39 /setname confirm while .starting is refused: the proposal stays pending, the name unchanged",
              setName.contains(ConversationManager.startingRefusal) && manager.pendingUserNameProposal == "Starting Name"
              && KeychainHelper.load(key: KeychainHelper.userNameKey) == nameBefore, setName)
        manager.pendingUserNameProposal = nil
        let keepBefore = KeepSummariesSetting.current()
        let keep = (await manager.handleTerminalCommand("/keepsummaries 7") ?? []).joined(separator: "\n")
        let status = (await manager.handleTerminalCommand("/status") ?? []).joined(separator: "\n")
        check("SX40 /keepsummaries while .starting is refused (setting unchanged); read-only /status still answers",
              keep.contains(ConversationManager.startingRefusal) && KeepSummariesSetting.current() == keepBefore
              && !status.contains(ConversationManager.startingRefusal) && !status.isEmpty, keep)
        let monitor = await manager.upgradeBusyReason(initiating: false)
        check("SX28 the upgrade monitor finds Briglia busy while .starting", monitor == "startup setup", monitor ?? "nil")
        let prune = (await manager.handleTerminalCommand("/prune") ?? []).joined(separator: "\n")
        check("SX29 /prune is refused while .starting", prune.contains(SetupModeText.pruneRefusal), prune)
        let restart = (await manager.handleTerminalCommand("/restart") ?? []).joined(separator: "\n")
        check("SX30 /restart is refused while .starting", restart.contains(ConversationManager.startingRefusal), restart)
        let instructions = (await manager.handleTerminalCommand("/deleteuserdata") ?? []).joined(separator: "\n")
        let token = instructions.components(separatedBy: "/deleteuserdata ").last?
            .trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespacesAndNewlines).first ?? ""
        let wipe = (await manager.handleTerminalCommand("/deleteuserdata \(token)") ?? []).joined(separator: "\n")
        check("SX31 /deleteuserdata is refused while .starting (nothing wiped)",
              wipe.contains(ConversationManager.startingRefusal)
              && manager._testMessages.contains { $0.content == "kept through the attempts" }, wipe)
        hold.on = false
        let full = await waitUntil(timeout: 10) { manager.runMode == .full }
        check("SX32 released, the switch ends in full mode", full)
        manager.stopPolling()
    }

    /// Codex R2-1, the other order: a command already past the entry check
    /// (counted in `browserSettingsCommandIngress`) keeps the switch from
    /// starting until it finished.
    func smCommandInProgressSection() async throws {
        let manager = await smManager(provider: false)
        await manager.startPolling()
        try configureProvider()
        manager.setupReadyLooks = Int.min / 2
        let admitted = manager.beginSwitchSensitive()
        let refusedWhileBusy = manager.fullModeAdmissionRefusal(stored: KeychainHelper.loadSnapshot())
        let entered = await manager.enterFullMode()
        if admitted { manager.endSwitchSensitive() }
        let afterwards = manager.fullModeAdmissionRefusal(stored: KeychainHelper.loadSnapshot())
        check("SX41 the switch does not start while admitted work is in progress, and may once it finished",
              admitted && refusedWhileBusy != nil && !entered && manager.runMode == .setup && afterwards == nil,
              "\(refusedWhileBusy ?? "nil") entered \(entered) mode \(manager.runMode.rawValue) after \(afterwards ?? "nil")")
        manager.stopPolling()
        smRemoveProvider()
    }

    // MARK: Codex R3: the inventory walked during a held switch

    /// Every durable thing a refused entry could touch: each file under this
    /// selftest's data and config roots (logs left out), the settings store
    /// and the preferences. Same process: `hashValue` is enough.
    func smDurableDigest() -> [String: String] {
        var out: [String: String] = [:]
        for root in [StoragePaths.dataRoot, StoragePaths.configRoot] {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for case let url as URL in walker {
                let path = url.path
                if path.contains("/logs/") || path.hasSuffix(".log") { continue }
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                let data = (try? Data(contentsOf: url)) ?? Data()
                out["file:" + path] = "\(data.count):\(data.hashValue)"
            }
        }
        for (key, value) in KeychainHelper.loadSnapshot() { out["setting:" + key] = "\(value.hashValue)" }
        for (key, value) in Prefs.store.dictionaryRepresentation() { out["pref:" + key] = String(describing: value) }
        return out
    }

    func smDigestChanges(_ before: [String: String], _ after: [String: String]) -> Set<String> {
        Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
    }

    /// Every entry of the inventory that can run in this harness, during a
    /// held switch: each is refused and writes nothing durable.
    func smSwitchTableSection() async throws {
        let api = TGFakeBotAPI()
        let manager = await smManager(provider: false, api: api)
        await manager.startPolling()
        manager.pendingUserNameProposal = "Table Name"
        try? Data("not json".utf8).write(to: ToolChargeLedger.ledgerURL)
        _ = ToolChargeLedger.snapshot()
        try? FileManager.default.removeItem(at: ToolChargeLedger.ledgerURL)
        let incidentOpen = { () -> Bool in
            guard case .readable(let list) = ToolChargeLedger.loadIncidents() else { return false }
            return list.contains { $0.kind == .ledgerUnreadable && $0.state == .open }
        }
        let openBefore = incidentOpen()
        let hold = SMFlag(true)
        ConversationManager.fullModeHoldForTesting = { step in
            guard step == "archive" else { return }
            while hold.on { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        defer { ConversationManager.fullModeHoldForTesting = nil; hold.on = false }
        try configureProvider()
        manager.scheduleFullModeEntry()
        _ = await waitUntil(timeout: 5) { manager.runMode == .starting }
        // What changes on its own while nothing is done (the poll loop):
        // reported, and never one of the files a row is about.
        let quiet0 = smDurableDigest()
        await smSettle(1.0)
        let noise = smDigestChanges(quiet0, smDurableDigest())
        // (Codex R4-3) a staged-change tombstone, written now (nothing can
        // flush it before the switch holds), and (R4-1) an accounting repair
        // owed: an unreadable-ledger incident opened in setup mode whose
        // ledger now reads (absent, no journal) — a spend snapshot closes it.
        try? Data(#"["table-stale-change"]"#.utf8).write(to: SettingsSupersede.tombstoneURL)
        // A staged "ai" change, so the staged apply reaches its flush (it
        // returns at once with nothing staged).
        _ = try? SettingsPendingStore.update { doc in
            doc.slots["ai"] = SettingsPendingStore.Slot(staged: SettingsPendingStore.Staged(
                ticket: "table-ticket", change: PreparedChange(origin: "table", label: "table", epoch: 0), stagedAt: Date()), active: nil)
        }
        let stagedSeeded = (try? SettingsPendingStore.read())?.slots["ai"]?.staged != nil
        let refusal = ConversationManager.startingRefusal
        let effort = TelegramCommandMenu.encode(.effort(context: "table", level: "high")) ?? "x"
        let rows: [(String, () async -> Bool)] = [
            ("Telegram /spend", { await self.smTelegramText(manager, 7101, "/spend daily 3"); return api.sent.contains { $0.contains(refusal) } }),
            ("Telegram leading space", { api.clear(); await self.smTelegramText(manager, 7102, " /spend daily 4"); return api.sent.contains { $0.contains(refusal) } }),
            ("Telegram leading newline", { api.clear(); await self.smTelegramText(manager, 7103, "\n/keepsummaries 9"); return api.sent.contains { $0.contains(refusal) } }),
            ("terminal leading tab", { (await manager.handleTerminalCommand("\t/setname confirm") ?? []).joined().contains(refusal) }),
            ("terminal settings command, leading space", { (await manager.handleTerminalCommand(" /effort low") ?? []).joined().contains(refusal) }),
            ("terminal /stop", { (await manager.handleTerminalCommand("/stop") ?? []).joined().contains(refusal) }),
            ("app stop button", { await manager.stopFromApp() == refusal }),
            ("Telegram button", {
                api.clear()
                let q: [String: Any] = ["id": "cb7104", "from": ["id": Self.tgChatId, "is_bot": false, "first_name": "Owner"], "data": effort,
                                        "message": ["message_id": 7104, "date": 1_790_000_000, "chat": ["id": Self.tgChatId, "type": "private"]]]
                let update = try! JSONDecoder().decode(TelegramUpdate.self, from: JSONSerialization.data(withJSONObject: ["update_id": 7104, "callback_query": q]))
                await manager._testProcessPolledUpdate(update)
                return api.answers.contains(refusal)
            }),
            ("menu assistant action", { !manager.admitAssistantsMenuOperation() }),
            ("browser settings", { !(await manager.beginBrowserSettingsMutation()) }),
            // (Codex R4-3) real writer calls, with an invalidation tombstone
            // on disk that a flush before the refusal would delete.
            ("settings writer commit", {
                let r = await manager.settingsWriter.commit(PreparedChange(origin: "table", label: "table", epoch: 0))
                return r.state != .applied && (r.message ?? "").contains(refusal)
                    && FileManager.default.fileExists(atPath: SettingsSupersede.tombstoneURL.path)
            }),
            ("settings writer staged apply", {
                _ = await manager.settingsWriter.applyStaged(category: "ai")
                return stagedSeeded && FileManager.default.fileExists(atPath: SettingsSupersede.tombstoneURL.path)
                    && (try? SettingsPendingStore.read())?.slots["ai"]?.staged != nil
            }),
            ("Mind restore", { !manager.beginMindRestore() }),
            ("managed-bot creation start", { !manager.startManagedBotCreationIfPossible() && manager.managedBotCreationTask == nil }),
        ]
        var failed: [String] = []
        for (name, row) in rows {
            let before = smDurableDigest()
            let refused = await row()
            await smSettle(0.2)
            let changed = smDigestChanges(before, smDurableDigest()).subtracting(noise)
            if !refused || !changed.isEmpty { failed.append("\(name): refused \(refused) changed \(changed.sorted().prefix(4))") }
        }
        check("SX42 held switch: every inventory entry is refused and writes nothing durable (\(rows.count) rows; noise \(noise.count))",
              failed.isEmpty && manager.pendingUserNameProposal == "Table Name", failed.joined(separator: " | "))
        // (Codex R4-1) /status still answers during the switch, without its
        // spend line: the owed accounting repair is not done now.
        let statusBefore = smDurableDigest()
        let status = (await manager.handleTerminalCommand("/status") ?? []).joined(separator: "\n")
        await smSettle(0.2)
        let statusChanged = smDigestChanges(statusBefore, smDurableDigest()).subtracting(noise)
        check("SX47 /status during the switch answers and repairs no accounting record (the unreadable-ledger incident stays open)",
              openBefore && !status.isEmpty && !status.contains(refusal) && statusChanged.isEmpty && incidentOpen(),
              "open before \(openBefore) after \(incidentOpen()) changed \(statusChanged.sorted().prefix(4))")
        // (Codex R4) intake bookkeeping: a command from another channel than
        // the last one moves only the last-channel preference, even refused.
        manager.noteUserActivity(on: ConversationManager.appChannelAddress)
        api.clear()
        let channelBefore = smDurableDigest()
        await smTelegramText(manager, 7301, "/spend daily 6")
        await smSettle(0.2)
        let channelChanged = smDigestChanges(channelBefore, smDurableDigest()).subtracting(noise)
        check("SX53 a refused command from a new channel changes only the last-channel preference (permitted intake bookkeeping)",
              api.sent.contains { $0.contains(refusal) } && channelChanged == ["pref:" + manager.lastUserChannelDefaultsKey],
              "\(channelChanged.sorted())")
        // (R6 sweep) the summary-retention idle pass is blocked while the
        // switch runs (the switch schedules it again when it ends).
        check("SX54 the summary-retention idle pass is blocked during the switch",
              manager.summaryRetentionIdleBlocker == "switching to full mode", manager.summaryRetentionIdleBlocker ?? "nil")
        try? FileManager.default.removeItem(at: SettingsSupersede.tombstoneURL)
        _ = try? SettingsPendingStore.update { doc in doc.slots["ai"] = nil }
        manager.pendingUserNameProposal = nil
        hold.on = false
        let full = await waitUntil(timeout: 10) { manager.runMode == .full }
        check("SX43 after the table the switch ends in full mode", full)
        manager.stopPolling()
    }

    /// The other order with real suspended work (not a raised counter): a
    /// stop admitted in setup mode and suspended before its marker keeps the
    /// switch from starting until it finished.
    func smSwitchReverseSection() async throws {
        let manager = await smManager(provider: false)
        await manager.startPolling()
        // Only this test starts the switch: the poll loop's own look never
        // reaches its two ready looks here.
        manager.setupReadyLooks = Int.min / 2
        try configureProvider()
        for (label, start) in [("SX44 app stop button", { @MainActor in _ = await manager.stopFromApp() }),
                               ("SX45 terminal /stop", { @MainActor in _ = await manager.handleTerminalCommand("/stop") })] as [(String, @MainActor () async -> Void)] {
            let hold = SMFlag(true), reached = SMFlag(false)
            ConversationManager.stopCutoffInterleaveForTesting = {
                reached.on = true
                while hold.on { try? await Task.sleep(nanoseconds: 20_000_000) }
            }
            let setupBefore = manager.runMode == .setup
            let stop = Task { @MainActor in await start() }
            _ = await waitUntil(timeout: 5) { reached.on }
            let refusedWhile = manager.fullModeAdmissionRefusal(stored: KeychainHelper.loadSnapshot())
            let enteredWhile = await manager.enterFullMode()
            hold.on = false
            _ = await stop.value
            ConversationManager.stopCutoffInterleaveForTesting = nil
            // (Once the stop finished, the command's settings kick may start
            // the switch by itself: correct, so the mode after is not asserted.)
            check("\(label): admitted and suspended before its marker, the switch does not start; afterwards nothing holds it",
                  setupBefore && reached.on && refusedWhile != nil && !enteredWhile && manager.switchSensitiveWork == 0,
                  "setup before \(setupBefore) reached \(reached.on) refusal \(refusedWhile ?? "nil") entered \(enteredWhile) count \(manager.switchSensitiveWork)")
        }
        if manager.runMode == .setup { _ = await manager.enterFullMode() }
        let full = await waitUntil(timeout: 10) { manager.runMode == .full }
        check("SX46 with no work admitted the switch ends in full mode", full, manager.runMode.rawValue)
        manager.stopPolling()
        smRemoveProvider()
    }

    // MARK: Codex R4: /status and the charge lookup, the other order

    /// /status admitted before its first suspension: held just before its
    /// spend line, the switch does not start under it.
    func smStatusFirstSection() async throws {
        let manager = await smManager(provider: false)
        await manager.startPolling()
        manager.setupReadyLooks = Int.min / 2
        try configureProvider()
        let hold = SMFlag(true), reached = SMFlag(false)
        ConversationManager.statusBeforeSpendHookForTesting = {
            reached.on = true
            while hold.on { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        defer { ConversationManager.statusBeforeSpendHookForTesting = nil }
        let status = Task { @MainActor in await manager.handleTerminalCommand("/status") }
        _ = await waitUntil(timeout: 5) { reached.on }
        let refusedWhile = manager.fullModeAdmissionRefusal(stored: KeychainHelper.loadSnapshot())
        let enteredWhile = await manager.enterFullMode()
        hold.on = false
        let answer = (await status.value ?? []).joined(separator: "\n")
        check("SX48 /status admitted and held before its spend line: the switch does not start under it; afterwards nothing holds it",
              reached.on && refusedWhile != nil && !enteredWhile && !answer.isEmpty && manager.switchSensitiveWork == 0,
              "reached \(reached.on) refusal \(refusedWhile ?? "nil") entered \(enteredWhile) count \(manager.switchSensitiveWork)")
        manager.stopPolling()
        smRemoveProvider()
    }

    /// The detached cost lookup of cut requests holds the admission for its
    /// whole run: refused while the switch runs (the incident stays owed),
    /// counted while it waits for the lookup and writes.
    func smChargeLookupSection() async throws {
        let calls = SMFlag(false), hold = SMFlag(true), reached = SMFlag(false)
        CutRequestCostLookup.recordOverride = { _ in
            calls.on = true; reached.on = true
            while hold.on { try? await Task.sleep(nanoseconds: 20_000_000) }
            return OpenRouterGenerationRecord(totalCost: 0.25)
        }
        defer { CutRequestCostLookup.recordOverride = nil }
        let charge = UUID()
        // (Incident ids carry the lowercased id.)
        let pending = { ToolChargeLedger.pendingCutRequests().contains { $0.id == "unknown-amount:" + charge.uuidString.lowercased() } }
        // Activation first.
        do {
            let manager = await smManager(provider: false)
            await manager.startPolling()
            let held = SMFlag(true)
            ConversationManager.fullModeHoldForTesting = { step in
                guard step == "archive" else { return }
                while held.on { try? await Task.sleep(nanoseconds: 20_000_000) }
            }
            try configureProvider()
            manager.scheduleFullModeEntry()
            _ = await waitUntil(timeout: 5) { manager.runMode == .starting }
            try? ToolChargeLedger.openCutRequestUnknown(chargeId: charge, generationId: "gen-sx49", provider: "p", stage: "extract")
            manager.settleToolCharges()
            await smSettle(0.5)
            check("SX49 during the switch the cut-request lookup is not started; the incident stays owed",
                  !calls.on && pending() && manager.switchSensitiveWork == 0)
            // (Its poll loop stops first: in full mode it would start the
            // lookup itself and hold the shared gate before SX50.)
            manager.stopPolling()
            held.on = false
            ConversationManager.fullModeHoldForTesting = nil
            _ = await waitUntil(timeout: 10) { manager.runMode == .full }
        }
        // Work first: admitted in setup mode, held inside the lookup.
        do {
            let manager = await smManager(provider: false, reset: false)
            await manager.startPolling()
            manager.setupReadyLooks = Int.min / 2
            try configureProvider()
            manager.settleToolCharges()
            _ = await waitUntil(timeout: 5) { reached.on }
            let counted = manager.switchSensitiveWork
            let pendingWhile = pending()
            let refusedWhile = manager.fullModeAdmissionRefusal(stored: KeychainHelper.loadSnapshot())
            let enteredWhile = await manager.enterFullMode()
            hold.on = false
            let settled = await waitUntil(timeout: 10) { !pending() && manager.switchSensitiveWork == 0 }
            check("SX50 a cut-request lookup admitted in setup mode is counted until its writes end: the switch does not start under it",
                  reached.on && counted >= 1 && pendingWhile && refusedWhile != nil && !enteredWhile && settled,
                  "reached \(reached.on) counted \(counted) pending while held \(pendingWhile) refusal \(refusedWhile ?? "nil") entered \(enteredWhile) settled \(settled)")
            manager.stopPolling()
            smRemoveProvider()
        }
    }
}
