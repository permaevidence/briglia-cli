import Foundation

extension UpgradeIntentSelftest {
    @MainActor func receiverContractChecks(_ log: HostCheckLog) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("scripts/fixtures/c2-receiver-contract/c2_receiver_contract.json"))
        let digest = ReleaseSecurity.digest(data)
        guard digest == "f668bc0965a3c3e11f8ed59c9e23c1bf38ae0d788162fda497efde6279d2a3a2" else {
            return log.check("C2 receiver contract SHA-256", false, digest)
        }
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return log.check("C2 receiver contract table", false)
        }
        log.check("C2 receiver contract has 45 accepted and 87 refused rows",
                  rows.count == 132 && rows.filter { $0["result"] as? String == "ok" }.count == 45
                    && rows.filter { ($0["result"] as? String)?.hasPrefix("refused: ") == true }.count == 87)

        let manager = ConversationManager()
        manager.upgradeClock = { Self.instant }
        defer { HostContext.setForTesting(nil) }
        for (index, row) in rows.enumerated() {
            let label = "C2 receiver \(index + 1) " + (row["name"] as? String ?? "unnamed")
            do {
                guard let expected = row["result"] as? String, let managed = row["managed"] as? Bool else {
                    throw ContractError.malformed
                }
                let actual = try receiveContractRow(row, manager: manager)
                log.check(label, actual.result == expected && actual.managed == managed,
                          "expected \(expected), managed=\(managed), got \(actual.result), managed=\(actual.managed)")
            } catch {
                log.check(label, false, "\(error)")
            }
        }
    }

    private enum ContractError: Error {
        case malformed, startState, admission, status
        case grammar(String, String), after(String), change(String)
    }

    @MainActor private func receiveContractRow(_ row: [String: Any],
                                              manager: ConversationManager) throws -> (result: String, managed: Bool) {
        guard let start = row["start"] as? [String: Any], let request = row["request"] as? [String: Any],
              let generation = start["generation"] as? Int, let managed = start["managed"] as? Bool,
              start["token"] as? String == "$token", let type = request["type"] as? String else {
            throw ContractError.malformed
        }
        let offerID = start["offer_id"] as? String
        let binding = start["adoption_id"] as? String
        let reported = start["reported_adoption_id"] as? String
        guard start["adoption_id"] == nil || UpgradeGeneration.hex(binding ?? ""),
              start["reported_adoption_id"] == nil || UpgradeGeneration.hex(reported ?? "") else {
            throw ContractError.malformed
        }
        let seedAdoption = reported ?? binding ?? Self.testAdoptionID
        let known = start["intent"] as? Bool == true
        let replay = start["replay"] as? Bool == true
        let state = start["state"] as? String ?? (managed ? "claimed" : "wanted")
        let seedAfterReport = start["seedAfterReport"] as? Bool == true
        let now = Self.instant
        let parent = HostPeer.Parent(pid: 7, seconds: 12345, micros: 123)
        var host = HostContractLab.hostedState()
        host.features.insert("unified_updates")
        host.parent = parent
        HostContext.setForTesting(host)
        let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpgradeIntentStore(root: root, hostUpdates: HostUpdates(currentParent: { parent }))
        let initial = try store.startup(now: now).epoch
        guard initial.generation == 0 else { throw ContractError.startState }
        // A known app intent must be ready for step 1, with no pending engine prerequisite.
        let manifest = known ? Self.manifest(version: adaCLIVersion, sequence: adaCLIReleaseSequence) : Self.manifest()
        let check = UpgradeObservation.verified(manifest, now: now, floor: nil)
        try store.withFiles { files in
            if generation != 0 { try files.write(UpgradeGeneration(generation: generation), "generation") }
            try files.write(check, "check.json")
        }

        func offer(_ id: String) -> HostReport.Offer {
            .init(offer_id: id, version: "2", sequence: 2, host_api: 1)
        }
        func report(_ id: String?, updater: String = "ok", steps: [HostReport.Receipt] = []) throws {
            let app = HostReport.App(version: "1", sequence: 1, offer: id.map(offer), checked_at: 10, check: "ok")
            try store.accept(.init(generation: generation, adoption_id: seedAdoption, launch: .current, updater: updater, host_api_max: 1,
                                   app: app, steps: steps, notices_acked: []), now: now)
        }
        func status() -> UpgradeStatus { UpgradeStatus(now: now, blocked: false, store: store) }
        var previous: String?
        if let prior = start["previous_offer_id"] as? String {
            try report(prior)
            previous = status().host["token"] as? String
        }
        // Existing intents keep their original offer when the host leaves or reports a replacement.
        let originalOffer = known && (seedAfterReport || offerID == nil) ? "A" : offerID
        if managed || known || replay { try report(seedAfterReport ? offerID : originalOffer) }
        guard let id = status().host["upgrade_token"] as? String else { throw ContractError.status }
        if seedAfterReport {
            // Seed after B so report processing cannot supersede A before the authorization under test.
            guard known, let originalOffer, originalOffer != offerID,
                  request["offer_id"] as? String == originalOffer else { throw ContractError.startState }
            var intent = UpgradeIntent(id: id, generation: generation, now: now,
                                       selection: UpgradeSelection(offerID: originalOffer), authority: .app)
            intent.offer = offer(originalOffer)
            intent.lastHostAt = now
            try store.withFiles { try $0.save(intent) }
        } else if known || replay {
            guard let saved = try store.admit(now: now, generation: generation, id: id, authority: .app,
                                              token: nil, offerID: originalOffer, bindCurrent: false),
                  saved.intent.id == id, !known || saved.intent.appReady else { throw ContractError.admission }
            if known, state != "wanted", let originalOffer {
                try report(originalOffer, steps: [.init(id: id, step_gen: 1, state: "claimed", txn: nil,
                                                       outcome: nil, claim: "claim")])
                if state == "authorized" {
                    let auth = UpgradeIntent.Authorization(id: id, step_gen: 1, offer_id: originalOffer,
                                                           claim: "claim", txn: "txn", generation: generation)
                    if let refusal = try store.authorize(auth, now: now) { throw refusal }
                } else if state == "cancelled" {
                    _ = try store.cancel(now: now, generation: generation, id: id)
                }
            }
            if !managed { try report(nil, updater: "unavailable") }
            // Setup claims use current management. Restore the step's own
            // binding, which may predate that management or be absent.
            if known, state != "wanted", binding != seedAdoption {
                try store.transaction(now: now) { files, view in
                    guard var intent = view.find(id) else { throw ContractError.startState }
                    intent.adoptionID = binding
                    try files.save(intent)
                }
            }
        }
        let before = status()
        let displayed = before.host
        guard let snapshot = before.snapshot, snapshot.epoch.generation == generation,
              (snapshot.find(id) != nil) == (known || replay),
              displayed["managed"] as? Bool == managed, before.management.offer?.offer_id == offerID,
              before.management.report?.adoption_id == (managed || known || replay ? seedAdoption : nil),
              let token = displayed["token"] as? String, previous != token else { throw ContractError.startState }
        if known {
            guard let intent = snapshot.find(id), let app = intent.app, intent.offer?.offer_id == originalOffer,
                  app.state.rawValue == state, app.stepGen == 1, intent.appReady == (state != "cancelled"),
                  app.outcome == (state == "cancelled" ? "cancelled_user" : nil),
                  intent.claim == (state == "wanted" ? nil : "claim"),
                  intent.adoptionID == (state == "wanted" ? nil : binding),
                  intent.transactionID == (state == "authorized" ? "txn" : nil) else { throw ContractError.startState }
        }

        // Add the transport ref omitted by the table. Preserve missing fields, explicit nulls and JSON booleans.
        // In particular, never fill in or replace the request's adoption_id from setup.
        var wire = request
        wire["ref"] = "c2"
        if var launch = wire["launch"] as? [String: Any], launch["instance_id"] as? String == "$instance" {
            launch["instance_id"] = HostContext.instanceID
            wire["launch"] = launch
        }
        if let name = wire["id"] as? String, name == "$id" || (known && name == "intent") { wire["id"] = id }
        if known, var steps = wire["steps"] as? [[String: Any]] {
            for i in steps.indices where steps[i]["id"] as? String == "intent" { steps[i]["id"] = id }
            wire["steps"] = steps
        }
        if wire["token"] as? String == "$token" { wire["token"] = token }
        if wire["token"] as? String == "$previous" {
            guard let previous else { throw ContractError.status }
            wire["token"] = previous
        }
        let reply = manager.updateRequestForTesting(type, wire, store: store)
        let after = status()
        guard let saved = after.snapshot, saved.epoch.generation == generation,
              let resulting = after.host["managed"] as? Bool else {
            throw ContractError.status
        }
        // Check fresh post-initial admissions independently of the table's row order.
        if type == "upgrade_request", row["result"] as? String == "ok", !replay, generation != 0 {
            let selectedOffer = request["offer_id"] as? String
            let includesApp = selectedOffer != nil
            let kinds: [UpgradeIntent.Kind] = includesApp ? [.cli, .app] : [.cli]
            guard let admitted = saved.find(id), admitted.steps.map(\.kind) == kinds,
                  admitted.selection.cli == check.selection.cli,
                  admitted.selection.offerID == selectedOffer,
                  admitted.grants.first?.steps == kinds else { throw ContractError.admission }
        }
        if let grammar = row["grammar"] { try checkContractGrammar(grammar, id: id) }
        let adoption = row["phase"] as? String == "adoption" || row["bindAdoption"] != nil || row["skipReceipts"] != nil
        if adoption || row["after"] != nil || row["change"] != nil {
            guard let prior = snapshot.find(id), let record = saved.find(id) else { throw ContractError.status }
            if reply["refused"] != nil {
                guard record.adoptionID == prior.adoptionID,
                      after.management.report?.adoption_id == before.management.report?.adoption_id else {
                    throw ContractError.after("refusal changed adoption")
                }
            }
            if adoption {
                try checkContractAdoption(row, request: wire, before: prior, after: record, management: after.management)
            }
            try checkContractTransition(row, request: wire, before: prior, after: record)
            if type == "upgrade_cancel", reply["ok"] as? Bool == true {
                guard let intent = reply["intent"] as? [String: Any], intent["id"] as? String == id,
                      let steps = intent["steps"] as? [[String: Any]],
                      let app = steps.first(where: { $0["kind"] as? String == "app" }),
                      app["state"] as? String == record.app?.state.rawValue else {
                    throw ContractError.after("cancellation reply disagrees with stored intent")
                }
            }
        }
        return (contractResult(reply, type: type, id: id), resulting)
    }

    // Compare the table's grammar to the validators used by the receiver.
    // Keep the date valid for each check so it cannot mask a vocabulary mismatch.
    private func checkContractGrammar(_ value: Any, id: String) throws {
        guard let grammar = value as? [String: Any], let updaters = grammar["updaters"] as? [String],
              let checks = grammar["checks"] as? [String] else { throw ContractError.malformed }
        func valid(_ updater: String, _ check: String) -> Bool {
            let app = HostReport.App(version: "1", sequence: 1, offer: nil,
                                     checked_at: check == "none" ? nil : 10, check: check)
            return HostReport(generation: 4, adoption_id: Self.testAdoptionID, launch: .current, updater: updater, host_api_max: 1,
                              app: app, steps: [], notices_acked: []).valid
        }
        for word in updaters + checks + ["", "unknown", "busy", "OK"] {
            guard valid(word, "ok") == updaters.contains(word) else { throw ContractError.grammar("updaters", word) }
            guard valid("ok", word) == checks.contains(word) else { throw ContractError.grammar("checks", word) }
        }

        func compare(_ key: String, _ samples: [String], _ accepts: (String) -> Bool) throws {
            guard let pattern = grammar[key] as? String else { throw ContractError.malformed }
            let regex = try NSRegularExpression(pattern: pattern)
            for sample in samples {
                let full = NSRange(sample.startIndex..<sample.endIndex, in: sample)
                let matches = regex.firstMatch(in: sample, range: full)?.range == full
                guard matches == accepts(sample) else { throw ContractError.grammar(key, sample) }
            }
        }
        let version = "1" + String(repeating: "a", count: 31)
        let identifier = String(repeating: "~", count: 256)
        let part = String(repeating: "a", count: 24)
        try compare("version", ["", "1", "2.0+Az-dev", "x", "1_2", version, version + "0"], HostReport.version)
        try compare("identifier", ["", "!", "bad id", "é", "a\n", identifier, identifier + "!"], HostReport.identifier)
        try compare("failureCode", ["", "a_0", "download:offline", "BAD-CODE", ":a", "a:", "a:b:c", "a\n",
                                    part + ":" + part, part + "a", "a:" + part + "a"], HostReport.Receipt.failureCode)
        let hex = String(repeating: "f", count: 31)
        try compare("admissionID", [id, hex, hex + "0", hex + "A", hex + "g", hex + "00", "unissued"]) {
            UpgradeGeneration.hex($0)
        }
    }

    private func checkContractAdoption(_ row: [String: Any], request: [String: Any],
                                       before: UpgradeIntent, after: UpgradeIntent, management: HostUpdates.View) throws {
        guard row["phase"] as? String == "adoption", request["type"] as? String == "host_updates_report",
              let bind = row["bindAdoption"] as? Bool, let skip = row["skipReceipts"] as? Bool,
              let reported = request["adoption_id"] as? String, let steps = request["steps"] as? [[String: Any]],
              let prior = before.app, let app = after.app else { throw ContractError.malformed }
        guard management.report?.adoption_id == reported else { throw ContractError.after("reported adoption") }

        // A release transfers management but retires the old generation's binding.
        // A wanted step has no durable binding until its next claim or authorization.
        let binding: String? = bind ? (app.state == .wanted ? nil : reported) : before.adoptionID
        guard after.adoptionID == binding else { throw ContractError.change("bindAdoption") }

        // Adoption rows carry either no receipts or one matching terminal receipt.
        guard let receipt = steps.first else {
            guard app == prior else { throw ContractError.after("empty adoption report changed the step") }
            return
        }
        guard steps.count == 1, receipt["id"] as? String == before.id, receipt["step_gen"] as? Int == prior.stepGen,
              receipt["txn"] as? String == before.transactionID, let state = receipt["state"] as? String,
              HostReport.Receipt.terminal.contains(state), let outcome = receipt["outcome"] as? String else {
            throw ContractError.malformed
        }
        if skip {
            guard !app.state.terminal, app.outcome == nil else {
                throw ContractError.after("skipReceipts=true, got \(app.state.rawValue) for \(state) receipt")
            }
        } else if app.outcome != outcome || !app.state.terminal {
            throw ContractError.after("skipReceipts=false, expected \(outcome), got \(app.state.rawValue)")
        }
    }

    private func checkContractTransition(_ row: [String: Any], request: [String: Any],
                                         before: UpgradeIntent, after: UpgradeIntent) throws {
        guard let prior = before.app, let app = after.app, before.id == after.id,
              let expected = row["after"] as? [String: Any] else { throw ContractError.malformed }
        // Read the stored outcome, including private failure codes hidden by the public projection.
        let actual: [String: Any] = [
            "state": app.state.rawValue, "step_gen": app.stepGen,
            "outcome": app.outcome.map { $0 as Any } ?? NSNull(),
            "claim": after.claim.map { $0 as Any } ?? NSNull(),
            "txn": after.transactionID.map { $0 as Any } ?? NSNull()
        ]
        guard NSDictionary(dictionary: actual).isEqual(to: expected) else {
            throw ContractError.after("expected \(expected), got \(actual)")
        }
        guard let value = row["change"] else { return }
        guard let change = value as? [String: Any] else { throw ContractError.malformed }
        // Each change in the pinned table has either one receipt or a top-level command.
        let source = (request["steps"] as? [[String: Any]])?.first ?? request
        let receiptCode = source["outcome"] as? String ?? source["state"] as? String
        for (key, value) in change {
            let matches: Bool
            switch key {
            case "state":
                matches = prior.state != app.state && app.state.rawValue == (value as? String)
            case "outcome":
                let code = value as? String == "$code" ? receiptCode : value as? String
                matches = code != nil && app.outcome == code
            case "aggregate":
                matches = after.outcome == (value as? String) && after.aggregate == after.outcome
            case "advance":
                matches = value as? Bool == true && app.stepGen == prior.stepGen + 1
                    && after.claim == nil && after.transactionID == nil && after.authorizationImage == nil
            case "bindClaim":
                matches = value as? Bool == true && after.claim != nil && after.claim == (source["claim"] as? String)
            case "bindTxn":
                matches = value as? Bool == true && after.transactionID != nil
                    && after.transactionID == (source["txn"] as? String) && after.authorizationImage == .current
            default: throw ContractError.malformed
            }
            if !matches { throw ContractError.change(key) }
        }
    }

    private func contractResult(_ reply: [String: Any], type: String, id: String) -> String {
        if let code = reply["refused"] as? String, reply["ok"] as? Bool == false {
            return "refused: " + code
        }
        // Successful lookups return the intent directly, without an ok field.
        if type == "upgrade_get" {
            if reply["refused"] == nil, reply["ok"] == nil,
               let intent = reply["intent"] as? [String: Any], intent["id"] as? String == id { return "ok" }
        } else if reply["ok"] as? Bool == true, reply["refused"] == nil {
            return "ok"
        }
        return "unexpected reply \(reply)"
    }
}
