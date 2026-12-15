import ArgumentParser
import Foundation

extension UpgradeIntentSelftest {
    @MainActor func adoptionChecks(_ log: HostCheckLog) throws {
        defer { HostContext.setForTesting(nil) }
        let original = Self.testAdoptionID
        let replacement = String(repeating: "b", count: 32)
        let manager = ConversationManager()
        let time = Clock()
        manager.upgradeClock = { time.now }
        let offer: [String: Any] = ["offer_id": "A", "version": "2", "sequence": 2, "host_api": 1]
        let app: [String: Any] = ["version": "1", "sequence": 1, "offer": offer, "check": "ok", "checked_at": Self.instant]
        enum Scenario: CaseIterable { case claimed, authorized, legacyClaim, legacyAuthorization, abandon, wipe }
        for scenario in Scenario.allCases {
            time.now = Self.instant
            let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            var host = HostContractLab.hostedState()
            host.features.insert("unified_updates")
            host.parent = HostPeer.Parent(pid: 8, seconds: 12345, micros: 123)
            func receiver() -> UpgradeIntentStore {
                HostContext.setForTesting(host)
                let parent = host.parent
                return UpgradeIntentStore(root: root, hostUpdates: HostUpdates(currentParent: { parent }))
            }
            var store = receiver()
            let epoch = try store.startup(now: time.now).epoch
            let id = epoch.issue(now: time.now)
            let manifest = Self.manifest(version: adaCLIVersion, sequence: adaCLIReleaseSequence)
            try store.withFiles { files in
                try files.write(UpgradeObservation.verified(manifest, now: time.now, floor: nil), "check.json")
            }
            func record() throws -> UpgradeIntent {
                guard let intent = store.read(now: time.now).value?.find(id) else { throw ExitCode(1) }
                return intent
            }
            func wanted() -> Any? { UpgradeStatus(now: time.now, blocked: false, store: store).host["app_step_wanted"] }
            func receipt(_ state: String, txn: Any = NSNull()) -> [String: Any] {
                ["id": id, "step_gen": 1, "state": state, "txn": txn, "outcome": state]
            }
            func frame(_ adoption: String, _ steps: [[String: Any]]) -> [String: Any] {
                ["ref": "r", "generation": epoch.generation, "adoption_id": adoption, "updater": "ok",
                 "launch": ["instance_id": host.instanceID, "image": host.image] as [String: Any],
                 "host_api_max": 1, "app": app, "steps": steps, "notices_acked": []]
            }
            func report(_ adoption: String, _ steps: [[String: Any]] = []) {
                let reply = manager.updateRequestForTesting("host_updates_report", frame(adoption, steps), store: store)
                log.check("\(scenario) report accepted", reply["ok"] as? Bool == true, "\(reply)")
            }
            func authorize(_ expected: String? = nil, step: Int = 1, claim: String = "first") {
                let request: [String: Any] = ["ref": "a", "generation": epoch.generation, "id": id,
                    "step_gen": step, "offer_id": "A", "claim": claim, "txn": "reserved"]
                let reply = manager.updateRequestForTesting("upgrade_authorize", request, store: store)
                log.check("\(scenario) authorization \(expected ?? "ok")", reply["ok"] as? Bool == (expected == nil)
                          && reply["refused"] as? String == expected, "\(reply)")
            }
            report(original)
            guard let admission = try store.admit(now: time.now, generation: epoch.generation, id: id,
                authority: .app, token: nil, offerID: "A", bindCurrent: false),
                admission.intent.appReady, admission.intent.adoptionID == nil else { throw ExitCode(1) }
            var claim = receipt("claimed")
            claim["claim"] = "first"
            let claimed = scenario == .claimed || scenario == .legacyClaim
            if claimed { report(original, [claim]) }
            if scenario == .abandon {
                report(original, [receipt("claimed")])
                let unnamed = try record()
                log.check("claim without a name binds the adoption before authorization",
                          unnamed.app?.state == .claimed && unnamed.claim == nil && unnamed.adoptionID == original)
            }
            if !claimed { authorize() } // Includes first binding directly from wanted (row 123).
            let initial = try record()
            log.check("\(scenario) binds the first adoption", initial.adoptionID == original
                      && initial.app?.state == (claimed ? .claimed : .authorized) && initial.claim == "first"
                      && initial.transactionID == (claimed ? nil : "reserved"))

            if scenario == .legacyClaim || scenario == .legacyAuthorization {
                var legacy = initial
                legacy.adoptionID = nil
                try store.withFiles { try $0.save(legacy) }
                store = receiver()
                if scenario == .legacyAuthorization { authorize("busy") }
                report(replacement)
                if scenario == .legacyAuthorization { authorize() }
                let bound = try receiver().startup(now: time.now).find(id)
                log.check("\(scenario) binds on first heartbeat after upgrade", bound?.adoptionID == replacement
                          && bound?.app == initial.app && bound?.claim == initial.claim && bound?.transactionID == initial.transactionID)
                continue
            }
            if scenario == .wipe {
                _ = store.wipe(isDefault: true) { .done(note: nil) }
                let view = try receiver().startup(now: time.now)
                let bytes = try store.withFiles { $0.directory.read(RetiredAppTransaction.file).value }
                guard let bytes, let evidence = try JSONSerialization.jsonObject(with: bytes) as? [[String: Any]],
                      let key = evidence.first else { throw ExitCode(1) }
                log.check("wipe clears bindings and preserves only the receipt key", view.records.isEmpty
                          && view.epoch.generation == epoch.generation + 1 && evidence.count == 1
                          && Set(key.keys) == ["id", "step", "transaction", "claimDigest"]
                          && key["id"] as? String == id && key["transaction"] as? String == "reserved")
                continue
            }
            if scenario == .claimed {
                var negative = frame(replacement, [receipt("failed")])
                negative["updater"] = "leaving"
                try malformedAdoptionChecks(log, manager: manager, store: store, wire: negative, record: initial)
            }
            for change in ["starter", "CLI"] {
                if change == "starter" {
                    host.parent = HostPeer.Parent(pid: 9, seconds: 12346, micros: 456)
                    host.instanceID = HostContext.newInstanceID()
                } else {
                    host.image += 1
                }
                store = receiver()
                let saved = try store.startup(now: time.now).find(id)
                log.check("\(scenario) binding survives \(change) replacement before heartbeat",
                          saved?.adoptionID == original && !store.hostUpdates.current.managed)
                if !claimed {
                    let replay = UpgradeIntent.Authorization(id: id, step_gen: 1, offer_id: "A", claim: "first",
                                                             txn: "reserved", generation: epoch.generation)
                    let refusal = try store.authorize(replay, now: time.now)
                    log.check("bound replay cannot bypass the first \(change) report", refusal != nil)
                    // §3.3 (coordinator 2026-12-14): an identical replay before the first
                    // authenticated report answers exactly `busy` on the wire (retry after the next report).
                    authorize("busy")
                }
                report(original)
                let same = try record()
                log.check("\(scenario) same adoption across \(change) replacement", same.app == initial.app
                          && same.claim == initial.claim && same.transactionID == initial.transactionID
                          && same.authorizationImage == initial.authorizationImage && same.adoptionID == original
                          && same.missingSince == nil && wanted() is NSNull)
                if !claimed { authorize() }
            }
            if claimed {
                report(replacement, [claim])
                let released = try record()
                let next = wanted() as? [String: Any]
                log.check("changed adoption releases the claim and offers the next generation",
                          released.app?.state == .wanted && released.app?.stepGen == 2 && released.claim == nil
                          && released.adoptionID == nil && released.transactionID == nil
                          && next?["id"] as? String == id && next?["step_gen"] as? Int == 2)
                authorize("superseded")
                authorize(step: 2, claim: "second")
                let rebound = try record()
                log.check("new generation binds independently", rebound.adoptionID == replacement && rebound.claim == "second")
                continue
            }
            report(replacement)
            let held = try record()
            log.check("different adoption cannot take an authorization", held.app == initial.app
                      && held.adoptionID == original && held.claim == initial.claim && held.transactionID == initial.transactionID
                      && held.authorizationImage == initial.authorizationImage && wanted() is NSNull)
            authorize("superseded")
            report(replacement, [receipt("done", txn: "other")])
            let unrelated = try record()
            log.check("unrelated evidence leaves authorization intact", unrelated.app == initial.app)
            report(replacement, [receipt("released", txn: "reserved"), receipt("expired", txn: "reserved")])
            let pending = try record()
            log.check("a different adoption cannot reopen the authorized step",
                      pending.app == initial.app && pending.transactionID == initial.transactionID && wanted() is NSNull)
            if scenario == .abandon {
                time.now += 86_399
                report(replacement)
                let waiting = try store.hostWaitTick(initial, now: time.now)
                time.now += 1
                let expired = try store.hostWaitTick(initial, now: time.now)
                let abandoned = try record()
                log.check("foreign management cannot extend the 24-hour wait", waiting && !expired
                          && store.hostUpdates.current.managed && abandoned.app?.outcome == "host_gone")
            }
            report(replacement, [receipt("done", txn: "reserved")])
            let reconciled = try record()
            log.check("\(scenario) matching evidence reconciles the old transaction",
                      reconciled.app?.state == .done && reconciled.outcome == "done" && wanted() is NSNull)
            authorize("superseded")
        }
    }

