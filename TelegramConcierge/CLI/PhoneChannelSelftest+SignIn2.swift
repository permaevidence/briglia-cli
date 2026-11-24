import BrigliaLink
import Foundation

// Stage S9b groups `manager-remove`, `manager-siwcnotice` and
// `manager-signin-canary` (see PhoneChannelSelftest+SignIn.swift).

extension PhoneManagerLab {
    // MARK: Fixtures

    /// The local test model as the named server "Loop", in use; an OpenAI
    /// key (web reading, which OpenCode Go and servers need); optionally an
    /// OpenRouter and an OpenCode Go profile, not in use. Synthetic keys;
    /// nothing is ever asked of them (no turn runs on them, removal checks
    /// nothing).
    func rmFixture(_ saved: [String: String], openRouter: Bool = true, openCode: Bool = true, openAIKey: Bool = true,
                   loopKey: String? = nil) async -> ProviderServers.Server? {
        let loopBase = saved[KeychainHelper.openAICompatibleBaseURLKey] ?? ""
        if openAIKey { _ = await SetupAPICore.apply(["openai": ["api_key": kpKey("good")] as [String: Any]], ownsLease: true) }
        _ = await SetupAPICore.apply(["server": ["action": "save", "name": "Loop", "base_url": loopBase, "api_key": loopKey ?? kpKey("loop"),
                                                 "model": saved[KeychainHelper.openAICompatibleModelKey] ?? "glm-5.3",
                                                 "protocol": ProviderWireProtocol.chatCompletions.rawValue, "activate": true] as [String: Any]],
                                     ownsLease: true)
        if openRouter {
            _ = await SetupAPICore.apply(["provider": ["profile": "openrouter", "api_key": kpKey("good"), "model": ProviderProfiles.openRouterSetupDefaultModel,
                                                       "activate": false, "effort": "high", "host_listing": ["skip": true]] as [String: Any]], ownsLease: true)
        }
        if openCode {
            _ = await SetupAPICore.apply(["provider": ["profile": "opencode", "api_key": kpKey("good"), "model": OpenCodeGo.defaultModel,
                                                       "activate": false, "effort": "high"] as [String: Any]], ownsLease: true)
        }
        guard let loop = (ProviderServers.list() ?? []).first(where: { $0.name == "Loop" }), rsLocalModel() else { return nil }
        return loop
    }

    func rmRevision(_ profile: ProviderProfiles.Profile) -> String { PhoneProviderEntry.revision(profile, store: KeychainHelper.loadSnapshot()) }

    // MARK: manager-remove

