import ArgumentParser
import BrigliaLink
import Foundation

extension UpgradeIntentSelftest {
    @MainActor func commandChecks(_ log: HostCheckLog) async throws {
        let clock = Clock()
        let store = UpgradeIntentStore.live
        let now = clock.now
        let manager = ConversationManager()
        manager.upgradeClock = { clock.now }
        let lease = try InstanceLease.acquire(label: "intent-commands").get()
        defer { manager.cancelPendingCheck(); lease.release() }
        manager.activateUpgradeWorker(lease)
        var fetches = 0
        ConversationManager.upgradeFetchForTesting = {
            fetches += 1
            return Self.manifest()
        }
        var installs = 0
        UpgradeService.checkOverrideForTesting = { installs += 1; return .failed("unexpected ordinary upgrade") }
        defer {
            ConversationManager.upgradeFetchForTesting = nil
            UpgradeService.checkOverrideForTesting = nil
        }
        func command(_ line: String) async -> String {
            (await manager.handleTerminalCommand(line) ?? []).joined(separator: " ")
        }
        try UpdateNoticeStore.setEnabled(false, paths: .live, now: Date(timeIntervalSince1970: Double(now)))
        let before = UpdateNoticeStore.snapshot().1
        let bad = await command("/upgrade\tunknown")
        let malformed = await command("/upgrade cancel xxx")
        log.check("unknown arguments do not install", bad.contains("Usage") && malformed.contains("Usage") && installs == 0)
        let explicit = await command("/upgrade check")
        log.check("explicit verified check while off does not consume notices or schedule anything",
                  fetches == 1 && explicit.contains("9.9.21") && before == UpdateNoticeStore.snapshot().1
                    && !UpdateNoticeStore.readSetting(.live).enabled)
        let incompatible = UpgradeObservation.verified(Self.manifest(), now: now, floor: nil, platform: "missing")
        let lower = UpgradeObservation.verified(Self.manifest(), now: now, floor: 1000)
        let inconsistent = UpgradeObservation.verified(Self.manifest(version: adaCLIVersion), now: now, floor: nil)
        log.check("platform build, floor, version consistency",
                  incompatible.noBuild && incompatible.selection.cli == nil && lower.check == "failed" && inconsistent.check == "failed")
        let host = HostStatus.reply(manager: manager)["updates"] as? [String: Any] ?? [:]
        let cli = host["cli"] as? [String: Any]
        let latest = cli?["latest"] as? [String: Any]
        log.check("schema 1 host fields", host["schema"] as? Int == 1 && host["managed"] as? Bool == false
                  && host["generation"] is Int && host["check_enabled"] as? Bool == false && host["executable"] is String
                  && host["app_step_wanted"] is NSNull && host["active"] is NSNull
                  && host["notices"] is [[String: Any]] && host["host_report_at"] is NSNull)
        log.check("host observation", cli?["eligible"] as? Bool == true && cli?["check"] as? String == "ok"
                  && cli?["checked_at"] as? Int == now && latest?["version"] as? String == "9.9.21"
                  && latest?["sequence"] as? Int == 999 && latest?["security"] as? String == "unknown")
        guard let id = host["upgrade_token"] as? String, let token = host["token"] as? String,
              let generation = host["generation"] as? Int else { throw ExitCode(1) }
        log.check("unknown selection refused",
                  refuses(.superseded) { _ = try store.admit(now: now, generation: generation, id: id, authority: .terminal, token: "wrong") })
        _ = try store.admit(now: now, generation: generation, id: id, authority: .terminal, token: token)
        let joined = await command("/upgrade")
        let get = await command("/upgrade get \(id)")
        let status = await command("/upgrade status")
        let full = await command("/status")
        log.check("join and both status commands see the durable waiting step without a check",
                  joined.contains("waiting") && get.contains(id) && status.contains(id) && full.contains(id)
                    && fetches == 1 && installs == 0)
        HostDir.failReplaceFlushForTesting = { $0 == id + ".json" }
        let uncertain = await command("/upgrade")
        HostDir.failReplaceFlushForTesting = nil
        guard let alias = store.read(now: now).value?.active?.aliases.last else { throw ExitCode(1) }
        let resolved = await command("/upgrade get \(alias)")
        log.check("an ambiguous admission reply names the alias and how to look it up",
                  uncertain.contains("uncertain") && uncertain.contains("/upgrade get \(alias)") && !uncertain.contains("refused")
                    && resolved.contains(id))
        let other = String(repeating: "f", count: 32)
        let unknown = await command("/upgrade cancel \(other)")
        log.check("unknown cancel leaves active alone", unknown.contains("unknown") && manager.activeUpgradeLine != nil)
        try surfaceChecks(log, now: now, id: id, token: token)
        guard manager.beginMindRestore() else { throw ExitCode(1) }
        let blocked = await command("/upgrade cancel")
        let held = await manager.acquireReplacementLockEveryMode()
        let excluded = refuses(.busy) { _ = try store.cancel(now: now, generation: generation, id: id) }
        manager.endMindRestore()
        log.check("import excludes immediately and under the cross-process lock, no restore target",
                  blocked.contains("memory") && held == nil && excluded && !MindExportService.restoredFolderNames.contains("upgrade")
                    && manager.activeUpgradeLine != nil)
        let cancelled = await command("/upgrade cancel \(id)")
        let repeated = await command("/upgrade cancel \(id)")
        let settled = UpgradeStatus(now: now, blocked: false).phone
        log.check("cancel is idempotent and seven-day phone outcome is bounded",
                  cancelled.contains("cancelled") && cancelled == repeated && manager.activeUpgradeLine == nil
                    && settled?.member("settled")?.member("id") == .string(id)
                    && UpgradeStatus(now: now + 7 * 86400, blocked: false).phone?.member("settled") == nil)
        clock.now += 3601
        guard let epoch = store.read(now: clock.now).value?.epoch else { throw ExitCode(1) }
        let pending = try store.admit(now: clock.now, generation: generation, id: epoch.issue(now: clock.now), authority: .terminal, token: nil)
        manager.resumeUpgradeIntent()
        await manager.pendingUpgradeCheck?.value
        log.check("hour-old observation takes one check then waits", pending?.intent.pending == true && fetches == 2
                  && store.read(now: clock.now).value?.active?.steps.first?.state == .waiting)
        let stopped = await command("/upgrade cancel")
        log.check("unnamed cancellation", stopped.contains("cancelled"))
        let file = store.root.appendingPathComponent("upgrade/intents/\(id).json")
        try Data("unreadable".utf8).write(to: file)
        let refusal = await command("/upgrade")
        let stillChecking = await command("/upgrade check")
        log.check("damaged store refuses new requests only", refusal.contains("request_unreadable") && installs == 0
                  && stillChecking.contains("9.9.21") && fetches == 3)
    }

