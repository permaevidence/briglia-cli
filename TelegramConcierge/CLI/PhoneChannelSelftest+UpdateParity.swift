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
            try await parityControlReplies(manager, old: old, ui: ui, time: time)
        } catch { log.check("paired update parity fixture", false, "\(error)") }
    }

    /// Keep the round-5 chat comparison above intact. From here on each
    /// numbered item shown must be exactly one requested S8 result.
    private func parityControlReplies(_ manager: ConversationManager, old: TransportPhone, ui: TransportPhone,
                                      time: UpgradeIntentSelftest.Clock) async throws {
        let store = UpgradeIntentStore.live
        let setting = UpdateNoticeStore.Paths.live.setting
        guard setting.path.contains(PhoneChannelSelftest.rootPrefix), manager.upgradeOwner == nil,
              case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
        HostContext.setForTesting(nil)
        time.prepare(manager)
        let telegram = addTelegram(manager)
        let prior = FileManager.default.fileExists(atPath: setting.path) ? try Data(contentsOf: setting) : nil
        defer {
            if let prior { _ = try? PrivateStorage.writeAtomically(prior, to: setting) }
            else { try? FileManager.default.removeItem(at: setting) }
            manager.resumeAdmission()
        }
        func bytes(_ lines: [String]) -> [Data] { lines.map { Data($0.utf8) } }
        func onTelegram(_ line: String) async -> [String] {
            let start = telegram.delivered.count
            await manager.inTelegramReplyScope { _ = await manager.handleControlCommandIfNeeded(line) }
            return Array(telegram.delivered.dropFirst(start))
        }
        func card(_ phone: TransportPhone, _ id: String) async throws -> LinkJSON {
            await sgStateGet(phone, id, ["status"])
            let state = await sgAwaitState(phone, id)
            guard let status = state?.value("sections")?.member("status"),
                  status.member("update")?.stringValue != nil, let updates = status.member("updates") else { throw ExitCode(1) }
            return updates
        }
        let stopped = ["I'm not doing anything at the moment."]
        let cancelled = "The waiting engine update was cancelled."
        let available = ["Briglia 9.9.21 is available."]
        for (build, phone, capable) in [(6, old, false), (7, ui, true)] {
            let start = phone.reports.shown.count
            var ids: [String] = []
            @discardableResult
            func request(_ line: String, id: String? = nil, code: String = "done", ok: Bool = true,
                         expected: [String]? = nil) async throws -> [String] {
                let key = id ?? "control-\(build)-\(ids.count)"
                ids.append(key)
                if line == "/stop" { await sgStop(phone, key) }
                else { await sgCommand(phone, key, line) }
                guard let result = await sgAwaitResult(phone, key) else { throw ExitCode(1) }
                log.check("build \(build) \(line) settles \(code)", result.code == code && result.ok == ok, "\(result)")
                if let expected {
                    log.check("build \(build) \(line) reply bytes", bytes(result.lines) == bytes(expected), "\(result)")
                }
                return result.lines
            }
            func update(_ lines: [String]) -> [String] { capable ? [] : lines }
            for enabled in [false, true] {
                let line = enabled ? "/upgradecheck on" : "/upgradecheck off"
                let expected = [enabled ? ConversationManager.upgradeCheckOnText : ConversationManager.upgradeCheckOffText]
                try await request(line, expected: update(expected))
                log.check("build \(build) \(line) still writes", UpdateNoticeStore.snapshot().0.enabled == enabled)
                let terminal = await manager.handleTerminalCommand(line)
                let chat = await onTelegram(line)
                log.check("\(line) terminal and Telegram bytes", terminal.map(bytes) == bytes(expected) && bytes(chat) == bytes(expected))
            }
            let detail = await manager.handleTerminalCommand("/upgradecheck") ?? []
            let chat = await onTelegram("/upgradecheck")
            log.check("check detail reference", detail.joined().contains("/upgradecheck on|off") && bytes(chat) == bytes(detail))
            try await request("/upgradecheck", expected: update(detail))
            try await request("/upgradecheck status", code: "bad_argument", ok: false, expected: [])
            try await request("/upgrade check", expected: update(available))
            let terminalCheck = await manager.handleTerminalCommand("/upgrade check")
            let telegramCheck = await onTelegram("/upgrade check")
            log.check("manual check terminal and Telegram bytes", terminalCheck.map(bytes) == bytes(available)
                      && bytes(telegramCheck) == bytes(available))

            time.now += 1
            let bare = try await request("/upgrade")
            guard let active = store.read(now: time.now).value?.active, active.cli?.state == .waiting else { throw ExitCode(1) }
            func waiting(_ id: String) -> String {
                "Engine update \(id) is waiting. Will finish when \(AssistantName.current()) is free. /upgrade cancel \(id)"
            }
            let progress = [waiting(active.id)]
            log.check("build \(build) bare admission bytes", bytes(bare) == bytes(update(progress)))
            try await request("/upgrade get \(active.id)", code: "bad_argument", ok: false, expected: [])
            try await request("/upgrade status", expected: update(progress))
            let terminalStatus = await manager.handleTerminalCommand("/upgrade status")
            let telegramStatus = await onTelegram("/upgrade status")
            log.check("waiting status terminal and Telegram bytes", terminalStatus.map(bytes) == bytes(progress)
                      && bytes(telegramStatus) == bytes(progress))

            // /status is reachable through command only while parked.
            manager.pauseAdmission()
            let statusID = "status-\(build)"
            ids.append(statusID)
            try await parityStatus(manager, phone: phone, capable: capable, id: statusID, active: active, telegram: telegram)
            try await request("/stop", expected: stopped + update([cancelled]))
            manager.resumeAdmission()
            let after = try await card(ui, "after-stop-\(build)")
            let settled = after.member("settled")
            let step = settled?.member("steps")?.arrayValue?.first
            log.check("build \(build) Stop leaves the cancellation on the build-7 card",
                      after.member("active") == .null && settled?.member("id") == .string(active.id)
                        && settled?.member("origin") == .string("phone") && settled?.member("outcome") == .string("cancelled")
                        && step?.member("state") == .string("cancelled") && step?.member("outcome") == .string("cancelled_stop"))

            guard let token = after.member("token")?.stringValue, let issued = after.member("upgrade_token")?.stringValue,
                  let epoch = store.read(now: time.now).value?.epoch else { throw ExitCode(1) }
            let stale = token == "aaaaaaaaaaaaaaaa" ? "bbbbbbbbbbbbbbbb" : "aaaaaaaaaaaaaaaa"
            try await request("/upgrade all \(stale)", id: epoch.issue(now: time.now), code: "superseded", ok: false,
                              expected: update(["Briglia’s update changed. Look again. (superseded)"]))
            time.now += 1
            try await request("/upgrade all \(token)", id: issued, expected: update([waiting(issued)]))
            log.check("build \(build) selected intent is active", store.read(now: time.now).value?.active?.id == issued)
            try await request("/upgrade cancel \(issued)", expected: update(["Engine update \(issued) — cancelled_user"]))
            log.check("build \(build) named cancellation persisted",
                      store.read(now: time.now).value?.find(issued)?.cli?.outcome == "cancelled_user")
            time.now += 1
            let next = epoch.issue(now: time.now)
            try await request("/upgrade all \(token)", id: next, expected: update([waiting(next)]))
            try await request("/upgrade cancel", expected: update(["Engine update \(next) — cancelled_user"]))
            log.check("build \(build) unqualified cancellation persisted",
                      store.read(now: time.now).value?.find(next)?.cli?.outcome == "cancelled_user")
            try await request("/upgrade cancel", expected: update(["No update is in progress."]))
            try await request("/upgrade cancel \(epoch.issue(now: time.now))", code: "unknown", ok: false,
                              expected: update(["Update request refused (unknown)."]))

            time.now += 1
            let uncertain = epoch.issue(now: time.now)
            do {
                let previous = HostDir.failReplaceFlushForTesting
                defer { HostDir.failReplaceFlushForTesting = previous }
                HostDir.failReplaceFlushForTesting = { $0 == uncertain + ".json" }
                try await request("/upgrade all \(token)", id: uncertain, code: "uncertain",
                                  expected: update(["Update request \(uncertain) is uncertain. Look at Status › Update in a moment."]))
            }
            let visible = try await card(phone, "visible-\(build)")
            log.check("build \(build) uncertain admission still visible", visible.member("active")?.member("id") == .string(uncertain))
            // Both the coordinator and the waiting intent contribute to
            // the same appended Stop line. Both must still be cancelled.
            do {
                manager.upgradeStarting = true
                defer { manager.upgradeStarting = false; manager.upgradeCancelFlag.reset() }
                try await request("/upgrade", expected: update(["An update is already running.\nJoined the waiting update. " + waiting(uncertain)]))
                try await request("/stop", expected: stopped + update(["The update that was running was cancelled.\n" + cancelled]))
                log.check("build \(build) Stop cancels both", manager.upgradeCancelFlag.value
                          && store.read(now: time.now).value?.find(uncertain)?.cli?.outcome == "cancelled_stop")
            }
            let ordinary = await manager.handleTerminalCommand("/keepsummaries") ?? []
            log.check("non-update command has a reply", !ordinary.isEmpty)
            try await request("/keepsummaries", expected: ordinary)
            let gate = manager.settingsWriter.gate
            guard let held = await gate.acquire() else { throw ExitCode(1) }
            let key = "writer-\(build)"
            ids.append(key)
            await sgCommand(phone, key, "/freesearch off")
            let queued = await transportEventually(8) { gate.queued > 0 }
            manager.pauseAdmission()
            gate.release(held)
            let refused = await sgAwaitResult(phone, key)
            manager.resumeAdmission()
            log.check("build \(build) writer closed for upgrade", queued && refused?.code == "done" && refused?.ok == true
                      && refused.map { bytes($0.lines) } == bytes(update([ConversationManager.updatingRefusal])))
            await transportPause(0.25)
            let replies = sgResults(phone).filter { ids.contains($0.id) }
            log.check("build \(build) one result per control and no extra chat",
                      replies.map(\.id) == ids && phone.reports.shown.count == start + ids.count)
        }
        try await paritySecurityStatus(manager, old: old, ui: ui, telegram: telegram)
        for terminal in [true, false] {
            time.now += 1
            guard let epoch = store.read(now: time.now).value?.epoch,
                  let admitted = try store.admit(now: time.now, generation: epoch.generation, id: epoch.issue(now: time.now),
                                                authority: .terminal, token: nil),
                  admitted.intent.cli?.state == .waiting else { throw ExitCode(1) }
            let lines: [String]
            if terminal { lines = await manager.handleTerminalCommand("/stop") ?? [] }
            else { lines = await onTelegram("/stop") }
            log.check("Stop keeps cancellation bytes, terminal=\(terminal)", bytes(lines) == bytes(stopped + [cancelled]))
        }
        await parityRouteRefusal(manager, old: old, ui: ui)
    }

    private func parityStatus(_ manager: ConversationManager, phone: TransportPhone, capable: Bool, id: String,
                              active: UpgradeIntent, telegram: SVRecordingChannel) async throws {
        let paths = AssistantRegistry.Paths.live
        guard paths.root.path.contains(PhoneChannelSelftest.rootPrefix), !AssistantRegistry.exists(paths) else { throw ExitCode(1) }
        let doc = AssistantRegistry.Document(version: 1, records: [
            AssistantRegistry.newRecord(name: "default", displayName: "Bree"),
            AssistantRegistry.newRecord(name: "work", displayName: "Work")
        ])
        try AssistantRegistry.withLock(paths) { $0 = doc }
        defer { try? FileManager.default.removeItem(at: paths.registry) }
        let barrierPath = UpgradeBarrier.Paths.live.barrier
        guard barrierPath.path.contains(PhoneChannelSelftest.rootPrefix), UpgradeBarrier.current() == nil else { throw ExitCode(1) }
        var barrier = UpgradeBarrier.Record(id: "test", state: .closed, targetVersion: "9.9.21", targetSequence: 999,
            openedAt: Date(timeIntervalSinceNow: -3600), coordinator: .init(lease: "", pid: 1, processStartTime: ""),
            participants: [], committedBinarySHA256: nil, reason: nil, notRestarted: ["work"],
            closedAt: Date(timeIntervalSinceNow: -UpgradeBarrier.missedRestartGrace - 1))
        try UpgradeBarrier.writeBarrier(barrier)
        defer { try? FileManager.default.removeItem(at: barrierPath) }
        guard let missed = UpgradeBarrier.notRestartedStatusLine() else { throw ExitCode(1) }
        #if os(macOS)
        let registered = PackStatusHooks.all.contains { $0.id == MacAppStatus.hookId }
        if !registered { MacAppStatus.register() }
        let previous = MacAppInstallOwner.memoryFailure(.libreoffice)
        let failure = PackFailureReport(pack: "libreoffice", step: .download, cause: .briglia_update_required,
                                        userAction: "This Briglia's LibreOffice is no longer safe; update Briglia.")
        MacAppInstallOwner.publishMemory(.libreoffice, (failure, Date(timeIntervalSinceNow: 600)))
        defer {
            MacAppInstallOwner.publishMemory(.libreoffice, previous)
            if !registered { PackStatusHooks.unregister(MacAppStatus.hookId) }
        }
        #endif
        // An earlier paused /status can already have warmed the shared cache.
        // Run the same Ubuntu Touch probe in an empty cache for this comparison.
        let hostCache = SecurityStatusCache()
        let ready = await transportEventually(8) {
            hostCache.hostReport(probe: {
                SecurityStatusSelftest.fake(ut: true, recorder: .init())
            }) != nil
        }
        guard ready, let report = hostCache.hostReport() else { throw ExitCode(1) }
        let priorInputs = SecurityStatusCache.shared.statusInputsForTesting
        SecurityStatusCache.shared.statusInputsForTesting = .init(host: report)
        defer { SecurityStatusCache.shared.statusInputsForTesting = priorInputs }
        let terminal = await manager.handleTerminalCommand("/status") ?? []
        let start = telegram.delivered.count
        await manager.inTelegramReplyScope { _ = await manager.handleControlCommandIfNeeded("/status") }
        let chat = telegram.delivered.dropFirst(start)
        let reference = terminal.map { Data($0.utf8) }
        let notice = "Computer-wide update and security notices are sent by this assistant."
        let full = terminal.joined()
        log.check("terminal and Telegram keep release, intent and assistant notice", !reference.isEmpty
                  && chat.map { Data($0.utf8) } == reference && full.contains("(release ")
                  && full.contains(active.line) && full.contains(notice) && full.contains(missed))
        await sgCommand(phone, id, "/status")
        guard let reply = await sgAwaitResult(phone, id) else { throw ExitCode(1) }
        let text = reply.lines.joined()
        log.check("\(id) status keeps activity and component health", reply.ok && reply.code == "done"
                  && text.contains("Idle.") && text.contains("🛡️ Security") && text.contains("Work stopped"))
        if capable {
            log.check("\(id) no release, check, intent or notice", !text.contains("(release ") && !text.contains(active.id)
                      && !text.contains("update check") && !text.contains("/upgrade") && !text.contains(notice)
                      && !text.contains(missed))
            log.check("\(id) keeps Ubuntu Touch OS guidance and attention reason",
                      text.contains("system updates come through") && text.contains("Ubuntu Touch status unknown"))
        } else {
            log.check("\(id) legacy status bytes", reply.lines.map { Data($0.utf8) } == reference)
        }
        #if os(macOS)
        log.check("\(id) keeps the install warning", full.contains("; update Briglia.")
                  && text.contains("; update Briglia.") == !capable
                  && (!capable || text.contains("below the safe minimum")))
        #endif
        let stateID = id + "-assistants"
        await sgStateGet(phone, stateID, ["assistants"])
        let state = await sgAwaitState(phone, stateID)
        let lines = state?.value("sections")?.member("assistants")?.member("lines")?.arrayValue?.compactMap(\.stringValue)
        let original = manager.multiAssistantStatusLines()
        let expected = capable ? original.filter { $0 != notice && $0 != missed } : original
        log.check("\(id) assistants section bytes", original.contains(notice)
                  && lines?.map { Data($0.utf8) } == expected.map { Data($0.utf8) })

        barrier.state = .open
        let multi = ConversationManager.multiAssistantStatusLines(doc: doc, me: "default", waitingFor: ["Work"],
            barrier: barrier, ctx: nil, chatgptScope: nil, includeUpdates: !capable, running: { _ in false })
        let base = ["Assistant: Bree (profile default) · others: Work stopped"]
        log.check("\(id) coordinator progress and notice", multi == base + (capable ? [] : [
            "Updating to 9.9.21: waiting for Work (/upgrade cancel stops waiting)", notice
        ]))
    }

    private func paritySecurityStatus(_ manager: ConversationManager, old: TransportPhone, ui: TransportPhone,
                                      telegram: SVRecordingChannel) async throws {
        let cache = SecurityStatusCache.shared
        let previous = cache.statusInputsForTesting
        manager.pauseAdmission()
        defer {
            cache.statusInputsForTesting = previous
            manager.resumeAdmission()
        }
        let now = SecurityStatusSelftest.now
        let host = SecurityStatus.hostReport(SecurityStatusSelftest.aptMachine(
            listsAge: 3600, status: 0, output: SecurityStatusSelftest.ubuntuSim, rec: .init()))
        let advisory = "tool advisories: 1 with known issues, 0 none known, 0 unknown (checked 1 min ago)"
        let issue = "ffmpeg 5.1 has a known security problem (CVE-2099-0001)"
        let offer = "Briglia 9.9.21 and Briglia for Mac 9.9.22 are available. Send /upgrade to install."
        let releaseReason = "release information inconsistent"
        let lastNotice = "last update notice: sent"
        let tools = LocalToolsText.Status(part: advisory, reasons: [.init(en: issue, it: issue)], details: [])
        let update = UpdateNoticeText.Status(part: offer, reasons: [.init(en: releaseReason, it: releaseReason)],
                                             details: [], lastNotice: lastNotice)
        func securityLines(_ lines: [String]) -> [Data] {
            lines.joined(separator: "\n").split(separator: "\n").filter { $0.hasPrefix("🛡️ Security") }.map { Data($0.utf8) }
        }
        for checking in [false, true] {
            let id = checking ? "security-checking" : "security-pending"
            cache.statusInputsForTesting = .init(
                host: checking ? nil : host, components: [.init(name: "Node.js", state: .pinned, detail: "")], now: now,
                binary: .init(version: "9.9.20", sequence: 998, floor: 999, trustUnreadable: false),
                update: update, tools: tools)
            let os = checking ? "OS updates: checking… (ask again in a moment, or run `briglia doctor`)"
                              : "apt: 2 updates pending, 1 security (as of 1 h ago)"
            let osReason = checking ? "" : "; apt security updates pending"
            let binaryReason = "a newer signed Briglia release was seen (sequence 999) — send /upgrade"
            let parts = "1 pinned · \(advisory) · \(os)"
            let head = "🛡️ Security — needs attention ("
            let legacy = head + "\(releaseReason); \(issue); \(binaryReason)\(osReason)"
                + "): Briglia 9.9.20 (release 998) · \(offer) · \(lastNotice) · \(parts)"
            let retained = head + "\(issue)\(osReason)): \(parts)"

            let terminal = await manager.handleTerminalCommand("/status") ?? []
            let start = telegram.delivered.count
            await manager.inTelegramReplyScope { _ = await manager.handleControlCommandIfNeeded("/status") }
            let reference = terminal.map { Data($0.utf8) }
            log.check("\(id) terminal and Telegram keep release and security bytes",
                      securityLines(terminal) == [Data(legacy.utf8)]
                      && telegram.delivered.dropFirst(start).map { Data($0.utf8) } == reference)
            await sgCommand(old, id + "-6", "/status")
            guard let before = await sgAwaitResult(old, id + "-6") else { throw ExitCode(1) }
            await sgCommand(ui, id + "-7", "/status")
            guard let after = await sgAwaitResult(ui, id + "-7") else { throw ExitCode(1) }
            log.check("\(id) build 6 matches terminal", before.ok && before.code == "done"
                      && before.lines.map { Data($0.utf8) } == reference)
            let text = after.lines.joined()
            log.check("\(id) build 7 keeps OS, advisory and attention bytes without release text",
                      after.ok && after.code == "done" && securityLines(after.lines) == [Data(retained.utf8)]
                      && !text.contains("9.9.21") && !text.contains("9.9.22") && !text.contains("/upgrade"))
        }
    }

    private func parityRouteRefusal(_ manager: ConversationManager, old: TransportPhone, ui: TransportPhone) async {
        let saved = KeychainHelper.loadSnapshot()
        let environment = PhoneRoutes.environmentForTesting
        defer { PhoneRoutes.environmentForTesting = environment }
        PhoneRoutes.environmentForTesting = { env in
            env.probe = { _ in ["ok": true] }
            env.openRouterHosts = { _, _ in .success([]) }
        }
        await sgSaveOpenRouter(model: "x-ai/grok-5-fast", activate: true)
        let gate = manager.settingsWriter.gate
        let cases: [(String, TransportPhone, [String])] = [
            ("route-old", old, [ConversationManager.updatingRefusal]), ("route-ui", ui, [])
        ]
        for (id, phone, expected) in cases {
            guard let token = await gate.acquire() else { log.check("route writer acquired", false); break }
            await sgRoute(phone, id, [.init("effort", .string("low"))])
            let queued = await transportEventually(8) { gate.queued > 0 }
            manager.pauseAdmission()
            gate.release(token)
            let result = await sgAwaitResult(phone, id)
            manager.resumeAdmission()
            log.check("\(id) route refused when update closes writer", queued && result?.code == "refused" && result?.ok == false
                      && result?.lines.map { Data($0.utf8) } == expected.map { Data($0.utf8) }, "\(String(describing: result))")
        }
        await sgRestore(saved)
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
