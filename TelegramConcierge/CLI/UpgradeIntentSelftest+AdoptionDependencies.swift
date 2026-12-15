import ArgumentParser
import Foundation

extension UpgradeIntentSelftest {
    @MainActor func adoptionDependencyChecks(_ log: HostCheckLog) async throws {
        let parent = HostPeer.Parent(pid: 8, seconds: 12345, micros: 123)
        var host = HostContractLab.hostedState()
        host.features.insert("unified_updates")
        host.parent = parent
        let other = String(repeating: "b", count: 32)
        let now = Self.instant
        let offer = HostReport.Offer(offer_id: "A", version: "2", sequence: 2, host_api: 2)
        let clock = Clock()
        let owner = try InstanceLease.acquire(label: "adoption-dependency").get()
        UpgradeWork.shared.useClockForTesting { Double(clock.now) }
        defer {
            owner.release()
            UpgradeWork.shared.useClockForTesting { ProcessInfo.processInfo.systemUptime }
            ConversationManager.upgradeFetchForTesting = nil
            HostContext.setForTesting(nil)
        }
        // Share the isolated child's data root with the real worker. Only
        // the authenticated parent is supplied by the fixture.
        let store = UpgradeIntentStore(root: UpgradeIntentStore.live.root, hostUpdates: HostUpdates(currentParent: { parent }))
        guard case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
        let epoch = try store.startup(now: now).epoch
        enum Path: CaseIterable { case first, later, same, cancelled, independent, leaving, staleLeaving, independentLeaving }
        for path in Path.allCases {
            host.maximum = 1
            HostContext.setForTesting(host)
            let id = epoch.issue(now: now)
            func report(_ adoption: String, _ steps: [HostReport.Receipt] = [], updater: String = "ok") throws {
                try store.accept(.init(generation: epoch.generation, adoption_id: adoption, launch: .current,
                    updater: updater, host_api_max: host.maximum,
                    app: .init(version: "1", sequence: 1, offer: offer, checked_at: now, check: "ok"),
                    steps: steps, notices_acked: []), now: now)
            }
            func read() throws -> UpgradeIntent {
                guard let record = try store.startup(now: now).find(id) else { throw ExitCode(1) }
                return record
            }
            try report(Self.testAdoptionID)
            var check = UpgradeObservation.verified(Self.manifest(), now: now, floor: nil)
            check.minimumHostAPI = 2
            var record = UpgradeIntent(id: id, generation: epoch.generation, now: now,
                                       selection: store.hostUpdates.current.selection(check), authority: .app)
            record.offer = offer
            record.lastHostAt = now
            record.plan(check, now: now, maximum: path == .independent || path == .independentLeaving ? 2 : 1)
            if path == .independent { record.finish(.done, code: "done", now: now) }
            try store.withFiles { try $0.save(record) }
            if path == .independentLeaving {
                try report(other, updater: "leaving")
                let remaining = try read()
                log.check("leaving keeps an independent CLI grant executable", remaining.cliReady
                          && remaining.app?.outcome == "leaving" && remaining.grants.first?.steps.contains(.cli) == true)
                _ = try store.cancel(now: now, generation: epoch.generation, id: id)
                continue
            }
            let request = UpgradeIntent.Authorization(id: id, step_gen: 1, offer_id: "A", claim: "first",
                                                       txn: "reserved", generation: epoch.generation)
            let leaving = path == .leaving || path == .staleLeaving
            if leaving {
                try report(Self.testAdoptionID, [.init(id: id, step_gen: 1, state: "claimed", txn: nil,
                                                      outcome: "claimed", claim: "first")])
            } else {
                guard try store.authorize(request, now: now) == nil else { throw ExitCode(1) }
                if path == .cancelled { _ = try store.cancel(now: now, generation: epoch.generation, id: id) }
            }
            host.image += 1
            host.maximum = 2
            HostContext.setForTesting(host)
            guard store.hostUpdates.current.report == nil else { throw ExitCode(1) }
            if leaving {
                let stale = HostReport.Receipt(id: id, step_gen: 1, state: "failed", txn: nil, outcome: "failed")
                try report(other, path == .staleLeaving ? [stale] : [], updater: "leaving")
                let ended = try read()
                log.check("\(path) retires claim then cancels", !store.hostUpdates.current.managed
                          && ended.app?.stepGen == 2 && ended.claim == nil && ended.adoptionID == nil
                          && ended.app?.state == .cancelled && ended.app?.outcome == "leaving"
                          && ended.cli?.outcome == "prerequisite_failed" && !ended.active)
                try report(other)
                let again = try read()
                let refused = try store.authorize(request, now: now)
                log.check("\(path) cannot be re-offered", store.hostUpdates.current.managed && refused == .superseded
                          && again.steps == ended.steps && UpgradeStatus(now: now, blocked: false, store: store).host["app_step_wanted"] is NSNull)
                continue
            }
            let adoption = path == .same ? Self.testAdoptionID : other
            if path == .later { try report(other) }
            let done = HostReport.Receipt(id: id, step_gen: 1, state: "done", txn: "reserved", outcome: "done")
            try report(adoption, [done])
            let saved = try read()
            let replay = try store.authorize(request, now: now)
            try report(adoption, [done])
            let again = try read()
            log.check("\(path) preserves completion and replay decision", saved.app?.state == .done
                      && saved.app?.outcome == "done" && saved.transactionID == "reserved" && again.steps == saved.steps
                      && replay == (path == .same ? nil : .superseded))
            if path == .cancelled || path == .independent {
                log.check("\(path) leaves the terminal CLI unchanged",
                          saved.cli?.state == (path == .cancelled ? .cancelled : .done))
                continue
            }
            // Stop the positive control at the worker's real manifest fetch.
            // A different artifact cannot reach staging or publication.
            let manager = ConversationManager()
            manager.upgradeClock = { clock.now }
            clock.now += 120
            var fetches = 0
            ConversationManager.upgradeFetchForTesting = { fetches += 1; return Self.manifest(artifact: "b") }
            manager.activateUpgradeWorker(owner)
            let worker = manager.upgradeExecution
            await worker?.value
            manager.upgradeOwner = nil
            let after = try read()
            if path == .same {
                log.check("same adoption dispatches after replacement", saved.cliReady && worker != nil
                          && fetches == 1 && after.cli?.state == .superseded)
            } else {
                log.check("\(path) replacement evidence never dispatches", worker == nil && fetches == 0
                          && saved.cli?.state == .failed && saved.cli?.outcome == "prerequisite_failed"
                          && saved.outcome == "partial" && after.steps == saved.steps)
            }
        }
    }
}
