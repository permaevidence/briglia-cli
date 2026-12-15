import ArgumentParser
import BrigliaLink
import Foundation

extension UpgradeIntentSelftest {
    @MainActor func roundFiveHostChecks(_ log: HostCheckLog) async throws {
        let now = Self.instant
        let parent = HostPeer.Parent(pid: 8, seconds: 12345, micros: 123)
        var host = HostContractLab.hostedState()
        host.features.insert("unified_updates")
        host.parent = parent
        HostContext.setForTesting(host)
        defer { HostContext.setForTesting(nil); HostDir.failReplaceFlushForTesting = nil }
        let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpgradeIntentStore(root: root, hostUpdates: HostUpdates(currentParent: { parent }))
        let manager = ConversationManager()
        manager.upgradeClock = { now }
        let offer = HostReport.Offer(offer_id: "A", version: "2", sequence: 2, host_api: 2)
        func report(_ generation: Int, _ steps: [HostReport.Receipt] = []) -> HostReport {
            .init(generation: generation, adoption_id: Self.testAdoptionID, launch: .current, updater: "ok", host_api_max: 1,
                  app: .init(version: "1", sequence: 1, offer: offer, checked_at: now, check: "ok"),
                  steps: steps, notices_acked: [])
        }
        func seed(combined: Bool = false, authorized: Bool = true) throws -> UpgradeIntent {
            let epoch = try store.startup(now: now).epoch
            let id = epoch.issue(now: now)
            let generation = epoch.generation
            try store.accept(report(generation), now: now)
            let choice = UpgradeObservation.verified(Self.manifest(), now: now, floor: nil).selection
            var record = UpgradeIntent(id: id, generation: generation, now: now,
                selection: .init(cli: combined ? choice.cli : nil, offerID: "A"), authority: .app)
            record.offer = offer
            record.lastHostAt = now
            record.appFirst = combined
            if authorized {
                let request = UpgradeIntent.Authorization(id: id, step_gen: 1, offer_id: "A",
                                                          claim: "first", txn: "reserved", generation: generation)
                guard record.authorizeApp(request, host: store.hostUpdates.current, now: now) == nil else { throw ExitCode(1) }
            }
            try store.withFiles { try $0.save(record) }
            return record
        }
        func receipt(_ record: UpgradeIntent, _ outcome: String, _ txn: String = "reserved") -> HostReport.Receipt {
            .init(id: record.id, step_gen: 1, state: outcome, txn: txn, outcome: outcome)
        }
        for outcome in ["done", "rolled_back", "damaged"] {
            let old = try seed(combined: true)
            let next = old.generation + 1
            if outcome == "damaged" {
                _ = store.wipe(isDefault: true) { .notKnown("indeterminate") }
            } else {
                // Crash after generation replacement, before even looking
                // at the old intent. Startup must finish this same wipe.
                try store.withFiles { files in
                    try files.write(PendingUpgradeWipe(root: root, old: old.generation), "pending-wipe")
                    try files.write(UpgradeGeneration(generation: next), "generation")
                }
            }
            let view = try store.startup(now: now)
            log.check("wipe retires every grant before reconciliation", view.records.isEmpty && view.epoch.generation == next)
            try store.accept(report(next, [receipt(old, outcome, "unrelated")]), now: now)
            let pending = try store.withFiles { try $0.retiredTransactions() }
            log.check("different transaction has no effect", pending.count == 1 && pending.first?.id == old.id && pending.first?.outcome == nil)
            try store.accept(report(next, [receipt(old, outcome)]), now: now)
            let saved = try store.withFiles { try $0.retiredTransactions() }
            log.check("wipe records \(outcome) without dispatch", saved.first?.outcome == outcome
                      && store.read(now: now).value?.records.isEmpty == true)
        }
        for worker in [false, true] {
            let record = try seed(combined: true)
            let late = now + 86_401
            if worker {
                store.hostUpdates.invalidate()
                let waiting = try store.hostWaitTick(record, now: late)
                log.check("worker stops waiting", !waiting)
                log.check("worker abandons even an authorized step", store.read(now: late).value?.find(record.id)?.app?.outcome == "host_gone")
            }
            try store.accept(report(record.generation, [receipt(record, "done")]), now: late)
            let corrected = store.read(now: late).value?.find(record.id)
            let retry = UpgradeIntent.Authorization(id: record.id, step_gen: 1, offer_id: "A", claim: "first",
                                                    txn: "reserved", generation: record.generation)
            let refused = try store.authorize(retry, now: late)
            log.check("late receipt after worker=\(worker) corrects only app", corrected?.app?.state == .done
                      && corrected?.cli?.outcome == "prerequisite_failed" && corrected?.active == false && refused == .superseded)
        }
        let expired = try seed()
        store.hostUpdates.invalidate()
        _ = try store.hostWaitTick(expired, now: now + 86_401)
        try store.accept(report(expired.generation, [receipt(expired, "rolled_back")]), now: now + 32 * 86_400)
        let history = try store.withFiles { try $0.retiredTransactions() }
        log.check("receipt at history expiry survives pruning", history.contains { $0.id == expired.id && $0.outcome == "rolled_back" })
        let last = try seed()
        let terminal = report(last.generation, [receipt(last, "done")])
        HostDir.failReplaceFlushForTesting = { $0 == last.id + ".json" }
        for attempt in 1...2 {
            do {
                try store.accept(terminal, now: now)
                log.check("uncertain receipt \(attempt) not acknowledged", false)
            } catch is UpgradeIntentStore.Uncertain {
                log.check("uncertain receipt \(attempt) visible only", store.read(now: now).value?.find(last.id)?.outcome == "done")
            }
        }
        HostDir.failReplaceFlushForTesting = nil
        try store.accept(terminal, now: now)
        let current = try seed(authorized: false)
        try store.accept(report(current.generation, [receipt(current, "released", "other")]), now: now)
        log.check("foreign release cannot retire wanted claim", store.read(now: now).value?.active?.app?.stepGen == 1)
        try validateHostBatch(log, manager: manager, store: store, record: current, now: now)
        try authorityAndProjection(log, record: current, store: store, now: now)
        try await hostShutdown(log, manager: manager, store: store, record: current)
    }