    func surfaceChecks(_ log: HostCheckLog, now: Int, id: String, token: String) throws {
        let projection = UpgradeStatus(now: now, blocked: false)
        guard let card = projection.phone else { throw ExitCode(1) }
        log.check("bounded active phone block", card.encoded().utf8.count <= 768
                  && card.member("active")?.member("id") == .string(id) && card.member("can_cancel") == .bool(true)
                  && card.member("token") == .string(token) && card.member("app")?.member("kind") == .string("none"))
        let legacy: [LinkJSON.Member] = [.init("status", .object([.init("update", .string("legacy"))])),
                                         .init("settings", .object([.init("later", .bool(true))]))]
        var sections = legacy
        let budget = sections.reduce(0) { $0 + $1.value.encoded().utf8.count }
        PhoneStateSnapshot.addUpdates(card, to: &sections, budget: budget)
        log.check("drop only the update member first", sections == legacy)
        PhoneStateSnapshot.addUpdates(.string(String(repeating: "x", count: 769)), to: &sections, budget: 24000)
        log.check("reject oversized card", sections == legacy)
        PhoneStateSnapshot.addUpdates(card, to: &sections, budget: 24000)
        log.check("room for both", sections[0].value.member("updates") == card && sections[1] == legacy[1])
        for line in ["/upgrade", "/upgrade check", "/upgrade all \(token)", "/upgrade cancel \(id)"] {
            log.check("phone table \(line)", PhoneCommandTable.check(line) == .accepted(line))
        }
    }
}
