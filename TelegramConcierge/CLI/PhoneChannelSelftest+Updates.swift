import BrigliaLink
import Foundation

extension PhoneManagerLab {
    func updateRouting() async {
        let manager = await fresh()
        let store = UpgradeIntentStore.live
        _ = store.wipe(isDefault: true) { .done(note: nil) }
        let time = UpgradeIntentSelftest.Clock()
        time.prepare(manager)
        let now = time.now
        defer {
            ConversationManager.upgradeFetchForTesting = nil
            manager.resumeAdmission()
            _ = store.wipe(isDefault: true) { .done(note: nil) }
        }
        guard let old = await pair(manager, deviceName: "Legacy"), let ui = await pair(manager, deviceName: "UI"),
              let service = manager.phoneLink, let epoch = store.read(now: now).value?.epoch,
              let inquiry = try? ControlMessage(.stateGet, [.init("id", .string("updates-ui")),
                  .init("sections", .array([.string("status")])), .init("caps", .array([.string("unknown"), .string("updates_ui")]))])
        else { return log.check("updates mixed pair", false) }
        _ = try? await ui.simulator.request(inquiry)
        let card = await sgAwaitState(ui, "updates-ui")
        let devices = service.pairedPhones() ?? []
        guard let identity = service.assistantPublicKeyHex, devices.count == 2,
              let capable = devices.first(where: { $0.updatesUI }), let legacy = devices.first(where: { !$0.updatesUI }) else {
            return log.check("updates per pairing", false)
        }
        let wipe = service.snapshot().wipeGeneration
        let first = UpgradeAuthority.phone(legacy, link: identity, epoch: PhoneLinkEpoch.read(), wipe: wipe)
        let second = UpgradeAuthority.phone(capable, link: identity, epoch: PhoneLinkEpoch.read(), wipe: wipe)
        log.check("mixed results and restart recipients", service.updateRecipientState(first).value?.key.hex == legacy.key.hex
                  && service.updateRecipientState(second).value == nil
                  && card?.value("sections")?.member("status")?.member("updates")?.member("schema") == .integer(1))
        let telegram = addTelegram(manager)
        manager.noteUserActivity(on: appChat)
        let plain = manager.releaseDestination()
        let hosted = manager.releaseDestination(managed: true)
        log.check("managed release goes only to host, ordinary advisory stays on phone",
                  hosted.channelKind == "host" && hosted.phones == nil && manager.updateNoticeDestination().channelKind == "phone")
        var attempt = UpdateNoticeSelftest.record(plain)
        attempt.phones = plain.phones
        let result = await manager.sendUpdateNoticeOnce(attempt)
        let arrived = await transportEventually(8) { old.reports.shown.contains { $0.text.utf8.elementsEqual(attempt.text.utf8) } }
        let reminder = "Briglia 0.3.131 — reminder"
        attempt.kind = .reminder
        attempt.text = reminder
        _ = await manager.sendUpdateNoticeOnce(attempt)
        let reminded = await transportEventually(8) { old.reports.shown.contains { $0.text == reminder } }
        log.check("release and reminder text unchanged for old phone only",
                  arrived && reminded && result == .accepted && plain.phones == [first]
                    && !ui.reports.shown.contains { $0.text.contains("0.3.131") } && telegram.delivered.isEmpty)
        let lines = ["Updating Briglia…", "Briglia’s engine is updated, back online.", "Engine update example — done"]
        for line in lines {
            let sent = await manager.sendUpgradeLine(line, to: first)
            let skipped = await manager.sendUpgradeLine(line, to: second)
            log.check("only the old pairing takes update text", sent == .delivered && skipped == .undelivered)
        }
        let delivered = await transportEventually(8) {
            lines.allSatisfy { line in old.reports.shown.contains { $0.text.utf8.elementsEqual(line.utf8) } }
        }
        log.check("progress, restart and final outcome keep their bytes", delivered
                  && !ui.reports.shown.contains { lines.contains($0.text) } && telegram.delivered.isEmpty)
        manager.noteUserActivity(on: telegramAddress)
        log.check("latest Telegram stays Telegram unless managed", manager.releaseDestination().channelKind == "telegram"
                  && manager.releaseDestination(managed: true).channelKind == "host")
        manager._svUnregisterChannel(.telegram)
        manager.pairedChatId = nil
        manager._svSetLastUserAddress(ConversationManager.appChannelAddress)
        log.check("terminal stays local", manager.releaseDestination().channelKind == "app"
                  && manager.releaseDestination(managed: true).channelKind == "host")

        func command(_ id: String, _ line: String, _ code: String, ok: Bool = false) async {
            await sgCommand(ui, id, line)
            let reply = await sgAwaitResult(ui, id)
            log.check("phone update \(id) → \(code)", reply?.code == code && reply?.ok == ok
                      && (code != "busy" || reply?.lines.isEmpty == true))
        }
        manager.pauseAdmission()
        let before = manager.phoneRequestsRunForTesting
        await command("paused-work", "/keepsummaries 23", "busy")
        log.check("busy request settled without execution", manager.phoneRequestsRunForTesting == before)
        for (index, line) in ["/stop", "/status", "/upgrade status", "/upgrade cancel"].enumerated() {
            await command("paused-control-\(index)", line, "done", ok: true)
        }
        await command("paused-named", "/upgrade cancel \(epoch.issue(now: now))", "unknown")
        log.check("all paused controls ran", manager.phoneRequestsRunForTesting == before + 5)
        manager.resumeAdmission()
        await command("bare-admitted", "/upgrade", "done", ok: true)
        await command("bare-joined", "/upgrade", "done", ok: true)
        ConversationManager.upgradeFetchForTesting = { UpgradeIntentSelftest.manifest(version: "9.9.22") }
        await command("refresh-changed", "/upgrade check", "done", ok: true)
        await command("bare-excluded", "/upgrade", "not_included", ok: true)
        let previous = KeychainHelper.load(key: KeychainHelper.phoneAppEnabledKey)
        defer { try? KeychainHelper.saveBatch([KeychainHelper.phoneAppEnabledKey: previous]) }
        try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "false")
        await command("off-refused", "/upgrade", "revoked")
        try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "true")
        let restored = UpgradeAuthority.phone(capable, link: identity, epoch: PhoneLinkEpoch.read(), wipe: wipe)
        log.check("Off then On revokes old grant across durable reread", restored.validity() == .valid
                  && second.validity() == .revoked && store.read(now: now).value?.active?.grants.first?.authority.validity() == .revoked)

        let broken = store.root.appendingPathComponent("upgrade/intents/\(epoch.issue(now: now)).json")
        do {
            try Data("damaged".utf8).write(to: broken)
            defer { try? FileManager.default.removeItem(at: broken) }
            await command("unreadable", "/upgrade", "request_unreadable")
        } catch { log.check("private damaged record fixture", false) }
        ConversationManager.upgradeFetchForTesting = {
            _ = store.wipe(isDefault: true) { .done(note: nil) }
            return UpgradeIntentSelftest.manifest()
        }
        await command("old-epoch", "/upgrade check", "stale_generation")
    }
}
