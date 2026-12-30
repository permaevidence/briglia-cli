import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S8 groups of `__phone-channel-selftest` (plan §3.8, the S8 row of
// §14.1): the phone's typed requests over the real `ConversationManager`, a
// simulated phone on a loopback relay. No model is asked for anything a
// request does; no test reaches a provider (the route groups give the menu
// fake probes and host listings).
//
// `manager-settings`: `state_get` → `state` (read-only), `command` (the
//   closed table, its argument grammar, captured replies, addressed to the
//   asking phone), `stop`, a later `stop` admitted while an earlier request
//   still runs, the `state_changed` hint.
// `manager-routes`: `route_set` refused on a stale or malformed basis,
//   staged while a turn runs and applied at idle, the Telegram command's
//   effort repair on a model change, the menu's host-pin handling.

/// A `result` a phone was shown.
struct SGResult: Equatable {
    var id: String
    var ok: Bool
    var code: String
    var lines: [String]
}

extension PhoneManagerLab {
    // MARK: Helpers

    func sgResults(_ phone: TransportPhone) -> [SGResult] {
        phone.reports.shown.compactMap { entry in
            guard let message = try? ControlMessage(content: entry.text), message.type == .result else { return nil }
            return SGResult(id: message.text("id") ?? "", ok: message.flag("ok") ?? false, code: message.text("code") ?? "",
                            lines: message.value("lines")?.arrayValue?.compactMap(\.stringValue) ?? [])
        }
    }

    /// The unnumbered control messages a phone was handed (`state`,
    /// `state_changed`, `status`).
    func sgNotices(_ phone: TransportPhone) -> [ControlMessage] {
        phone.reports.reports.compactMap {
            guard case .notice(let text) = $0 else { return nil }
            return try? ControlMessage(content: text)
        }
    }

    func sgAwaitResult(_ phone: TransportPhone, _ id: String, _ seconds: Double = 25) async -> SGResult? {
        var found: SGResult?
        _ = await transportEventually(seconds) {
            found = self.sgResults(phone).first { $0.id == id }
            return found != nil
        }
        return found
    }

    func sgAwaitState(_ phone: TransportPhone, _ id: String, _ seconds: Double = 20) async -> ControlMessage? {
        var found: ControlMessage?
        _ = await transportEventually(seconds) {
            found = self.sgNotices(phone).first { $0.type == .state && $0.text("id") == id }
            return found != nil
        }
        return found
    }

    func sgCommand(_ phone: TransportPhone, _ id: String, _ line: String) async {
        guard let message = try? ControlMessage(.command, [.init("id", .string(id)), .init("line", .string(line))]) else { return }
        _ = try? await phone.simulator.request(message)
    }

    func sgStop(_ phone: TransportPhone, _ id: String) async {
        guard let message = try? ControlMessage(.stop, [.init("id", .string(id))]) else { return }
        _ = try? await phone.simulator.request(message)
    }

    func sgStateGet(_ phone: TransportPhone, _ id: String, _ sections: [String]) async {
        guard let message = try? ControlMessage(.stateGet, [
            .init("id", .string(id)), .init("sections", .array(sections.map { .string($0) })),
        ]) else { return }
        _ = try? await phone.simulator.request(message)
    }

    /// A `route_set` with one change and the given basis (nil: the route as
    /// it is stored now).
    func sgRoute(_ phone: TransportPhone, _ id: String, _ change: [LinkJSON.Member], expect: LinkJSON? = nil) async {
        guard let message = try? ControlMessage(.routeSet, [.init("id", .string(id))] + change
            + [.init("expect", expect ?? PhoneRoute.current().json)]) else { return }
        _ = try? await phone.simulator.request(message)
    }

    /// What a request must not touch: the conversation, the queue, the
    /// waiting settings, the secret store, this process's preference domain
    /// and the model.
    func sgFootprint(_ manager: ConversationManager) -> String {
        func bytes(_ name: String) -> String {
            (try? Data(contentsOf: StoragePaths.dataRoot.appendingPathComponent(name))).map { "\($0.count):\($0.hashValue)" } ?? "absent"
        }
        let secrets = KeychainHelper.loadSnapshot().sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "|")
        // (Codex round 1: the preference VALUES of this process's private
        // domain, and the waiting settings' bytes, not names and a length.)
        let domain = Prefs.store.dictionaryRepresentation()
        let prefs = domain.keys.sorted().map { key in "\(key)=\(String(describing: domain[key] ?? "nil"))" }.joined(separator: "|")
        let pending = (try? Data(contentsOf: SettingsPendingStore.url))?.base64EncodedString() ?? "none"
        return [bytes("conversation.json"), bytes("pending_midturn.json"), SettingsPendingStore.url.path,
                PhoneRoute.digest(pending), PhoneRoute.digest(secrets), PhoneRoute.digest(prefs),
                "\(requests)", "\(manager._testMessages.count)"].joined(separator: " ")
    }

    // MARK: manager-settings

    func s8Settings() async {
        let manager = await fresh()
        let store = UpgradeIntentStore.live
        let at = UpgradeIntentSelftest.instant
        guard let previous = try? store.startup(now: at).epoch.issue(now: at),
              case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else {
            log.check("SG0 prepare previous update generation", false); return
        }
        guard let phone = await pair(manager) else { log.check("SG0 a phone paired", false); return }
        let telegram = addTelegram(manager)
        await sgStateRead(manager, phone, telegram)
        await sgTable(manager, phone)
        await sgRuns(manager, phone)
        await sgShowMore(manager, phone, telegram)
        await sgLaterStop(manager, phone)
        await sgStopTurn(manager, phone, telegram)
        await sgUpgrade(manager, phone, prior: previous)
        await sgStopOrder()
        await sgTwoPhones()
        await updateRouting()
        await updateParity()
    }

    private func sgUpgrade(_ manager: ConversationManager, _ phone: TransportPhone, prior: String) async {
        let clock = UpgradeIntentSelftest.Clock()
        clock.prepare(manager)
        defer { ConversationManager.upgradeFetchForTesting = nil }
        await sgCommand(phone, "sg-update-check", "/upgrade check")
        let check = await sgAwaitResult(phone, "sg-update-check")
        await sgStateGet(phone, "sg-update-card", ["status"])
        let state = await sgAwaitState(phone, "sg-update-card")
        let card = state?.value("sections")?.member("status")?.member("updates")
        guard let token = card?.member("token")?.stringValue, let issued = card?.member("upgrade_token")?.stringValue,
              let epoch = UpgradeIntentStore.live.read(now: clock.now).value?.epoch else {
            log.check("SGU1 selection and admission tokens", false); return
        }
        let wrong = token == "aaaaaaaaaaaaaaaa" ? "bbbbbbbbbbbbbbbb" : "aaaaaaaaaaaaaaaa"
        let staleID = epoch.issue(now: clock.now)
        await sgCommand(phone, staleID, "/upgrade all \(wrong)")
        let stale = await sgAwaitResult(phone, staleID)
        log.check("SGU1 explicit check and a changed selection refused",
                  check?.lines.joined().contains("9.9.21") == true && stale?.lines.joined().contains("superseded") == true
                    && manager.activeUpgradeLine == nil)
        log.check("SGU codes: check and superseded", check?.ok == true && check?.code == "done"
                  && stale?.ok == false && stale?.code == "superseded")
        let forged = String(issued.dropLast()) + (issued.last == "a" ? "b" : "a")
        for (reason, id) in [("invalid", forged), ("expired", epoch.issue(now: clock.now - 86400)), ("previous generation", prior)] {
            await sgCommand(phone, id, "/upgrade all \(token)")
            let refused = await sgAwaitResult(phone, id)
            log.check("SGU invalid token code", refused?.ok == false && refused?.code == "invalid_token")
            log.check("SGU1a \(reason) admission id refused through S8",
                      refused?.lines.joined().contains("invalid_token") == true && manager.activeUpgradeLine == nil)
        }
        await sgCommand(phone, issued, "/upgrade all \(token)")
        let reply = await sgAwaitResult(phone, issued)
        guard let active = UpgradeIntentStore.live.read(now: clock.now).value?.active else {
            log.check("SGU2 phone update admitted", false); return
        }
        await sgCommand(phone, "sg-update-cancel", "/upgrade cancel \(active.id)")
        let cancelled = await sgAwaitResult(phone, "sg-update-cancel")
        log.check("SGU codes: selected update and cancellation",
                  reply?.ok == true && reply?.code == "done" && cancelled?.ok == true && cancelled?.code == "done")
        log.check("SGU2 displayed engine only, durable phone grant, cancel by displayed id",
                  active.id == issued && reply?.lines.joined().contains("waiting") == true && active.steps.map(\.kind) == [.cli]
                    && active.grants.first?.authority.origin == "phone" && active.grants.first?.authority.validity() == .valid
                    && cancelled?.lines.joined().contains("cancelled") == true && manager.activeUpgradeLine == nil)
        // A separate receipt stream forces the spent id through admission.
        guard let second = await pair(manager) else { log.check("SGU3 second phone", false); return }
        await sgCommand(second, issued, "/upgrade all \(token)")
        let replay = await sgAwaitResult(second, issued)
        let records = UpgradeIntentStore.live.read(now: clock.now).value?.records
        log.check("SGU3 spent id returns the cancellation without a new grant",
                  replay?.lines.joined().contains("cancelled") == true && manager.activeUpgradeLine == nil
                    && records?.count == 1 && records?.first?.grants.count == 1)
        let uncertainID = epoch.issue(now: clock.now)
        HostDir.failReplaceFlushForTesting = { $0 == uncertainID + ".json" }
        await sgCommand(phone, uncertainID, "/upgrade all \(token)")
        let uncertain = await sgAwaitResult(phone, uncertainID)?.lines.joined() ?? ""
        log.check("SGU uncertain is distinct from refusal", sgResults(phone).contains { $0.id == uncertainID && $0.code == "uncertain" && $0.ok })
        HostDir.failReplaceFlushForTesting = nil
        await sgStateGet(phone, "sg-update-recovery", ["status"])
        let refreshed = await sgAwaitState(phone, "sg-update-recovery")
        let update = refreshed?.value("sections")?.member("status")?.member("updates")
        log.check("SGU4 an uncertain write directs the phone to its available Status view",
                  uncertain.contains("Look at Status › Update in a moment") && !uncertain.contains("/upgrade get")
                    && update?.member("active")?.member("id") == .string(uncertainID))
        _ = manager.cancelUpdates(stopped: true)
        await sgConcurrentUpgrade(manager, phone, now: clock.now)
    }

    /// Hold a terminal upgrade at the coordinator's last cancellation point.
    /// The phone uses the paired request path. No install or restart runs.
    private func sgConcurrentUpgrade(_ manager: ConversationManager, _ phone: TransportPhone, now: Int) async {
        let previous = ProcessInfo.processInfo.environment[AssistantProfile.experimentalKey]
        setenv(AssistantProfile.experimentalKey, "1", 1)
        defer {
            if let previous { setenv(AssistantProfile.experimentalKey, previous, 1) }
            else { unsetenv(AssistantProfile.experimentalKey) }
            UpgradeService.checkOverrideForTesting = nil
            UpgradeService.stageOverrideForTesting = nil
            UpgradeCoordinator.runOverrideForTesting = nil
        }
        guard CoordinationMode.active else { log.check("SGU5 coordination enabled", false); return }
        UpgradeService.checkOverrideForTesting = {
            .available(.init(version: "9.9.21", sequence: 999, url: "https://invalid.example/test", sha256: "00", size: 1))
        }
        UpgradeService.stageOverrideForTesting = { update in
            StagedUpgrade(version: update.version, sequence: update.sequence, binary: URL(fileURLWithPath: "/nonexistent/briglia"),
                          bundle: URL(fileURLWithPath: "/nonexistent/bundle"), tempDirectory: nil)
        }
        let store = UpgradeIntentStore.live
        enum Action: String, CaseIterable { case cancel, locked, named, stop, localStop, pausedLocalStop, phoneStop, late }
        for action in Action.allCases {
            let gate = LifeGate(), unpublished = TransportFlag()
            UpgradeCoordinator.runOverrideForTesting = { staged, settings, _ in
                settings.onWaiting(["Work"])
                if action != .late { await gate.wait() }
                guard settings.beginPublication() else { return .cancelled("before publication") }
                if action == .late { await gate.wait() }
                unpublished.turnOff()
                return .committed(version: staged.version, barrierId: "sgu5")
            }
            let original = Task { @MainActor in await manager.handleTerminalCommand("/upgrade") }
            let held = await transportEventually(5) { gate.hasEntered && manager.upgradeWaitingFor == ["Work"] }
            guard held else {
                gate.release()
                let result = await original.value
                log.check("SGU5 ordinary upgrade reached the publication gate", false, result?.joined() ?? "")
                return
            }
            let request = "sg-coordinator-\(action.rawValue)"
            await sgCommand(phone, request, "/upgrade")
            let admission = await sgAwaitResult(phone, request)?.lines.joined() ?? ""
            guard let intent = store.read(now: now).value?.active, intent.grants.first?.authority.origin == "phone" else {
                gate.release()
                _ = await original.value
                log.check("SGU5 durable phone admission beside an ordinary update", false, admission)
                return
            }
            let status = (await manager.handleTerminalCommand("/upgrade status") ?? []).joined(separator: "\n")
            log.check("SGU5 \(action) phone sees the running update and status shows both",
                      admission.contains("already running") && admission.contains(intent.id)
                        && status.contains("Waiting for Work.") && status.contains("\n" + intent.line), status)
            let confirmation = "The update that was running was cancelled."
            var reply = ""
            switch action {
            case .locked:
                guard case .acquired(let lock) = ProfileFileLock.take(store.root.appendingPathComponent("upgrade/intents.lock")) else {
                    gate.release()
                    _ = await original.value
                    log.check("SGU5 hold the intent lock", false)
                    return
                }
                let busy = (await manager.handleTerminalCommand("/upgrade status") ?? []).joined()
                reply = (await manager.handleTerminalCommand("/upgrade cancel") ?? []).joined()
                lock.release()
                log.check("SGU5 contention leaves coordinator progress visible", busy.contains("Waiting for Work."), busy)
            case .phoneStop:
                manager.pauseAdmission()
                await sgStop(phone, "sg-paused-stop")
                reply = (await sgAwaitResult(phone, "sg-paused-stop"))?.lines.joined() ?? ""
                manager.resumeAdmission()
            case .localStop:
                _ = await manager.stopFromApp()
            case .pausedLocalStop:
                manager.pauseAdmission()
                _ = await manager.stopFromApp()
                manager.resumeAdmission()
            case .stop:
                manager.pauseAdmission()
                reply = (await manager.handleTerminalCommand("/stop") ?? []).joined()
                manager.resumeAdmission()
            case .named:
                reply = (await manager.handleTerminalCommand("/upgrade cancel \(intent.id)") ?? []).joined()
            case .cancel, .late:
                reply = (await manager.handleTerminalCommand("/upgrade cancel") ?? []).joined()
            }
            let flagged = manager.upgradeCancelFlag.value
            gate.release()
            let result = (await original.value ?? []).joined()
            let record = store.read(now: now).value?.find(intent.id)
            let prevented = flagged && unpublished.isOn && result.contains("before publication")
            let ok: Bool
            switch action {
            case .cancel:
                ok = prevented && reply.contains(confirmation) && reply.contains(intent.id)
                    && reply.contains("cancelled_user") && record?.outcome == "cancelled"
            case .locked:
                ok = prevented && reply.contains(confirmation) && reply.contains("couldn't confirm the waiting update request")
                    && record?.active == true
                _ = manager.cancelUpdates(stopped: true)
            case .named:
                ok = !flagged && !unpublished.isOn && !reply.contains(confirmation)
                    && reply.contains(intent.id) && record?.steps.first?.outcome == "cancelled_user"
            case .stop, .localStop, .pausedLocalStop, .phoneStop:
                ok = prevented && record?.steps.first?.outcome == "cancelled_stop"
                    && (action == .localStop || action == .pausedLocalStop || (reply.contains(confirmation) && reply.contains("waiting engine update was cancelled")))
            case .late:
                ok = flagged && !unpublished.isOn && !reply.contains(confirmation)
                    && reply.contains("couldn't confirm the running update") && reply.contains(intent.id)
                    && record?.steps.first?.outcome == "cancelled_user"
            }
            log.check("SGU5 \(action) reports each cancellation outcome", ok, "\(reply) / \(result)")
        }
    }

    /// SG1–SG3: `state_get` answers with one `state`, read-only.
    private func sgStateRead(_ manager: ConversationManager, _ phone: TransportPhone, _ telegram: SVRecordingChannel) async {
        manager.noteUserActivity(on: telegramAddress)
        let clock = UpgradeIntentSelftest.Clock()
        clock.prepare(manager)
        defer { ConversationManager.upgradeFetchForTesting = nil }
        let fm = FileManager.default
        let trustFolder = ReleaseTrustStore.fileURL.deletingLastPathComponent()
        let existed = fm.fileExists(atPath: trustFolder.path)
        let locked = fm.fileExists(atPath: ReleaseTrustStore.lockURL.path)
        let before = sgFootprint(manager)
        let all = ["status", "settings", "providers", "servers", "models", "hosts", "assistants", "phones"]
        await sgStateGet(phone, "sg1", all)
        let state = await sgAwaitState(phone, "sg1")
        await transportPause(0.4)
        let sections = state?.value("sections")?.members ?? []
        let names = sections.map(\.name)
        let matching = sgNotices(phone).filter { $0.type == .state && $0.text("id") == "sg1" }.count
        log.check("SG1 a phone's `state_get` is answered with exactly one `state` (version 1) to that phone, with every section asked for",
                  state != nil && matching == 1 && state?.number("v") == 1 && names == all,
                  "matching \(matching) state \(state?.encoded().prefix(300) ?? "none")")
        let after = sgFootprint(manager)
        let host = HostStatus.reply(manager: manager)["updates"] as? [String: Any]
        let cli = host?["cli"] as? [String: Any]
        log.check("SG2a populated phone and host observations create neither trust folder nor lock",
                  cli?["check"] as? String == "ok"
                    && state?.value("sections")?.member("status")?.member("updates")?.member("cli")?.member("check") == .string("ok")
                    && !existed && !locked && !fm.fileExists(atPath: trustFolder.path)
                    && !fm.fileExists(atPath: ReleaseTrustStore.lockURL.path))
        log.check("SG2 `state_get` is read-only: no model request, no turn, nothing in the conversation, the queue, the waiting settings, the secret store or the preferences changed, and the latest channel is still Telegram",
                  state != nil && before == after && !manager._testIsActive && manager.ambientAddress == telegramAddress
                    && telegram.delivered.isEmpty, "before \(before) after \(after) ambient \(manager.ambientAddress as Any)")
        let text = state?.encoded() ?? ""
        let secrets = KeychainHelper.loadSnapshot().filter { $0.key.lowercased().contains("key") || $0.key.lowercased().contains("token") }
            .values.filter { $0.count >= 8 }
        let status = sections.first { $0.name == "status" }?.value
        let phones = sections.first { $0.name == "phones" }?.value.member("list")?.arrayValue ?? []
        let updates = status?.member("updates")
        log.check("SG3a the optional update card fits inside status alongside the old update string",
                  updates?.member("schema") == .integer(1) && (updates?.encoded().utf8.count ?? 999) <= 768
                    && status?.member("update")?.stringValue != nil)
        let legacy = await PhoneStateSnapshot.status(manager)
        let settings = PhoneStateSnapshot.settings(manager)
        PhoneStateSnapshot.maximumBytesForTesting = legacy.encoded().utf8.count + settings.encoded().utf8.count
        await sgStateGet(phone, "sg3b", ["status", "settings"])
        let small = await sgAwaitState(phone, "sg3b")
        PhoneStateSnapshot.maximumBytesForTesting = nil
        let kept = small?.value("sections")
        log.check("SG3b a later settings section displaces only the optional update card",
                  kept?.member("status")?.member("updates") == nil && kept?.member("status")?.member("update") != nil
                    && kept?.member("settings") == settings)
        log.check("SG3 the document carries the status (idle, the version), the phones (this one marked) and no secret value of the store",
                  status?.member("activity")?.stringValue == "idle" && status?.member("version")?.stringValue == adaCLIVersion
                    && phones.count == 1 && phones.first?.member("this_phone") == .bool(true)
                    && !secrets.contains(where: { text.contains($0) }), "status \(status?.encoded().prefix(200) ?? "none") phones \(phones.count)")
    }

    /// SG4–SG6: the closed table.
    private func sgTable(_ manager: ConversationManager, _ phone: TransportPhone) async {
        // Every row of UI_COVERAGE.md that maps a command to an app control.
        let reachable = ["/prune", "/keepsummaries 10", "/keepsummaries all", "/prunebackground on", "/archiveinline off", "/gptpatch on",
                         "/websearch openrouter", "/freesearch on", "/websubagent off", "/subagents on", "/subagentmodels", "/spend", "/more1",
                         "/more5", "/more10", "/transcribe_local", "/transcribe_openai", "/upgrade", "/upgrade cancel", "/upgrade status", "/upgrade check",
                         "/upgrade all 0123456789abcdef", "/upgrade cancel 0123456789abcdef0123456789abcdef", "/upgradecheck off",
                         "/restart", "/setname Ann", "/assistantname Bree", "/board", "/exportmind", "/exportmind lite", "/rotateaffinity",
                         "/unpair iPhone", "/continue 5150"]
        let notReachable = reachable.filter { PhoneCommandTable.check($0) != .accepted($0) }
        log.check("SG4 every command `UI_COVERAGE.md` maps to an app control is in the phone's table, with the arguments its control sends",
                  notReachable.isEmpty, "not reachable: \(notReachable)")
        let before = (requests, manager._testMessages.count, KeepSummariesSetting.current())
        let refusedLines: [(String, String)] = [
            ("/deleteuserdata confirm", "unknown_command"), ("/stop", "unknown_command"), ("/model gpt-6.2-sol", "unknown_command"),
            ("/provider openrouter", "unknown_command"), ("/hide", "unknown_command"), ("/status", "unknown_command"),
            ("/pulisci", "unknown_command"), ("hello there", "unknown_command"), ("/KEEPSUMMARIES 5", "unknown_command"),
            ("/spend accept-unknown", "bad_argument"), ("/prune nosnapshot", "bad_argument"), ("/freesearch reset", "bad_argument"),
            ("/keepsummaries 0", "bad_argument"), ("/keepsummaries 51", "bad_argument"), ("/restart now", "bad_argument"),
            ("/unpair", "bad_argument"), ("/continue", "bad_argument"), ("/continue 0", "bad_argument"), ("/continue next", "bad_argument"), ("/keepsummaries  5", "bad_argument"), ("/upgradecheck maybe", "bad_argument"),
            ("/upgrade all", "bad_argument"), ("/upgrade all 0123456789abcdeg", "bad_argument"),
            ("/upgrade cancel 1234", "bad_argument"), ("/upgrade get 0123456789abcdef0123456789abcdef", "bad_argument"),
        ]
        for (index, pair) in refusedLines.enumerated() { await sgCommand(phone, "sg5-\(index)", pair.0) }
        let ids = refusedLines.indices.map { "sg5-\($0)" }
        _ = await transportEventually(30) { ids.allSatisfy { id in self.sgResults(phone).contains { $0.id == id } } }
        let got: [SGResult] = ids.compactMap { id in sgResults(phone).first { $0.id == id } }
        let codes = got.map(\.code)
        let wanted = refusedLines.map(\.1)
        await transportPause(0.4)
        log.check("SG5 a line outside the table, and a table word with an argument its control never sends, are refused (`unknown_command`, `bad_argument`) with no line run: the model is asked nothing and the conversation and the setting are as before",
                  codes == wanted && got.allSatisfy { !$0.ok && $0.lines.isEmpty } && requests == before.0
                    && manager._testMessages.count == before.1 && KeepSummariesSetting.current() == before.2,
                  "codes \(codes) requests \(before.0)→\(requests) messages \(before.1)→\(manager._testMessages.count)")
        // A slash line typed as text is still a message (stage S5a, CM5);
        // a `command` never is.
        let texts = savedHistory().filter { $0.originChannel == PhoneLinkService.address && $0.content.hasPrefix("/") }
        log.check("SG6 none of the refused lines became a message for the model (no phone message in history starts with a slash)",
                  texts.isEmpty, "\(texts.map(\.content))")
    }

    /// SG7–SG9: a table command runs as in the terminal.
    private func sgRuns(_ manager: ConversationManager, _ phone: TransportPhone) async {
        let hintsBefore = sgNotices(phone).filter { $0.type == .stateChanged }.count
        await sgCommand(phone, "sg7", "/keepsummaries 12")
        let result = await sgAwaitResult(phone, "sg7")
        await transportPause(0.4)
        let results = sgResults(phone).filter { $0.id == "sg7" }.count
        let inFlight = manager.phoneLink?.requestsInFlightForTesting ?? -99
        log.check("SG7 `/keepsummaries 12` from the phone runs through the terminal's captured entry: the setting is 12, the result's lines are the command's own reply, the phone is shown exactly one result, and the request is finished once (none left in flight)",
                  result?.ok == true && result?.code == "done" && KeepSummariesSetting.current() == .count(12)
                    && (result?.lines.joined(separator: " ").contains("12") ?? false) && results == 1 && inFlight == 0,
                  "\(String(describing: result)) results \(results) in flight \(inFlight)")
        await sgCommand(phone, "sg8", "/keepsummaries")
        let shown = await sgAwaitResult(phone, "sg8")
        log.check("SG8 the bare word shows the current value, changing nothing", shown?.ok == true && !(shown?.lines.isEmpty ?? true)
                    && KeepSummariesSetting.current() == .count(12), "\(String(describing: shown))")
        let hinted = await transportEventually(10) { self.sgNotices(phone).filter { $0.type == .stateChanged }.count > hintsBefore }
        log.check("SG9 after a phone's settings command the phone, present, is told `state_changed`", hinted,
                  "hints \(sgNotices(phone).filter { $0.type == .stateChanged }.count)")
        await sgCommand(phone, "sg9b", "/keepsummaries 10")
        _ = await sgAwaitResult(phone, "sg9b")
        log.check("SG10 a command counts as use of the app chat (the latest channel is the app chat), as a Telegram command counts for Telegram",
                  manager.ambientAddress == appChat, "\(manager.ambientAddress as Any)")
    }

    /// SG11: admission does not wait for an earlier request.
    private func sgLaterStop(_ manager: ConversationManager, _ phone: TransportPhone) async {
        let gate = manager.settingsWriter.gate
        guard let token = await gate.acquire() else { log.check("SG11 the settings token", false); return }
        await sgCommand(phone, "sg11a", "/freesearch off")
        let waiting = await transportEventually(10) { (manager.phoneLink?.requestsInFlightForTesting ?? 0) >= 1 }
        // A request whose handler is alive keeps the link from being quiet
        // for a wipe or a Mind import (`isQuietForReplacement`).
        let notQuiet = manager.phoneLink?.isQuietForReplacement == false
        await sgStop(phone, "sg11b")
        let stop = await sgAwaitResult(phone, "sg11b", 15)
        let firstStillOpen = !sgResults(phone).contains { $0.id == "sg11a" }
        gate.release(token)
        let first = await sgAwaitResult(phone, "sg11a", 20)
        log.check("SG11 a `stop` sent while an earlier request still waits (a settings command waiting for the settings token) is admitted and answered at once; the earlier one is answered after the token is free; while one is alive the link is not quiet for a wipe, and it is quiet again after",
                  waiting && notQuiet && stop?.ok == true && stop?.code == "done" && firstStillOpen && first?.ok == true
                    && manager.phoneLink?.isQuietForReplacement == true,
                  "waiting \(waiting) not quiet \(notQuiet) stop \(String(describing: stop)) first open then \(firstStillOpen) first \(String(describing: first))")
        await sgCommand(phone, "sg11c", "/freesearch on")
        _ = await sgAwaitResult(phone, "sg11c")
    }

    /// SG12: `stop` stops the phone's running turn, with the reply as its result.
    private func sgStopTurn(_ manager: ConversationManager, _ phone: TransportPhone, _ telegram: SVRecordingChannel) async {
        h.server.script([
            MidturnHarness.chatTools([(id: "sg12", name: "bash", args: ["command": "sleep 20", "wait_seconds": 60])]),
            MidturnHarness.chatText("SG12 never reached"),
        ])
        let telegramBefore = telegram.delivered.count
        _ = try? await phone.simulator.say("SG12 a long task asked on the phone")
        guard await h.waitForRunningJob() != nil else { log.check("SG12 the job started", false); return }
        await sgStop(phone, "sg12")
        let result = await sgAwaitResult(phone, "sg12", 20)
        // (The job may have detached into the background after its grace:
        // `/stop` also stops Briglia's background commands.)
        let ended = await transportEventually(20) {
            let jobs = await BackgroundProcessRegistry.shared.runningMainOwnedJobs()
            return !manager._testIsActive && jobs.isEmpty
        }
        _ = await manager._testAwaitIdle(timeout: 20)
        await transportPause(0.6)
        let shown = phone.reports.shown.map(\.text)
        let resultIndex = shown.firstIndex { $0.contains("\"sg12\"") }
        let after = resultIndex.map { Array(shown[($0 + 1)...]) } ?? []
        log.check("SG12 `stop` from the phone during the phone's running turn: the same `/stop` operation (the turn ends and the background command it started is stopped), its reply is the result's lines; what follows it reaches the phone after the result, and nothing reaches Telegram",
                  result?.ok == true && !(result?.lines.isEmpty ?? true) && ended && resultIndex != nil
                    && !after.contains(where: { $0.contains("SG12 never reached") }) && telegram.delivered.count == telegramBefore,
                  "result \(String(describing: result)) ended and no job \(ended) after \(after.map { $0.prefix(60) }) telegram \(telegram.delivered.dropFirst(telegramBefore))")
    }

    /// SG14 (Codex round 1): a phone's `stop` of a run that does not end
    /// within the grace: the result first, then "still finishing", then the
    /// completion, all to the asking phone, none to Telegram.
    private func sgStopOrder() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("SG14 a phone paired", false); return }
        let telegram = addTelegram(manager)
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        defer { ConversationManager.beforeFinalDeliveryForTesting = nil }
        let local = rsLocalModel()
        h.server.script([MidturnHarness.chatText("SG14 the answer of the stopped turn")])
        _ = try? await phone.simulator.say("SG14 typed on the phone")
        let held = await transportEventually { gate.hasEntered }
        // The stopped turn ends after the stop's reply was made and before
        // it is handed over: its completion notice is made then, and must
        // still reach the phone after the result.
        final class Ended: @unchecked Sendable { var before = false }
        let ended = Ended()
        ConversationManager.beforeCaptureDeliveryForTesting = { [self] line in
            guard line == "/stop" else { return }
            gate.release()
            ConversationManager.beforeFinalDeliveryForTesting = nil
            ended.before = await manager._testAwaitIdle(timeout: 20)
            await transportPause(1.5)
        }
        defer { ConversationManager.beforeCaptureDeliveryForTesting = nil }
        await sgStop(phone, "sg14")
        let result = await sgAwaitResult(phone, "sg14", 40)
        _ = await manager._testAwaitIdle(timeout: 20)
        let done = await transportEventually(15) { phone.reports.shown.contains { $0.text.hasPrefix("✅") } }
        await transportPause(0.5)
        let shown = phone.reports.shown.map(\.text)
        let resultAt = shown.firstIndex { $0.contains("\"sg14\"") }
        let doneAt = shown.firstIndex { $0.hasPrefix("✅") }
        // Everything the phone was shown from the stop on, in order: the
        // result (whose lines are the `/stop` reply, "still finishing"),
        // and after it the completion; nothing of the stop before the result.
        let beforeResult = resultAt.map { Array(shown[..<$0]) } ?? shown
        let still = result?.lines.contains { $0.hasPrefix("⛔") && $0.contains("still finishing") } ?? false
        let ordered = resultAt.flatMap { r in doneAt.map { d in r < d } } ?? false
        log.check("SG14 a phone's `stop` of a turn (on the local test model) that outlasts the grace: the phone is shown the result first (its lines are the stop's \"still finishing\" reply), nothing of the stop before it, and the completion after it; the stopped answer is never shown and nothing reaches Telegram",
                  local && held && ended.before && result?.ok == true && still && done && ordered
                    && !beforeResult.contains { $0.hasPrefix("⛔") || $0.hasPrefix("✅") }
                    && !shown.contains("SG14 the answer of the stopped turn") && telegram.delivered.isEmpty,
                  "local \(local) held \(held) ended before hand-over \(ended.before) result \(String(describing: result)) still \(still) done \(done) order \(String(describing: resultAt)) \(String(describing: doneAt)) shown \(shown.map { $0.prefix(50) }) telegram \(telegram.delivered)")
    }

    /// SG13: a result goes to the asking phone only.
    private func sgTwoPhones() async {
        let manager = await fresh()
        guard let first = await pair(manager), let second = await pair(manager) else { log.check("SG13 two phones paired", false); return }
        await sgCommand(first, "sg13", "/keepsummaries")
        let mine = await sgAwaitResult(first, "sg13")
        await transportPause(0.8)
        let theirs = sgResults(second)
        await sgStateGet(second, "sg13s", ["phones"])
        let state = await sgAwaitState(second, "sg13s")
        await transportPause(0.4)
        log.check("SG13 with two phones a `result` goes to the phone that asked and not to the other; a `state` too",
                  mine != nil && theirs.isEmpty && state != nil && sgNotices(first).filter { $0.type == .state }.isEmpty,
                  "mine \(mine != nil) theirs \(theirs.count) state \(state != nil)")
        await first.simulator.stop()
        await second.simulator.stop()
    }

    // MARK: manager-routes

    func s8Routes() async {
        let saved = KeychainHelper.loadSnapshot()
        PhoneRoutes.environmentForTesting = { env in
            env.probe = { _ in ["ok": true] }
            env.openRouterHosts = { _, _ in
                .success([OpenRouterProviderPin.Endpoint(providerName: "Together", tag: "together", promptUSDPerM: 0.1, completionUSDPerM: 0.2,
                                                         cacheReadUSDPerM: nil, contextLength: 131072, uptimeLast30m: 99.9, status: 0)])
            }
        }
        defer { PhoneRoutes.environmentForTesting = nil }
        // Every section starts from the secret store as it was (the test
        // provider on the loopback model): a route a section switched to is
        // never the one a later section's turn runs on.
        await sgRestore(saved)
        await sgRouteBasis()
        await sgRestore(saved)
        await sgRouteStaged()
        await sgRestore(saved)
        await sgRouteRepair()
        await sgRestore(saved)
        await sgRoutePin()
        await sgRestore(saved)
    }

    /// Puts the secret store back as it was before the route groups.
    func sgRestore(_ saved: [String: String]) async {
        let now = KeychainHelper.loadSnapshot()
        var changes: [String: String?] = [:]
        for key in now.keys where saved[key] == nil { changes[key] = .some(nil) }
        for (key, value) in saved where now[key] != value { changes[key] = value }
        try? KeychainHelper.saveBatch(changes)
    }

    /// An OpenRouter profile saved, in use or not, as setup-api saves it.
    func sgSaveOpenRouter(model: String, activate: Bool) async {
        _ = await SetupAPICore.apply(["provider": ["profile": "openrouter", "api_key": "sk-or-v1-s8fixture00000000000000000000000000",
                                                   "model": model, "activate": activate, "effort": "high",
                                                   "host_listing": ["skip": true]] as [String: Any]], ownsLease: true)
    }

    /// RS1–RS2: a stale or malformed basis writes nothing.
    private func sgRouteBasis() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS0 a phone paired", false); return }
        await sgSaveOpenRouter(model: "x-ai/grok-5-fast", activate: true)
        let requests0 = requests
        let before = KeychainHelper.loadSnapshot()
        var stale = PhoneRoute.current()
        stale.model = "another/model"
        await sgRoute(phone, "rs1", [.init("effort", .string("low"))], expect: stale.json)
        let first = await sgAwaitResult(phone, "rs1")
        await sgRoute(phone, "rs2", [.init("effort", .string("low")), .init("model", .string("x-ai/grok-5"))])
        let second = await sgAwaitResult(phone, "rs2")
        await sgRoute(phone, "rs3", [.init("effort", .string("low"))], expect: .object([.init("provider", .string("openrouter"))]))
        let third = await sgAwaitResult(phone, "rs3")
        await transportPause(0.3)
        log.check("RS1 a `route_set` whose basis is not the stored route (another model) is refused `stale` and writes nothing",
                  first?.ok == false && first?.code == "stale" && KeychainHelper.loadSnapshot() == before, "\(String(describing: first))")
        log.check("RS2 two changes in one request, or a basis that leaves out the stored model, are refused `bad_request` and write nothing",
                  second?.code == "bad_request" && third?.code == "bad_request" && KeychainHelper.loadSnapshot() == before,
                  "\(String(describing: second)) \(String(describing: third))")
        await sgRoute(phone, "rs4", [.init("effort", .string("low"))])
        let applied = await sgAwaitResult(phone, "rs4")
        log.check("RS3 (control) the same effort change with the stored route as its basis, Briglia idle: applied at once; across RS1–RS3 no model was asked anything (no turn ran on the provider they saved)",
                  applied?.ok == true && applied?.code == "applied" && ProviderProfiles.configuredEffort(.openrouter) == "low"
                    && requests == requests0 && !manager._testIsActive,
                  "\(String(describing: applied)) effort \(ProviderProfiles.configuredEffort(.openrouter) ?? "none") requests \(requests0)→\(requests)")
    }

    /// RS4: staged while a turn runs, applied at idle.
    private func sgRouteStaged() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS4 a phone paired", false); return }
        await sgSaveOpenRouter(model: "x-ai/grok-5-fast", activate: false)
        // The turn must run on the loopback model, never on a provider.
        guard ProviderProfiles.activeProfile() != .openrouter,
              KeychainHelper.load(key: KeychainHelper.llmProviderKey) == LLMProvider.openAICompatible.rawValue else {
            log.check("RS4 the turn runs on the loopback model", false, "\(ProviderProfiles.activeProfile()?.rawValue ?? "none")"); return
        }
        h.server.script([
            MidturnHarness.chatTools([(id: "rs4", name: "bash", args: ["command": "sleep 3", "wait_seconds": 60])]),
            MidturnHarness.chatText("RS4 the turn's answer"),
        ])
        manager._testStartTurn(for: terminal("RS4 a task in the terminal"))
        guard await h.waitForRunningJob() != nil else { log.check("RS4 the job started", false); return }
        await sgRoute(phone, "rs4", [.init("provider", .string("openrouter"))])
        let result = await sgAwaitResult(phone, "rs4")
        let duringTurn = ProviderProfiles.activeProfile()
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied = await transportEventually(20) { ProviderProfiles.activeProfile() == .openrouter }
        log.check("RS4 a provider change sent while a turn runs is saved as waiting (`pending`), is not in use while the turn runs, and is applied when Briglia is idle",
                  result?.ok == true && result?.code == "pending" && duringTurn != .openrouter && applied,
                  "\(String(describing: result)) during \(duringTurn?.rawValue ?? "none") applied \(applied)")
    }

    /// RS5: an OpenCode model change repairs a stored effort the new model
    /// does not take, by the Telegram command's rule (`minimal` → `low`).
    private func sgRouteRepair() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS5 a phone paired", false); return }
        _ = await SetupAPICore.apply(["provider": ["profile": "opencode", "api_key": "sk-oc-s8fixture000000000000000000000000",
                                                   "model": "glm-5.3-flash", "activate": true, "effort": "minimal"] as [String: Any],
                                      "openai": ["api_key": "sk-proj-s8fixture00000000000000000000000000000000"]], ownsLease: true)
        let stored = ProviderProfiles.configuredEffort(.opencode)
        let requests0 = requests
        await sgRoute(phone, "rs5", [.init("model", .string("gpt-5.6-luna"))])
        let result = await sgAwaitResult(phone, "rs5")
        log.check("RS5 an OpenCode model change from the phone keeps the menu's own save and repairs the stored effort the new model does not take, as `/model` does (`minimal` → `low`)",
                  stored == "minimal" && result?.ok == true && ProviderProfiles.configuredModel(.opencode) == "gpt-5.6-luna"
                    && ProviderProfiles.configuredEffort(.opencode) == "low" && requests == requests0 && !manager._testIsActive,
                  "stored \(stored ?? "none") \(String(describing: result)) model \(ProviderProfiles.configuredModel(.opencode) ?? "none") effort \(ProviderProfiles.configuredEffort(.opencode) ?? "none")")
    }

    /// RS6: an OpenRouter model change keeps the menu's host-pin handling (a
    /// preset model gets Briglia's host, checked against the host list).
    private func sgRoutePin() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS6 a phone paired", false); return }
        await sgSaveOpenRouter(model: "x-ai/grok-5-fast", activate: true)
        let model = "deepseek/deepseek-v4.1-flash-1017"
        let requests0 = requests
        await sgRoute(phone, "rs6", [.init("model", .string(model))])
        let result = await sgAwaitResult(phone, "rs6")
        let store = MenuSnapshot.orStore(from: KeychainHelper.loadSnapshot())
        let status = OpenRouterPresets.hostStatus(model: model, store: store)
        log.check("RS6 an OpenRouter model change from the phone goes through the menu's pin handling: the preset model runs on its preset host (Together), checked against the host list",
                  result?.ok == true && ProviderProfiles.configuredModel(.openrouter) == model && status.state == .autoPinned
                    && requests == requests0 && !manager._testIsActive,
                  "\(String(describing: result)) state \(status.state.rawValue) hosts \(status.hosts)")
    }
}