    func s9bRemove() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let saved = KeychainHelper.loadSnapshot()
        await siClean(saved); await rmBasics(saved)
        await siClean(saved); await rmInUse(saved)
        await siClean(saved); await rmBusy(saved)
        await siClean(saved); await rmCaptureRace(saved)
        await siClean(saved); await rmSwitchedMeanwhile(saved)
        await siClean(saved); await rmLast(saved)
        await siClean(saved); await rmDecision(saved)
        await s9bRemoveRound1(saved)
        await siClean(saved)
    }

    /// RM1, RM4, RM7, RM9: a provider and a server not in use; a stale
    /// revision; ChatGPT.
    private func rmBasics(_ saved: [String: String]) async {
        let manager = await fresh()
        guard await rmFixture(saved) != nil, let phone = await pair(manager) else { log.check("RM1 the fixture and a phone", false); return }
        let store = auStore()
        await kpSend(phone, siRemove("rm4", provider: "openrouter", revision: "r1-not-this-one"))
        let stale = await kpAwait(phone, "rm4")
        log.check("RM4 a `remove` whose revision is not the provider's is refused `stale` on first delivery; nothing changes",
                  stale?.code == "stale" && auStore() == store, "\(String(describing: stale))")

        await kpSend(phone, siRemove("rm9", provider: "chatgpt", revision: "r1-x"))
        let chatgpt = await kpAwait(phone, "rm9")
        log.check("RM9 ChatGPT is not removed with `remove` (it is signed out: `siwc logout`, `chatgpt_computer_login logout`): `unsupported`, nothing changes",
                  chatgpt?.code == PhoneLinkService.unsupportedCode && auStore() == store, "\(String(describing: chatgpt))")

        await kpSend(phone, siRemove("rm1", provider: "opencode", revision: rmRevision(.opencode)))
        let removed = await kpAwait(phone, "rm1")
        let stored = KeychainHelper.loadSnapshot()
        log.check("RM1 `remove` of a provider not in use, with its revision: `applied`; its key, model, effort and image mode are gone; the provider in use is unchanged",
                  removed?.ok == true && removed?.code == "applied" && PhoneProviderEntry.keys(.opencode).allSatisfy { stored[$0] == nil } && rsLocalModel(),
                  "\(String(describing: removed))")

        _ = await SetupAPICore.apply(["server": ["action": "save", "name": "Spare", "base_url": "http://127.0.0.1:9/v1", "api_key": "",
                                                 "model": "spare-model", "activate": false] as [String: Any]], ownsLease: true)
        guard let spare = (ProviderServers.list() ?? []).first(where: { $0.name == "Spare" }) else { log.check("RM7 a second server", false); return }
        await kpSend(phone, siRemove("rm7", server: spare.id, revision: PhoneProviderEntry.revision(spare)))
        let gone = await kpAwait(phone, "rm7")
        log.check("RM7 `remove` of a server not in use, with its revision: `applied`, the server is gone, the one in use is unchanged",
                  gone?.code == "applied" && !(ProviderServers.list() ?? []).contains(where: { $0.id == spare.id }) && rsLocalModel(),
                  "\(String(describing: gone))")
    }

    /// RM2: the provider in use is removed in one transaction with the
    /// switch to another.
    private func rmInUse(_ saved: [String: String]) async {
        let manager = await fresh()
        guard await rmFixture(saved) != nil, let phone = await pair(manager) else { log.check("RM2 the fixture and a phone", false); return }
        // OpenRouter in use (no turn runs in this section).
        await sgSaveOpenRouter(model: ProviderProfiles.openRouterSetupDefaultModel, activate: true)
        guard ProviderProfiles.activeProfile() == .openrouter else { log.check("RM2 OpenRouter in use", false); return }
        await kpSend(phone, siRemove("rm2", provider: "openrouter", revision: rmRevision(.openrouter)))
        let result = await kpAwait(phone, "rm2")
        let stored = KeychainHelper.loadSnapshot()
        log.check("RM2 `remove` of the provider in use: one change switches to the next configured provider (OpenCode Go, as the fixed order says) and removes it; `applied`, the result names both",
                  result?.code == "applied" && ProviderProfiles.activeProfile() == .opencode && stored[KeychainHelper.openRouterApiKeyKey] == nil
                    && siState(result, "removed") == "openrouter" && siState(result, "active") == "opencode",
                  "\(String(describing: result)) active \(ProviderProfiles.activeProfile()?.rawValue ?? "none")")
    }

    /// RM5: while a turn runs, the server in use is removed: one waiting
    /// change holds both the switch and the removal; both apply at idle.
    private func rmBusy(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let loop = await rmFixture(saved, openCode: false), let phone = await pair(manager) else { log.check("RM5 the fixture and a phone", false); return }
        guard await kpBusyTurn(manager, "RM5") else { return }
        await kpSend(phone, siRemove("rm5", server: loop.id, revision: PhoneProviderEntry.revision(loop)))
        let pending = await kpAwait(phone, "rm5")
        let doc = try? SettingsPendingStore.read()
        let staged = doc?.slots.values.compactMap { $0.staged?.change } ?? []
        let one = staged.count == 1 && staged.first.map { change in
            change.touchedKeys.contains(ProviderProfiles.activeProfileKey) && change.touchedKeys.contains(ProviderServers.listKey)
        } == true
        let untouched = (ProviderServers.list() ?? []).contains(where: { $0.id == loop.id }) && rsLocalModel()
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied = await transportEventually(20) { ProviderProfiles.activeProfile() == .openrouter }
        log.check("RM5 the server in use removed while a turn runs: `pending`; ONE waiting change holds both the switch and the removal, nothing is applied meanwhile (the server and the local model stay); at idle both apply together",
                  pending?.code == "pending" && one && untouched && applied && !(ProviderServers.list() ?? []).contains(where: { $0.id == loop.id }),
                  "\(String(describing: pending)) staged \(staged.count) one \(one) untouched \(untouched) applied \(applied)")
        await sgRestore(saved)
    }

    /// RM6: the entry changes between the request's basis and the
    /// preparation (another client): refused `stale`, nothing removed.
    private func rmCaptureRace(_ saved: [String: String]) async {
        let manager = await fresh()
        guard await rmFixture(saved) != nil, let phone = await pair(manager) else { log.check("RM6 the fixture and a phone", false); return }
        let hold = siHold("rm6")
        await kpSend(phone, siRemove("rm6", provider: "opencode", revision: rmRevision(.opencode)))
        let held = await transportEventually(10) { hold.entered }
        _ = await SetupAPICore.apply(["provider": ["profile": "opencode", "model": OpenCodeGo.defaultModel, "effort": "low", "activate": false] as [String: Any]],
                                     ownsLease: true)
        hold.released = true
        let result = await kpAwait(phone, "rm6")
        log.check("RM6 the provider's entry is changed by another client after the request's basis was read: the preparation compares the revision with the store it captures and refuses `stale`; nothing is removed",
                  held && result?.code == "stale" && kpOpenCode() != nil, "held \(held) \(String(describing: result))")
    }

    /// RM11: the provider in use is switched elsewhere after the removal's
    /// basis was read: the removal's own switch would undo it; `stale`.
    private func rmSwitchedMeanwhile(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let loop = await rmFixture(saved), let phone = await pair(manager) else { log.check("RM11 the fixture and a phone", false); return }
        await sgSaveOpenRouter(model: ProviderProfiles.openRouterSetupDefaultModel, activate: true)
        guard ProviderProfiles.activeProfile() == .openrouter else { log.check("RM11 OpenRouter in use", false); return }
        let hold = siHold("rm11")
        await kpSend(phone, siRemove("rm11", provider: "openrouter", revision: rmRevision(.openrouter)))
        let held = await transportEventually(10) { hold.entered }
        // Another client switches to the server Loop meanwhile.
        _ = await SetupAPICore.apply(["server": ["action": "use", "id": loop.id] as [String: Any]], ownsLease: true)
        let switched = rsLocalModel()
        hold.released = true
        let result = await kpAwait(phone, "rm11")
        log.check("RM11 the provider in use is switched elsewhere (to the server Loop) after a `remove` of it read its basis: the removal does not switch away from the new choice; it is refused `stale`, OpenRouter is kept and Loop stays in use",
                  held && switched && result?.code == "stale" && rsLocalModel() && kpOpenRouter() != nil,
                  "held \(held) switched \(switched) \(String(describing: result)) local \(rsLocalModel())")
    }

    /// RM3, RM8: the last provider; only ChatGPT besides it.
    private func rmLast(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let loop = await rmFixture(saved, openRouter: false, openCode: false), let phone = await pair(manager) else {
            log.check("RM3 the fixture and a phone", false); return
        }
        // Only Loop: any other server (the harness's local endpoint, which
        // the profile migration names) is removed first.
        for other in (ProviderServers.list() ?? []) where other.id != loop.id {
            _ = await SetupAPICore.apply(["server": ["action": "remove", "id": other.id] as [String: Any]], ownsLease: true)
        }
        guard (ProviderServers.list() ?? []).map(\.id) == [loop.id], rsLocalModel() else { log.check("RM3 Loop the only server, in use", false); return }
        let store = auStore()
        await kpSend(phone, siRemove("rm3", server: loop.id, revision: PhoneProviderEntry.revision(loop)))
        let last = await kpAwait(phone, "rm3")
        log.check("RM3 `remove` of the provider in use when no other is configured: `last_provider`, nothing changes",
                  last?.code == "last_provider" && auStore() == store && rsLocalModel(), "\(String(describing: last))")

        guard await rsSIWCFixture("RM8", legacy: false, active: false, saved: KeychainHelper.loadSnapshot()) else {
            log.check("RM8 a saved Sign in with ChatGPT selection", false); return
        }
        let store8 = auStore()
        await kpSend(phone, siRemove("rm8", server: loop.id, revision: PhoneProviderEntry.revision(loop)))
        let first = await kpAwait(phone, "rm8")
        log.check("RM8 when ChatGPT is the only other provider, `remove` of the one in use is refused `switch_first` (ChatGPT is switched to with its own route, never inside a removal); nothing changes",
                  first?.code == "switch_first" && auStore() == store8 && rsLocalModel(), "\(String(describing: first))")
    }

    /// RM10: the link stops while the removal waits at the settings
    /// writer's decision point: nothing is removed.
    private func rmDecision(_ saved: [String: String]) async {
        let manager = await fresh()
        guard await rmFixture(saved) != nil, let phone = await pair(manager), let service = manager.phoneLink else {
            log.check("RM10 the fixture and a phone", false); return
        }
        let hold = KPHold()
        manager.settingsWriter.beforeDecisionPointForTesting = { await hold.wait() }
        defer { manager.settingsWriter.beforeDecisionPointForTesting = nil }
        await kpSend(phone, siRemove("rm10", provider: "opencode", revision: rmRevision(.opencode)))
        let held = await transportEventually(10) { hold.entered }
        await manager.stopPhoneLink()
        hold.released = true
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
        await transportPause(0.5)
        log.check("RM10 the link stops while a `remove` waits at the settings writer's decision point: the writer checks the request's authority there and removes nothing",
                  held && ended && kpOpenCode() != nil, "held \(held) ended \(ended) opencode \(kpOpenCode() != nil)")
    }

    // MARK: manager-siwcnotice

    /// A synthetic bot token (Telegram's destination identity needs one);
    /// Telegram's wire is the recorder.
    func snTelegram(_ manager: ConversationManager) async -> SITelegramWire {
        let token = "1234567890:AA" + "s9bsynthetic" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20)
        try? KeychainHelper.save(key: KeychainHelper.telegramBotTokenKey, value: token)
        await manager.telegramService.configure(token: token)
        _ = addTelegram(manager)
        let wire = SITelegramWire()
        wire.install()
        return wire
    }

    /// A plan-state notice queued by this assistant for `destination`
    /// (as `observe` queues one when a request finds the plan blocked).
    func snQueue(_ state: SIWCPlanEntry.State, destination: String?) -> String? {
        let store = SIWCStore.resolved()
        guard let clientId = SIWCSurface.savedTarget(store) else { return nil }
        let fp = SIWCEndpoint.registrationFingerprint(clientId: clientId)
        SIWCPlanState.mutate(store) { file in
            var entry = file.entries[fp] ?? SIWCPlanEntry()
            entry.episode += 1
            entry.state = state
            entry.openedBy = SIWCPlanState.me
            entry.destination = destination
            entry.entryNotice = destination == nil ? "local" : "queued"
            file.entries[fp] = entry
        }
        return clientId
    }

    func snEntry() -> SIWCPlanEntry? {
        let store = SIWCStore.resolved()
        return SIWCSurface.savedTarget(store).flatMap { SIWCPlanState.entry(store, clientId: $0) }
    }

    func s9bNotices() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let saved = KeychainHelper.loadSnapshot()
        await siClean(saved); await snChosenAndDelivered(saved)
        await siClean(saved); await snSignInAndStale(saved)
        await siClean(saved); await snTelegramKept(saved)
        await siClean(saved); await snInvitation(saved, phoneLatest: true)
        await siClean(saved); await snInvitation(saved, phoneLatest: false)
        await siClean(saved); snIdentity()
        await siClean(saved); await snNoCommands(saved)
        await s9bNoticesRound1(saved)
        await siClean(saved)
    }

    /// SN1, SN2: the destination follows the latest channel; a notice
    /// opened while the app chat is latest reaches the app chat (through
    /// the real `observe` path).
    private func snChosenAndDelivered(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        let wire = await snTelegram(manager)
        guard await rsSIWCFixture("SN1", legacy: false, active: false, saved: KeychainHelper.loadSnapshot()) else {
            log.check("SN1 a saved Sign in with ChatGPT login", false); return
        }
        guard let phone = await pair(manager), let phoneID = manager.phoneLink?.noticeIdentity else { log.check("SN1 a phone paired", false); return }
        manager.noteUserActivity(on: telegramAddress)
        manager.startSIWCSurfaces()
        let telegramID = SIWCNoticeDestination.current
        let onTelegram = SIWCNoticeDestination.chosen
        manager.noteUserActivity(on: appChat)
        let onPhone = SIWCNoticeDestination.chosen
        log.check("SN1 where a Sign in with ChatGPT notice opened now is queued follows the latest channel: Telegram's identity (bot and chat) while Telegram is latest, the app chat's identity (assistant key, wipe generation, phones) once the app chat is",
                  telegramID != nil && onTelegram == telegramID && onPhone == phoneID && phoneID != telegramID && phoneID.hasPrefix("phone:"),
                  "telegram \(telegramID ?? "nil") chosen \(onTelegram ?? "nil")/\(onPhone ?? "nil")")

        // SN2: a blocked answer opens an episode (the real observe path).
        let store = SIWCStore.resolved()
        guard let clientId = SIWCSurface.savedTarget(store), let record = (try? store.readTokens())??.record(clientId) else {
            log.check("SN2 the login's record", false); return
        }
        let episode = SIWCPlanState.entry(store, clientId: clientId)?.episode ?? 0
        let wire0 = wire.texts.count
        let ticket = SIWCPlanState.Ticket(storeDirectory: store.directory, clientId: clientId, generation: record.generation, episode: episode, userTurn: false)
        let opened = SIWCPlanState.observe(ticket, .failure(SIWCError(.limitReached, SIWCError.limitMessage)))
        let shown = await transportEventually(10) { self.siTexts(phone).contains(PhoneSignInText.limitReached(PhoneSignInText.language())) }
        await transportPause(0.3)
        log.check("SN2 the plan reaches its limit while the app chat is latest: the notice is queued for the app chat's identity and delivered to the app chat once, marked delivered; Telegram gets nothing",
                  opened != .none && shown && snEntry()?.destination == phoneID && snEntry()?.entryNotice == "delivered"
                    && wire.texts.count == wire0 && siTexts(phone).filter { $0 == PhoneSignInText.limitReached(PhoneSignInText.language()) }.count == 1,
                  "opened \(opened) entry \(String(describing: snEntry())) telegram \(wire.texts.dropFirst(wire0))")
    }

    /// SN3, SN4: the sign-in notice's wording for the app (no sign-in is
    /// opened, no link); a notice for an app chat that changed (another
    /// phone paired) goes to nobody and is dropped.
    private func snSignInAndStale(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        _ = await snTelegram(manager)
        guard await rsSIWCFixture("SN3", legacy: false, active: false, saved: KeychainHelper.loadSnapshot()),
              let phone = await pair(manager), let phoneID = manager.phoneLink?.noticeIdentity else { log.check("SN3 the fixture and a phone", false); return }
        manager.noteUserActivity(on: appChat)
        _ = snQueue(.signInRequired, destination: phoneID)
        await manager.deliverSIWCNotices()
        let expected = PhoneSignInText.signInAgain(PhoneSignInText.language())
        let shown = await transportEventually(10) { self.siTexts(phone).contains(expected) }
        log.check("SN3 a sign-in-required notice for the app chat: the app's wording (sign in from its Settings, no command), no sign-in opened by the notice and no sign-in link in the chat; marked delivered",
                  shown && !SIWCFlow.shared.isWaiting && !siTexts(phone).contains(where: { $0.contains(SIWCEndpoint.authorizeURL) })
                    && snEntry()?.entryNotice == "delivered", "texts \(siTexts(phone)) waiting \(SIWCFlow.shared.isWaiting)")

        _ = snQueue(.limitReached, destination: phoneID)
        guard let second = await pair(manager, deviceName: "Second") else { log.check("SN4 a second phone paired", false); return }
        let texts0 = siTexts(phone).count
        await manager.deliverSIWCNotices()
        await transportPause(0.5)
        log.check("SN4 a notice queued for the app chat, then another phone is paired before it is delivered: the app chat is another destination now, so the notice goes to nobody (neither phone) and is dropped",
                  snEntry()?.entryNotice == "dropped" && siTexts(phone).count == texts0
                    && !siTexts(second).contains(PhoneSignInText.limitReached(PhoneSignInText.language())),
                  "entry \(String(describing: snEntry())) first \(siTexts(phone).dropFirst(texts0)) second \(siTexts(second))")
    }

    /// SN5, SN8: a notice queued for Telegram stays Telegram's when the app
    /// chat becomes latest (delivered to Telegram, not to the phone);
    /// Telegram's own stale-recipient rule as before (a notice queued for
    /// a bot that was replaced goes to nobody).
    private func snTelegramKept(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        let wire = await snTelegram(manager)
        guard await rsSIWCFixture("SN5", legacy: false, active: false, saved: KeychainHelper.loadSnapshot()),
              let phone = await pair(manager) else { log.check("SN5 the fixture and a phone", false); return }
        manager.noteUserActivity(on: telegramAddress)
        manager.refreshSIWCDestination()
        let telegramID = SIWCNoticeDestination.current
        _ = snQueue(.limitReached, destination: telegramID)
        manager.noteUserActivity(on: appChat)
        let wire0 = wire.texts.count
        await manager.deliverSIWCNotices()
        let sent = await transportEventually(10) { wire.texts.count > wire0 }
        await transportPause(0.3)
        log.check("SN5 a notice queued for Telegram while Telegram was latest stays Telegram's after the app chat becomes latest: it is delivered to Telegram (the recorded destination) and not to the phone",
                  telegramID != nil && sent && wire.texts.dropFirst(wire0).contains(SIWCPlanState.entryText(.limitReached, reason: nil))
                    && !siTexts(phone).contains(PhoneSignInText.limitReached(PhoneSignInText.language()))
                    && !siTexts(phone).contains(SIWCPlanState.entryText(.limitReached, reason: nil)) && snEntry()?.entryNotice == "delivered",
                  "telegram \(wire.texts.dropFirst(wire0)) phone \(siTexts(phone)) entry \(String(describing: snEntry()))")

        // SN8: queued for Telegram; the bot is replaced before delivery.
        manager.noteUserActivity(on: telegramAddress)
        manager.refreshSIWCDestination()
        _ = snQueue(.limitReached, destination: SIWCNoticeDestination.current)
        let replacement = "1234567890:AA" + "s9bsynthetic" + "replacedbot0000000000"
        try? KeychainHelper.save(key: KeychainHelper.telegramBotTokenKey, value: replacement)
        await manager.telegramService.configure(token: replacement)
        let wire8 = wire.texts.count
        await manager.deliverSIWCNotices()
        await transportPause(0.5)
        log.check("SN8 Telegram's stale-recipient rule is as it was: a notice queued for a bot that was replaced since goes to nobody (not through the new bot, not to the phone) and is dropped",
                  wire.texts.count == wire8 && snEntry()?.entryNotice == "dropped"
                    && siTexts(phone).filter { $0 == PhoneSignInText.limitReached(PhoneSignInText.language()) }.isEmpty,
                  "telegram \(wire.texts.dropFirst(wire8)) entry \(String(describing: snEntry()))")
    }

    /// SN6, SN7: the one-time invitation goes where the rule says, in the
    /// app's words for the app chat.
    private func snInvitation(_ saved: [String: String], phoneLatest: Bool) async {
        let label = phoneLatest ? "SN6" : "SN7"
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        let wire = await snTelegram(manager)
        guard await rsSIWCFixture(label, legacy: true, active: false, saved: KeychainHelper.loadSnapshot()) else {
            log.check("\(label) a computer login", false); return
        }
        // ChatGPT on the older route in use, opted in to the new one,
        // not yet invited (no turn runs).
        var delta: [String: String?] = [ProviderProfiles.activeProfileKey: "chatgpt", SIWCSurface.optInKey: "1", SIWCSurface.invitedKey: String?.none]
        for key in SIWCSelection.selectionKeys { delta[key] = String?.none }
        try? KeychainHelper.saveBatch(delta)
        guard SIWCSurface.invitation() != nil, let phone = await pair(manager) else { log.check("\(label) an invitation due and a phone", false); return }
        manager.noteUserActivity(on: phoneLatest ? appChat : telegramAddress)
        let wire0 = wire.texts.count
        await manager.sendSIWCInvitationIfDue()
        await transportPause(0.5)
        let invitedPhone = siTexts(phone).contains { $0 == PhoneSignInText.invitation(PhoneSignInText.language()) }
        // (Telegram's invitation, byte for byte as before S9b.)
        let telegramInvite = SIWCSurface.invitationText + " — send /subscription login to switch to \(SIWCSurface.label). Your current ChatGPT sign-in keeps working until you do."
        let invitedTelegram = wire.texts.dropFirst(wire0).contains { $0 == telegramInvite }
        let marked = KeychainHelper.load(key: SIWCSurface.invitedKey) == "1"
        if phoneLatest {
            log.check("SN6 the invitation while the app chat is latest: to the app chat in the app's words (its Settings, no command, the computer's language), once; Telegram gets nothing; marked sent",
                      invitedPhone && !invitedTelegram && marked && wire.texts.count == wire0, "phone \(siTexts(phone)) telegram \(wire.texts.dropFirst(wire0))")
        } else {
            log.check("SN7 the invitation while Telegram is latest: to Telegram byte for byte as before S9b (with its command), not to the app chat; marked sent",
                      invitedTelegram && !invitedPhone && marked, "phone \(siTexts(phone)) telegram \(wire.texts.dropFirst(wire0))")
        }
        await sgRestore(saved)
    }

    /// SN10: what the app chat is told about Sign in with ChatGPT is the
    /// app's own wording and never names a command: every plan notice
    /// delivered to it (limit, sign in again, not available, working again),
    /// the end of a sign-in a phone started for every outcome (with the
    /// first-use line), and the invitation. The detector's positive
    /// control: Telegram's texts, which name `/subscription`, are found.
    private func snNoCommands(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        guard await rsSIWCFixture("SN10", legacy: false, active: false, saved: KeychainHelper.loadSnapshot()),
              let phone = await pair(manager), let phoneID = manager.phoneLink?.noticeIdentity,
              let clientId = SIWCSurface.savedTarget(SIWCStore.resolved()) else { log.check("SN10 the fixture and a phone", false); return }
        manager.noteUserActivity(on: appChat)
        let lang = PhoneSignInText.language()
        let store = SIWCStore.resolved()
        let fp = SIWCEndpoint.registrationFingerprint(clientId: clientId)
        var expected: [String] = []
        // The plan notices, one at a time through the delivery pass.
        for (state, reason) in [(SIWCPlanEntry.State.limitReached, nil), (.signInRequired, nil), (.notAvailable, "v2_client_not_enabled")] as [(SIWCPlanEntry.State, String?)] {
            SIWCPlanState.mutate(store) { file in
                var entry = file.entries[fp] ?? SIWCPlanEntry()
                entry.episode += 1; entry.state = state; entry.reason = reason; entry.openedBy = SIWCPlanState.me
                entry.destination = phoneID; entry.entryNotice = "queued"
                file.entries[fp] = entry
            }
            await manager.deliverSIWCNotices()
            switch state {
            case .limitReached: expected.append(PhoneSignInText.limitReached(lang))
            case .signInRequired: expected.append(PhoneSignInText.signInAgain(lang))
            default: expected.append(PhoneSignInText.notAvailable(lang, reason: reason))
            }
        }
        SIWCPlanState.mutate(store) { file in
            var entry = file.entries[fp] ?? SIWCPlanEntry()
            entry.state = .ok; entry.reason = nil
            entry.recoveryEpisode = entry.episode; entry.recoveryClaimedBy = SIWCPlanState.me
            entry.recoveryDestination = phoneID; entry.recoveryNotice = "queued"
            file.entries[fp] = entry
        }
        await manager.deliverSIWCNotices()
        expected.append(PhoneSignInText.working(lang))
        // The end of a sign-in, every outcome, as the flow reports it (its
        // own message is Telegram's wording).
        let outcomes: [(String, String?)] = [("signed_in", "Signed in. Briglia now uses ChatGPT (Sign in with ChatGPT)."), ("pending", nil),
                                              ("saved", SIWCFlow.savedNotSwitchedMessage), ("plan_usage_off", SIWCError.planUsageOffMessage),
                                              ("cancelled", SIWCFlow.cancelledMessage), ("expired", nil), ("browser_error", nil), ("error", nil)]
        for (outcome, message) in outcomes {
            var final = SIWCFlow.Status(state: "done", message: message, outcome: outcome)
            final.firstUse = outcome == "signed_in"
            await manager.reportPhoneSignInFinish(final, identity: phoneID)
            expected.append(PhoneSignInText.end(final, lang))
        }
        // The invitation (ChatGPT on the older route, opted in, not yet invited).
        var delta: [String: String?] = [ProviderProfiles.activeProfileKey: "chatgpt", SIWCSurface.optInKey: "1", SIWCSurface.invitedKey: String?.none]
        for key in SIWCSelection.selectionKeys { delta[key] = String?.none }
        var legacy = SubscriptionAuthState(generation: UUID().uuidString)
        legacy.credential = SubscriptionCredential(access: "synthetic-legacy-access-SN10", refresh: "synthetic-legacy-refresh-SN10",
                                                   expires: Date().addingTimeInterval(86_400), account: "acct-SN10", residency: nil)
        try? SubscriptionAuthStore().write(legacy)
        try? KeychainHelper.saveBatch(delta)
        if SIWCSurface.invitation() != nil {
            await manager.sendSIWCInvitationIfDue()
            expected.append(PhoneSignInText.invitation(lang))
        }
        await sgRestore(saved)
        let got = await transportEventually(10) { self.siTexts(phone).count >= expected.count }
        await transportPause(0.3)
        let texts = siTexts(phone)
        let commands = texts.filter(PhoneSignInText.namesCommand)
        var bothLanguages: [String] = []
        for l in ["en", "it"] {
            bothLanguages += [PhoneSignInText.invitation(l), PhoneSignInText.signInAgain(l), PhoneSignInText.limitReached(l),
                              PhoneSignInText.notAvailable(l, reason: "x"), PhoneSignInText.working(l)]
            for (outcome, _) in outcomes {
                var final = SIWCFlow.Status(outcome: outcome); final.firstUse = true
                bothLanguages.append(PhoneSignInText.end(final, l))
            }
        }
        let detector = PhoneSignInText.namesCommand(SIWCPlanState.signInOffer) && PhoneSignInText.namesCommand(SIWCFlow.savedNotSwitchedMessage)
            && PhoneSignInText.namesCommand("Open briglia menu on the computer.") && !PhoneSignInText.namesCommand("chatgpt.com/settings/usage")
        log.check("SN10 everything the app chat is told about Sign in with ChatGPT (4 plan notices, 8 sign-in endings, the invitation: \(expected.count) texts) is the app's own wording in the computer's language and names no command (no slash command, no `briglia menu`); neither do the Italian and English texts; the detector finds Telegram's `/subscription` wording (its positive control)",
                  got && texts == expected && commands.isEmpty && bothLanguages.allSatisfy { !PhoneSignInText.namesCommand($0) } && detector
                    && Set(bothLanguages).count == bothLanguages.count,
                  "got \(got) texts \(texts.count)/\(expected.count) equal \(texts == expected) commands \(commands) detector \(detector) first difference \(zip(texts, expected).first { $0.0 != $0.1 }.map { "\($0.0) ≠ \($0.1)" } ?? "none")")
    }

    /// SN9: the app chat's identity changes with the wipe generation, the
    /// assistant key and the phones; a send bound to an identity that is
    /// no longer the app chat's goes nowhere.
    private func snIdentity() {
        let a = "assistantkeyhexsn9", b = "otherassistantsn9", p1 = "phonekeyhexsn9one", p2 = "phonekeyhexsn9two"
        let base = PhoneLinkService.noticeIdentity(assistant: a, wipe: 3, phones: p1 + ":1")
        let wipe = PhoneLinkService.noticeIdentity(assistant: a, wipe: 4, phones: p1 + ":1")
        let key = PhoneLinkService.noticeIdentity(assistant: b, wipe: 3, phones: p1 + ":1")
        let repaired = PhoneLinkService.noticeIdentity(assistant: a, wipe: 3, phones: p1 + ":2")
        let added = PhoneLinkService.noticeIdentity(assistant: a, wipe: 3, phones: p1 + ":1," + p2 + ":1")
        log.check("SN9 the app chat's identity is another destination when the wipe generation, the assistant key, a phone's pairing generation or the set of phones changes, and never contains a key",
                  Set([base, wipe, key, repaired, added]).count == 5 && !base.contains(a) && !base.contains(p1),
                  "\(base) \(wipe) \(key) \(repaired) \(added)")
    }
}
