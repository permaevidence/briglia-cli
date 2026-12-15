import ArgumentParser
import BrigliaLink
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension PhoneManagerLab {
    /// 5ba0e37f (0.2.83) used updateNoticeDestination → sendNoticeOnce
    /// and sendText → restartNoticeAddress. Exercise those transports with
    /// an actual old phone before adding the UI phone. No reference line is
    /// sent to the capable pairing, even in this test.
    func updateParity() async {
        let muted = ConversationManager.phoneSecurityNoticesMutedForTesting
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer { ConversationManager.phoneSecurityNoticesMutedForTesting = muted }
        let manager = await fresh()
        let store = UpgradeIntentStore.live
        let time = UpgradeIntentSelftest.Clock()
        _ = store.wipe(isDefault: true) { .done(note: nil) }
        time.prepare(manager)
        manager.pairedChatId = nil
        manager._svUnregisterChannel(.telegram)
        defer {
            manager.upgradeOwner = nil
            ConversationManager.upgradeFetchForTesting = nil
            UpgradeService.checkOverrideForTesting = nil
            UpgradeService.installOverrideForTesting = nil
            HostContext.setForTesting(nil)
            _ = store.wipe(isDefault: true) { .done(note: nil) }
        }
        guard let old = await pair(manager, deviceName: "Build 6"), let service = manager.phoneLink else {
            return log.check("old phone parity setup", false)
        }
        manager.noteUserActivity(on: appChat)
        do {
            let notices = try await parityNotices(manager, service, old, nil, base: nil)
            let version = "9.9.21"
            let back = "✅ Update \(version) installed — Briglia restarted and is back online."
            let progress = ["⬇ Updating \(adaCLIVersion) → \(version)…",
                            "✅ \(version) installed — restarting now. I'll confirm when I'm back online."]
            let start = old.reports.shown.count
            let destination = manager.updateNoticeDestination()
            for text in notices {
                _ = await manager.sendNoticeOnce(channelKind: destination.channelKind, chatId: destination.chatId,
                                                  channelGeneration: destination.channelGeneration, text: text)
            }
            for line in progress { try await manager.sendText(line, to: appChat) }
            try await manager.sendText(back, to: manager.restartNoticeAddress(carried: nil))
            let arrived = await transportEventually(8) { old.reports.shown.count >= start + 5 }
            let reference = old.reports.shown.dropFirst(start).map(\.text)
            guard arrived, reference == notices + progress + [back] else { throw ExitCode(1) }
            guard let ui = await pair(manager, deviceName: "Build 7"),
                  let caps = try? ControlMessage(.stateGet, [.init("id", .string("parity")),
                      .init("sections", .array([.string("status")])), .init("caps", .array([.string("updates_ui")]))])
            else { throw ExitCode(1) }

            // Before the new device advertises, the same notice is written
            // once per old device. Make just the second write fail.
            var split = UpdateNoticeSelftest.record(manager.releaseDestination(), text: "partial storage refusal")
            split.phones = manager.releaseDestination().phones
            service.diskForTesting.failNextSaveForTesting(of: Self.outboxFile, .before, skipping: 1)
            _ = await manager.sendUpdateNoticeOnce(split)
            let once = await transportEventually(10) {
                [old, ui].allSatisfy { $0.reports.shown.filter { $0.text == split.text }.count == 1 }
            }
            _ = try? await ui.simulator.request(caps)
            _ = await sgAwaitState(ui, "parity")
            log.check("only the unwritten sibling is flushed", once && service.pairedPhones()?.filter(\.updatesUI).count == 1
                      && [old, ui].allSatisfy { $0.reports.shown.filter { $0.text == split.text }.count == 1 })
            let beforeUI = ui.reports.shown.count
            await manager.announceMissedRestart("upgrade restart missed")
            let missed = await transportEventually(8) { old.reports.shown.last?.text == "upgrade restart missed" }
            log.check("only build 6 gets missed upgrade restart", missed && ui.reports.shown.count == beforeUI)
            split.text = "audience captured before capability changed"
            _ = await manager.sendUpdateNoticeOnce(split)
            let rechecked = await transportEventually(8) { old.reports.shown.last?.text == split.text }
            log.check("captured audience rechecks updates_ui", rechecked && ui.reports.shown.count == beforeUI)
            _ = try await parityNotices(manager, service, old, ui, base: Array(reference.prefix(2)))
            try await parityCommands(manager, old: old, ui: ui, time: time, progress: Array(reference[2...3]), back: reference[4])
            await transportPause(0.35)
            log.check("build 7 receives no update chat throughout", ui.reports.shown.count == beforeUI,
                      "\(ui.reports.shown.dropFirst(beforeUI).map(\.text))")
        } catch { log.check("paired update parity fixture", false, "\(error)") }
    }

    private func observeRelease(_ kind: AttemptRecord.Kind, on notices: UpdateNoticeService,
                                net: UpdateNoticeSelftest.FakeNet) throws {
        typealias Notice = UpdateNoticeSelftest
        let paths = notices.deps.paths
        let block = Notice.block([Notice.adv(["CVE-2026-21"], fixed: 135)])
        if kind == .reminder { net.now = net.now.addingTimeInterval(UpdateNotice.reminderRecommended + 1) }
        try UpdateNoticeStore.transaction(paths, now: net.now) { _, state in
            UpdateNotice.observe(&state, .init(domain: notices.domain, sequence: 135, version: "0.3.135",
                contentId: "verified", manifestDigest: "verified", expires: net.now.addingTimeInterval(10 * Notice.day),
                security: .known(block), components: .none, hasBuild: true), env: notices.env)
            return (true, ())
        }
    }

    private func parityNotices(_ manager: ConversationManager, _ link: PhoneLinkService, _ old: TransportPhone,
                               _ ui: TransportPhone?, base: [String]?) async throws -> [String] {
        typealias Notice = UpdateNoticeSelftest
        let paths = Notice.tempPaths("old-phone")
        defer { Notice.cleanup(paths) }
        let net = Notice.FakeNet()
        var deps = Notice.deps(paths, net)
        deps.destination = { manager.releaseDestination(managed: false) }
        let notices = UpdateNoticeService(deps: deps)
        let disk = link.diskForTesting
        let start = old.reports.shown.count
        var texts: [String] = []
        for kind in [AttemptRecord.Kind.release, .reminder] {
            try observeRelease(kind, on: notices, net: net)
            // The base formatter runs on the proposal before consumption,
            // independently of the text stored by the new delivery path.
            guard var original = UpdateNoticeStore.snapshot(paths).1 else { throw ExitCode(1) }
            UpdateNotice.stateOnlyPass(&original, env: notices.env)
            guard let proposal = UpdateNotice.proposals(original, env: notices.env).first else { throw ExitCode(1) }
            let originalText = UpdateNoticeText.message(proposal, version: "0.3.135", critical: false,
                                                        summary: nil, lang: "en", surface: .chat)
            disk.failNextSaveForTesting(of: Self.outboxFile, .before, thenUnreadable: true)
            let refused = link.post("unwritten probe", keepUndetermined: false)
            let deferred = notices.consumeNext()
            log.check("unknown phone-only audience defers \(kind), mixed=\(ui != nil)",
                      refused == .unknown && manager.ambientAddress == appChat && deferred == nil
                        && UpdateNoticeStore.snapshot(paths).1?.attempt(kind) == nil)
            disk.setUnreadableForTesting(Self.outboxFile, false)
            link.tickForTesting()
            guard let record = notices.consumeNext(), record.kind == kind, record.phones?.count == 1 else { throw ExitCode(1) }
            texts.append(originalText)
            disk.failNextSaveForTesting(of: Self.outboxFile, .before)
            let result = await manager.sendUpdateNoticeOnce(record)
            notices.settle(record, result)
            let arrived = await transportEventually(10) {
                old.reports.shown.dropFirst(start).contains { $0.text == record.text }
            }
            log.check("known unwritten \(kind) flushes once", result == .accepted && arrived && link.snapshot().heldSends == 0)
        }
        var uncertain = Notice.record(manager.releaseDestination(), text: "ambiguous-\(ui != nil)")
        uncertain.phones = manager.releaseDestination().phones
        disk.failNextSaveForTesting(of: Self.outboxFile, .after, thenUnreadable: true)
        let answer = await manager.sendUpdateNoticeOnce(uncertain)
        let dark = link.snapshot()
        disk.setUnreadableForTesting(Self.outboxFile, false)
        link.tickForTesting()
        let shown = await transportEventually(10) { old.reports.shown.contains { $0.text == uncertain.text } }
        await transportPause(0.25)
        let actual = old.reports.shown.dropFirst(start).map { Data($0.text.utf8) }
        let expected = ((base ?? texts) + [uncertain.text]).map { Data($0.utf8) }
        log.check("old channel bytes and no ambiguous replay, mixed=\(ui != nil)",
                  shown && answer == .ambiguous && !dark.undetermined && dark.heldSends == 0 && actual == expected)
        return texts
    }

    private func managedNotices(_ manager: ConversationManager, report: HostReport) throws {
        typealias Notice = UpdateNoticeSelftest
        let paths = Notice.tempPaths("managed-parity")
        defer { Notice.cleanup(paths) }
        let net = Notice.FakeNet()
        var deps = Notice.deps(paths, net)
        deps.destination = { manager.releaseDestination(managed: true) }
        let notices = UpdateNoticeService(deps: deps)
        for kind in [AttemptRecord.Kind.release, .reminder] {
            try observeRelease(kind, on: notices, net: net)
            guard let item = notices.consumeNext(), let id = item.hostID else { throw ExitCode(1) }
            let ack = HostReport(generation: report.generation, adoption_id: report.adoption_id,
                                 launch: .current, updater: "ok", host_api_max: 1,
                                 app: report.app, steps: [], notices_acked: [id])
            try UpdateNoticeService.receiveHostReport(ack, now: Int(net.now.timeIntervalSince1970), paths: paths)
            log.check("managed \(kind) goes only to the starter", item.kind == kind && item.channelKind == "host"
                      && item.phones == nil && item.text.isEmpty && UpdateNoticeStore.snapshot(paths).1?.attempt(kind) == nil)
        }
    }

    private func parityCommands(_ manager: ConversationManager, old: TransportPhone, ui: TransportPhone,
                                time: UpgradeIntentSelftest.Clock, progress: [String], back: String) async throws {
        let telegram = addTelegram(manager)
        // The intent-specific strings did not exist in 0.2.83. Compare
        // them through the original chat transport with the same address.
        let base = ConversationManager()
        let channel = SVRecordingChannel(kind: .phone)
        base._svRegisterChannel(channel)
        manager.noteUserActivity(on: appChat)
        let version = "9.9.21"
        let store = UpgradeIntentStore.live
        // Ordinary replies belong to their command. A terminal capture
        // carries no messaging address. Telegram carries its own chat.
        guard !CoordinationMode.active else { throw ExitCode(1) }
        UpgradeService.checkOverrideForTesting = {
            .available(.init(version: version, sequence: 999, url: "https://invalid.example/test", sha256: "00", size: 1))
        }
        UpgradeService.installOverrideForTesting = { _ in throw UpgradeService.UpgradeError(message: "fixture failure") }
        let start = old.reports.shown.count
        let terminal = await manager.handleTerminalCommand("/upgrade") ?? []
        let terminalRecord = store.read(now: time.now).value?.records.first { $0.ordinaryOrigin == .terminal }
        time.now += 1
        await manager.inTelegramReplyScope { _ = await manager.handleControlCommandIfNeeded("/upgrade") }
        await manager.upgradeCoordinatorTask?.value
        let telegramRecord = store.read(now: time.now).value?.records.first { $0.ordinaryOrigin == .telegram }
        log.check("ordinary progress and outcome stay on each command surface",
                  terminal.contains(progress[0]) && telegram.delivered.contains(progress[0])
                    && terminal.last == "✖ Update failed: fixture failure" && telegram.delivered.last == terminal.last
                    && terminalRecord?.cli?.outcome == "unknown_outcome" && telegramRecord?.cli?.outcome == "unknown_outcome"
                    && manager.ambientAddress == appChat && old.reports.shown.count == start)
        let owner = try InstanceLease.acquire(label: "phone-update-parity").get()
        defer { manager.upgradeOwner = nil; owner.release() }
        manager.upgradeOwner = owner
        guard let phones = manager.releaseDestination(managed: false).phones, let first = phones.first,
              let epoch = store.read(now: time.now).value?.epoch else { throw ExitCode(1) }
        let parent = HostPeer.Parent(pid: 7, seconds: 12345, micros: 123)
        var host = HostContractLab.hostedState()
        host.features.insert("unified_updates")
        host.parent = parent
        HostContext.setForTesting(host)
        let isolated = HostUpdates(currentParent: { parent })
        let receiver = UpgradeIntentStore(root: store.root, hostUpdates: isolated)
        let tokenKey = KeychainHelper.telegramBotTokenKey, chatKey = KeychainHelper.telegramChatIdKey
        let previous = KeychainHelper.loadSnapshot()
        let override = TelegramBotService.transportOverrideForTesting
        defer {
            TelegramBotService.transportOverrideForTesting = override
            try? KeychainHelper.saveBatch([tokenKey: previous[tokenKey], chatKey: previous[chatKey]])
        }
        let bot = "123456:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        try KeychainHelper.saveBatch([tokenKey: bot, chatKey: telegramAddress.chatId])
        await manager.telegramService.configure(token: bot)
        TelegramBotService.transportOverrideForTesting = { request in
            let data = Data(#"{"ok":true,"result":{"message_id":1,"date":123,"chat":{"id":456,"type":"private"}}}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        for managed in [false, true] {
            if managed {
                let offer = HostReport.Offer(offer_id: "A", version: "2", sequence: 2, host_api: 1)
                try receiver.accept(.init(generation: epoch.generation, adoption_id: UpgradeIntentSelftest.testAdoptionID,
                    launch: .current, updater: "ok", host_api_max: 1,
                    app: .init(version: "1", sequence: 1, offer: offer, checked_at: time.now, check: "ok"),
                    steps: [], notices_acked: []), now: time.now)
            }
            let route = manager.releaseDestination(managed: isolated.current.managed)
            log.check("latest phone availability routing managed=\(managed)",
                      route.channelKind == (managed ? "host" : "phone") && (managed ? route.phones == nil : route.phones == phones))
            if let report = isolated.current.report {
                try managedNotices(manager, report: report)
            }
            let chat = UpgradeAuthority.telegram(bot: 123456, chat: Int64(telegramAddress.chatId)!)
            for authority in [first, .terminal, chat] {
                time.now += 1
                let before = old.reports.shown.count
                var expected: [String] = []
                if !managed && authority != first {
                    let address = authority == chat ? telegramAddress : ConversationManager.appChannelAddress
                    let carried = manager.restartChannel(carrying: address)
                    UpgradeService.writeRestartMarker(version: version, channel: carried)
                    guard let marker = UpgradeService.consumeRestartMarker() else { throw ExitCode(1) }
                    await manager.announceUpgradeCompletion(version: marker.version, channel: marker.channel)
                    if authority == chat { log.check("Telegram restart keeps original bytes", telegram.delivered.last == back) }
                    else { expected = [back] }
                } else {
                    let id = epoch.issue(now: time.now)
                    var intent = try manager.admitCommandUpgrade(store: receiver, now: time.now, generation: epoch.generation,
                        id: id, authority: authority, token: nil, managed: managed).intent
                    guard intent.cliReady, (intent.app != nil) == managed else { throw ExitCode(1) }
                    for line in progress { await manager.sendUpgradeProgress(line, for: intent, step: .cli) }
                    intent.finish(.done, code: "done", now: time.now)
                    if managed {
                        let request = UpgradeIntent.Authorization(id: id, step_gen: 1, offer_id: "A", claim: "claim",
                                                                 txn: "transaction", generation: epoch.generation)
                        guard intent.authorizeApp(request, host: isolated.current, now: time.now) == nil else { throw ExitCode(1) }
                        intent.endApp(.done, "done", now: time.now)
                    }
                    try receiver.withFiles { try $0.save(intent) }
                    manager.scheduleUpgradeResults(try receiver.startup(now: time.now))
                    await manager.upgradeDelivery?.value
                    if authority == first {
                        let count = channel.delivered.count
                        for line in progress + ["Briglia’s engine is updated, back online.", intent.line] {
                            try await base.sendText(line, to: appChat)
                        }
                        expected = Array(channel.delivered.dropFirst(count))
                        log.check("reference chat has progress, restart and final", expected.count == progress.count + 2)
                    } else if authority == .terminal { expected = [back] }
                    else {
                        let deliveries = receiver.read(now: time.now).value?.find(id)?.deliveries ?? []
                        log.check("managed Telegram restart and outcome stay in Telegram",
                                  deliveries.count == 2 && deliveries.allSatisfy { $0.destination == chat && $0.state == .delivered })
                    }
                }
                let arrived = await transportEventually(8) { old.reports.shown.count >= before + expected.count }
                await transportPause(0.15)
                let actual = old.reports.shown.dropFirst(before).map { Data($0.text.utf8) }
                log.check("old phone parity for \(authority.origin), managed=\(managed)",
                          arrived && actual == expected.map { Data($0.utf8) } && manager.ambientAddress == appChat)
            }
        }
    }
}