    @MainActor private func malformedAdoptionChecks(_ log: HostCheckLog, manager: ConversationManager,
        store: UpgradeIntentStore, wire: [String: Any], record: UpgradeIntent) throws {
        func stored() throws -> Data? {
            try store.withFiles { $0.intents.read(record.id + ".json").value }
        }
        let before = try stored()
        func reject(_ invalid: [String: Any], _ label: String, code: String = "request_unreadable") throws {
            let reply = manager.updateRequestForTesting("host_updates_report", invalid, store: store)
            let after = try stored()
            let host = store.hostUpdates.current
            log.check("\(label) refused before management or intent mutation", reply["refused"] as? String == code
                      && host.managed && host.report?.adoption_id == record.adoptionID && before != nil && before == after)
        }
        let id = Self.testAdoptionID
        let invalidIDs: [Any?] = [nil, NSNull(), 1, id.uppercased(), String(id.dropLast()), id + "a", String(id.dropLast()) + "g"]
        for value in invalidIDs {
            var bad = wire
            bad["adoption_id"] = value
            try reject(bad, "adoption_id \(String(describing: value))")
        }
        var stale = wire
        stale["adoption_id"] = nil
        stale["generation"] = "wrong"
        try reject(stale, "generation type before adoption", code: "stale_generation")
        stale["generation"] = record.generation + 1
        try reject(stale, "adoption before generation value")
        guard let first = (wire["steps"] as? [[String: Any]])?.first else { throw ExitCode(1) }
        for ending in ["\n", "\r\n"] {
            for offered in [false, true] {
                var invalid = wire
                guard var app = wire["app"] as? [String: Any], var offer = app["offer"] as? [String: Any] else {
                    throw ExitCode(1)
                }
                if offered {
                    offer["version"] = "2" + ending
                    app["offer"] = offer
                } else { app["version"] = "1" + ending }
                invalid["app"] = app
                try reject(invalid, "trailing \(ending.debugDescription) offered=\(offered)", code: "invalid_report")
            }
        }
        for value in [-1, Int.min] {
            var negative = wire
            negative["generation"] = value
            try reject(negative, "valid receipt with generation \(value)", code: "stale_generation")
            var malformed = first
            malformed["step_gen"] = 0
            negative["steps"] = [first, malformed]
            try reject(negative, "receipt grammar before \(value)", code: "invalid_report")
            negative["generation"] = "-1"
            try reject(negative, "mistyped generation before receipt grammar", code: "stale_generation")
        }
        for outcome in [nil, NSNull()] as [Any?] {
            var bad = wire
            var second = first
            second["outcome"] = outcome
            bad["steps"] = [first, second]
            try reject(bad, "second receipt outcome \(String(describing: outcome))")
        }
    }
}
