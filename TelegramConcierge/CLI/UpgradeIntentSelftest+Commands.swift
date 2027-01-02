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
            return Self.served(Self.manifest(), clock.now)
        }
        var installs = 0
        UpgradeService.checkOverrideForTesting = { installs += 1; return .failed("unexpected ordinary upgrade") }
        defer {
            ConversationManager.upgradeFetchForTesting = nil
            UpgradeService.checkOverrideForTesting = nil
            HostDir.failReplaceFlushForTesting = nil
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
        log.check("host: when the version came out and from when it may be installed by itself",
                  latest?["published"] as? Int == Self.instant && latest?["automatic_at"] as? Int == Self.instant + 72 * 3600)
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
        try surfaceChecks(log, now: now, id: id, token: token)
        try othersChecks(log, manager, now: now)
        try await contendedCheck(log, manager, now: now)
        try await failedCheck(log, manager, clock)
        HostDir.failReplaceFlushForTesting = { $0 == id + ".json" }
        let uncertain = await command("/upgrade")
        guard let alias = store.read(now: now).value?.active?.aliases.last else { throw ExitCode(1) }
        // A pruning transaction or worker startup would remove this file.
        let temporary = store.root.appendingPathComponent("upgrade/intents/.\(id).json.tmp-\(UUID().uuidString)")
        try Data("pending".utf8).write(to: temporary)
        let visible = await command("/upgrade get \(alias)")
        HostDir.failReplaceFlushForTesting = nil
        let resolved = await command("/upgrade get \(alias)")
        log.check("neither lookup runs store maintenance", FileManager.default.fileExists(atPath: temporary.path))
        try? FileManager.default.removeItem(at: temporary)
        log.check("uncertain join recovery preserves the alias exclusion before and after confirmation",
                  uncertain.contains("uncertain") && uncertain.contains("/upgrade get \(alias)") && !uncertain.contains("refused")
                    && visible.contains("saved, but not yet confirmed on disk; ask again shortly")
                    && visible.contains("cli_step: not_included") && resolved.contains("cli_step: not_included")
                    && resolved.contains(id) && !resolved.contains("not yet confirmed"))
        let other = String(repeating: "f", count: 32)
        let unknown = await command("/upgrade cancel \(other)")
        log.check("unknown cancel leaves active alone", unknown.contains("unknown") && manager.activeUpgradeLine != nil)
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

    @MainActor private func contendedCheck(_ log: HostCheckLog, _ manager: ConversationManager, now: Int) async throws {
        let previous = ConversationManager.upgradeFetchForTesting
        defer { ConversationManager.upgradeFetchForTesting = previous }
        var fetches = 0
        ConversationManager.upgradeFetchForTesting = {
            fetches += 1
            return Self.manifest(version: "9.9.22")
        }
        func displayed() -> String? {
            UpgradeStatus(now: now, blocked: false).phone?.member("cli")?.member("latest")?.member("version")?.stringValue
        }
        let lockURL = UpgradeIntentStore.live.root.appendingPathComponent("upgrade/intents.lock")
        guard case .acquired(let held) = ProfileFileLock.take(lockURL) else { throw ExitCode(1) }
        let oneOff = await manager.handleTerminalCommand("/upgrade check")?.joined() ?? ""
        held.release()
        log.check("sustained contention labels the one-off result and leaves the previous display intact",
                  fetches == 1 && oneOff.contains("9.9.22") && oneOff.contains("couldn't refresh the displayed")
                    && displayed() == "9.9.21")
        guard case .acquired(let brief) = ProfileFileLock.take(lockURL) else { throw ExitCode(1) }
        let release = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000)
            brief.release()
        }
        let refreshed = await manager.handleTerminalCommand("/upgrade check")?.joined() ?? ""
        await release.value
        log.check("brief contention refreshes the projected release in one fetch",
                  fetches == 2 && refreshed.contains("9.9.22") && !refreshed.contains("couldn't refresh")
                    && displayed() == "9.9.22")
    }

    /// "Check now" without a connection says so, keeps what was found on the Mac and the phone, and looks again soon.
    @MainActor private func failedCheck(_ log: HostCheckLog, _ manager: ConversationManager, _ clock: Clock) async throws {
        struct Down: Error {}
        let store = UpgradeIntentStore.live
        let now = clock.now
        let previous = ConversationManager.upgradeFetchForTesting
        guard let before = store.read(now: now).value?.observation else { throw ExitCode(1) }
        let previousWait = manager.upgradeWaitForTesting
        var fetches = 0, waits: [Int] = []
        manager.upgradeWaitForTesting = { waits.append($0) }
        ConversationManager.upgradeFetchForTesting = {
            fetches += 1
            if fetches == 1 { throw Down() }
            return Self.manifest(version: "9.9.22")
        }
        let second = await manager.handleTerminalCommand("/upgrade check")?.joined() ?? ""
        log.check("Check now tries a second time before it gives up", fetches == 2 && waits == [3] && second.contains("9.9.22"), "\(fetches) \(waits) \(second)")
        ConversationManager.upgradeFetchForTesting = { throw Down() }
        clock.now = now + 60
        try UpdateNoticeStore.setEnabled(true, paths: .live, now: Date(timeIntervalSince1970: Double(now)))
        defer {
            ConversationManager.upgradeFetchForTesting = previous
            manager.upgradeWaitForTesting = previousWait
            clock.now = now
            try? UpdateNoticeStore.setEnabled(false, paths: .live, now: Date(timeIntervalSince1970: Double(now)))
            _ = try? store.transaction(now: now) { files, _ in try files.write(before, "check.json") }
        }
        let said = await manager.handleTerminalCommand("/upgrade check")?.joined() ?? ""
        let cli = (HostStatus.reply(manager: manager)["updates"] as? [String: Any])?["cli"] as? [String: Any]
        let phone = UpgradeStatus(manager).phone?.member("cli")
        log.check("a failed Check now says so and keeps the offer",
                  said.contains("Couldn’t check") && cli?["check"] as? String == "ok" && cli?["checked_at"] as? Int == before.checkedAt
                    && (cli?["latest"] as? [String: Any])?["version"] as? String == "9.9.22"
                    && phone?.member("latest")?.member("version")?.stringValue == "9.9.22", "\(said) \(cli ?? [:])")
        log.check("after a failed Check now the automatic check comes in 5 minutes",
                  UpdateNoticeStore.snapshot().1?.nextCheckAt == Date(timeIntervalSince1970: Double(now + 360)))

        // The automatic check had found it too. Its server refuses it now, and then there is no connection.
        func found(_ value: UpgradeObservation?) throws {
            try UpdateNoticeStore.transaction(.live, now: Date(timeIntervalSince1970: Double(now))) { _, s in
                s.upgradeObservation = value
                return (true, ())
            }
        }
        try found(before)
        defer { try? found(nil) }
        clock.now = now + 120
        ConversationManager.upgradeFetchForTesting = { throw ReleaseVerifyError.badSignature }
        _ = await manager.handleTerminalCommand("/upgrade check")
        clock.now = now + 180
        ConversationManager.upgradeFetchForTesting = { throw Down() }
        _ = await manager.handleTerminalCommand("/upgrade check")
        let after = (HostStatus.reply(manager: manager)["updates"] as? [String: Any])?["cli"] as? [String: Any]
        log.check("a release refused by Check now is not offered again without a connection", after?["check"] as? String == "failed", "\(after ?? [:])")
    }

    /// Ready to install, the update still waits until the other assistants have finished. The Mac and the phone say so,
    /// and offer Cancel exactly until it is decided. No suspension: the worker must not see these states.
    @MainActor private func othersChecks(_ log: HostCheckLog, _ manager: ConversationManager, now: Int) throws {
        let store = UpgradeIntentStore.live
        guard let before = store.read(now: now).value?.active else { throw ExitCode(1) }
        defer { manager.upgradeWaitingFor = [] }
        var found: [[String]] = []
        for (state, names) in [(.accepted, []), (.accepted, ["Work"]), (.deciding, ["Work"])] as [(UpgradeIntent.State, [String])] {
            var record = before
            record.steps[0].state = state
            try store.withFiles { try $0.save(record) }
            manager.upgradeWaitingFor = names
            let host = (HostStatus.reply(manager: manager)["updates"] as? [String: Any])?["active"] as? [String: Any]
            let card = UpgradeStatus(manager).phone
            found.append([host?["waiting_for"] as? String ?? "-",
                          card?.member("active")?.member("waiting_for")?.stringValue ?? "-",
                          card?.member("can_cancel") == .bool(true) ? "cancel" : "-"])
        }
        try store.withFiles { try $0.save(before) }
        log.check("a ready update says that it waits for the other assistants, and can be cancelled until it is decided",
                  found == [["-", "-", "cancel"], ["free", "free", "cancel"], ["-", "-", "-"]], "\(found)")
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