    @MainActor private func validateHostBatch(_ log: HostCheckLog, manager: ConversationManager,
                                             store: UpgradeIntentStore, record: UpgradeIntent, now: Int) throws {
        let generation = record.generation
        var wire: [String: Any] = ["ref": "r", "generation": generation, "updater": "unavailable",
            "adoption_id": Self.testAdoptionID,
            "launch": ["instance_id": HostContext.instanceID, "image": HostContext.image] as [String: Any],
            "host_api_max": 1, "notices_acked": [], "steps": [],
            "app": ["version": "1", "sequence": 1, "offer": NSNull(), "check": "none", "checked_at": NSNull()] as [String: Any]]
        func send() -> String? {
            manager.updateRequestForTesting("host_updates_report", wire, store: store)["refused"] as? String
        }
        for verb in ["upgrade_request", "upgrade_get", "upgrade_cancel", "upgrade_authorize"] {
            let frame: [String: Any] = ["generation": generation, "ref": "r", "id": 42, "origin": "terminal"]
            let answer = manager.updateRequestForTesting(verb, frame, store: store)
            log.check("mistyped id on \(verb)", answer["refused"] as? String == "request_unreadable")
        }
        let first: [String: Any] = ["id": record.id, "step_gen": 1, "state": "failed", "txn": NSNull(), "outcome": "failed"]
        let cases: [(String, Any?, String)] = [("txn", "bad txn", "invalid_report"), ("txn", nil, "request_unreadable"),
            ("outcome", nil, "request_unreadable"), ("step_gen", 0, "invalid_report"), ("step_gen", true, "request_unreadable"),
            ("step_gen", -1, "invalid_report"), ("state", "unlisted", "invalid_report")]
        for (field, value, code) in cases {
            var bad = first
            bad[field] = value
            if field == "state" { bad["outcome"] = value }
            wire["steps"] = [first, bad]
            log.check("batch refuses \(field) before negative or terminal mutation", send() == code
                      && store.hostUpdates.current.managed && store.read(now: now).value?.active?.app == record.app)
        }
        guard let positive = store.hostUpdates.current.report else { throw ExitCode(1) }
        for negative in ["leaving", "unavailable"] {
            store.hostUpdates.record(positive, now: now)
            wire["steps"] = []
            wire["updater"] = negative
            guard manager.beginMindRestore() else { throw ExitCode(1) }
            let result = send()
            manager.endMindRestore()
            log.check("one \(negative) report during restore clears management only", result == "busy"
                      && !store.hostUpdates.current.managed && store.hostUpdates.current.offer == nil
                      && store.read(now: now).value?.active?.app == record.app)
        }
        store.hostUpdates.record(positive, now: now)
        let auth = UpgradeIntent.Authorization(id: record.id, step_gen: 1, offer_id: "A", claim: "claim",
                                               txn: "reserved", generation: generation)
        if let refusal = try store.authorize(auth, now: now) { throw refusal }
        for state in ["released", "expired", "done", "failed"] {
            var bad = first
            bad["state"] = state
            bad["outcome"] = state
            wire["steps"] = [bad]
            log.check("authorized \(state) requires non-null txn", send() == "invalid_report"
                      && store.hostUpdates.current.managed && store.read(now: now).value?.active?.transactionID == "reserved")
        }
    }

    @MainActor private func authorityAndProjection(_ log: HostCheckLog, record: UpgradeIntent,
                                                  store: UpgradeIntentStore, now: Int) throws {
        let phone = UpgradeAuthority.phone(device: "p", pairing: "pair", generation: 1, link: "link", wipe: 0)
        let url = HostStoredState.settingsFile
        let before = try? Data(contentsOf: url)
        defer {
            if let before { try? before.write(to: url) } else { try? FileManager.default.removeItem(at: url) }
        }
        try Data("{".utf8).write(to: url)
        let selection = UpgradeObservation.verified(Self.manifest(), now: now, floor: nil).selection
        var combined = record
        combined.selection.cli = selection.cli
        combined.steps.insert(.init(kind: .cli, state: .waiting), at: 0)
        combined.grants.append(.init(authority: .terminal, steps: [.cli]))
        _ = combined.join(id: HostContext.newInstanceID(), authority: phone, wanted: .init(offerID: "B"), now: now)
        let cli = try UpgradeAuthority.serialized(combined.grants, for: .cli) { combined.authorize(now: now) }
        log.check("excluded phone cannot block terminal authority", combined.valid && cli && combined.grants.last?.steps == [])
        log.check("combined free guidance", combined.waitingFor == "free" && combined.line.contains("/upgrade cancel " + record.id))
        for failure in ["stuck_recovery", "unknown_outcome", "superseded"] {
            var copy = combined
            copy.finish(failure == "superseded" ? .superseded : .failed, code: failure, now: now)
            log.check("combined \(failure) stops app with guidance", copy.valid && copy.app?.outcome == "not_started"
                      && copy.line.contains(failure == "superseded" ? "Look again" : "briglia upgrade --recover"))
        }
        combined.finish(.done, code: "done", now: now)
        log.check("combined host guidance", combined.waitingFor == "host" && combined.line.contains("Waiting for Briglia for Mac")
                  && combined.line.contains("/upgrade cancel " + record.id))
        let request = UpgradeIntent.Authorization(id: record.id, step_gen: 1, offer_id: "A", claim: "claim", txn: "txn", generation: record.generation)
        var relevant = combined.grants
        relevant[relevant.count - 1].steps = [.app]
        log.check("relevant phone still needs strict settings", refuses(.busy) {
            _ = try UpgradeAuthority.serialized(relevant, for: .app) { true }
        })
        do {
            let lock = StoragePaths.configRoot.appendingPathComponent("secrets.lock")
            let saved = StoragePaths.configRoot.appendingPathComponent(UUID().uuidString)
            let fm = FileManager.default
            try fm.moveItem(at: lock, to: saved)
            defer {
                try? fm.removeItem(at: lock)
                try? fm.moveItem(at: saved, to: lock)
            }
            try fm.createDirectory(at: lock, withIntermediateDirectories: false)
            log.check("persistent settings lock failure is not contention", refuses(.unreadable) {
                _ = try UpgradeAuthority.serialized(relevant, for: .app) { true }
            })
        }
        let unblocked = try UpgradeAuthority.serialized(relevant, for: .cli) { true }
        log.check("app-only phone doesn't block engine publication", unblocked)
        combined.steps[1].state = .claimed
        for state in [UpgradeIntent.State.claimed, .authorized] {
            if state == .authorized {
                let result = try UpgradeAuthority.serialized(combined.grants, for: .app) {
                    combined.authorizeApp(request, host: store.hostUpdates.current, now: now)
                }
                log.check("excluded phone cannot block app authorization", result == nil)
            }
            try store.withFiles { try $0.save(combined) }
            let status = UpgradeStatus(now: now, blocked: false, store: store)
            let active = status.host["active"] as? [String: Any]
            log.check("combined \(state) runs on both surfaces", active?["waiting_for"] is NSNull
                      && status.phone?.member("active")?.member("waiting_for") == .null && combined.valid)
        }
    }

    @MainActor private func hostShutdown(_ log: HostCheckLog, manager: ConversationManager,
                                        store: UpgradeIntentStore, record: UpgradeIntent) async throws {
        let owner = try InstanceLease.acquire(label: "host-wait").get()
        defer { owner.release() }
        manager.upgradeOwner = owner
        let session = TerminalSession(sweepLeftoversAtEntry: false)
        await session.inputForTesting("/status", on: manager)
        manager.scheduleHostWait(record)
        let wait = manager.upgradeHostWait
        let key = UUID()
        manager.upgradeReportTasks[key] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            manager.upgradeReportTasks[key] = nil
        }
        await session.finishTerminalUpdates()
        let reply = manager.updateRequestForTesting("host_updates_report", ["ref": "r", "generation": record.generation], store: store)
        manager.scheduleHostWait(record)
        log.check("shutdown joins host work and excludes report resumption", wait?.isCancelled == true
                  && manager.upgradeHostWait == nil && manager.upgradeReportTasks.isEmpty && reply["refused"] as? String == "busy")
    }
}

extension UpgradeIntentSelftest {
    @MainActor func ordinaryResultChecks(_ log: HostCheckLog) throws {
        let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpgradeIntentStore(root: root)
        let now = Self.instant
        let epoch = try store.startup(now: now).epoch
        let unspent = epoch.issue(now: now)
        for (index, code) in ["done", "unknown_outcome", "rolled_back"].enumerated() {
            let at = now + index
            let origin: UpgradeIntent.OrdinaryOrigin = index == 1 ? .telegram : .terminal
            let result = OrdinaryUpgradeResult(epoch: epoch, origin: origin, started: at)
            result.code = code
            result.save(now: at, store: store)
            let status = UpgradeStatus(now: at, blocked: false, store: store)
            let last = status.snapshot?.records.max { $0.updated < $1.updated }
            let settled = status.phone?.member("settled")
            log.check("ordinary \(code) is read-only history under budget", last?.ordinaryOrigin == origin
                      && last?.cli?.outcome == code && last?.recipients == 0 && last?.grants.isEmpty == true
                      && status.snapshot?.active == nil && settled?.member("origin") == .string(origin.rawValue)
                      && (status.phone?.encoded().utf8.count ?? 769) <= 768)
        }
        let late = UpgradeStatus(now: now + 2 + 7 * 86400, blocked: false, store: store)
        log.check("seven-day card expiry, no admission consumed", late.phone != nil && late.phone?.member("settled") == nil
                  && store.read(now: now).value?.epoch.accepts(unspent, now: now) == true)
        let expired = try store.startup(now: now + 31 * 86400)
        log.check("ordinary expiry never advances admission watermark", expired.records.isEmpty && expired.epoch.expiredThrough == nil)
        let result = OrdinaryUpgradeResult(epoch: epoch, origin: .telegram, started: now)
        result.save(now: now, store: store)
        _ = store.wipe(isDefault: true) { .done(note: nil) }
        result.save(now: now, store: store)
        log.check("ordinary result removed and late completion fenced by wipe", store.read(now: now).value?.records.isEmpty == true)
    }
}
