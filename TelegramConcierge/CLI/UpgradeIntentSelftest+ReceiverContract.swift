import Foundation

extension UpgradeIntentSelftest {
    @MainActor func receiverContractChecks(_ log: HostCheckLog) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("scripts/fixtures/c2-receiver-contract/c2_receiver_contract.json"))
        let digest = ReleaseSecurity.digest(data)
        guard digest == "46430d269ab4e34bf7827428b3fbaa9cdef7c1b6e7752d639ddc5295cc837ab9" else {
            return log.check("C2 receiver contract SHA-256", false, digest)
        }
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return log.check("C2 receiver contract table", false)
        }
        log.check("C2 receiver contract has 14 accepted and 56 refused rows",
                  rows.count == 70 && rows.filter { $0["result"] as? String == "ok" }.count == 14
                    && rows.filter { ($0["result"] as? String)?.hasPrefix("refused: ") == true }.count == 56)

        let manager = ConversationManager()
        manager.upgradeClock = { Self.instant }
        defer { HostContext.setForTesting(nil) }
        for (index, row) in rows.enumerated() {
            let label = "C2 receiver \(index + 1) " + (row["name"] as? String ?? "unnamed")
            do {
                guard let start = row["start"] as? [String: Any], let request = row["request"] as? [String: Any],
                      let expected = row["result"] as? String, let managed = row["managed"] as? Bool else {
                    throw ContractError.malformed
                }
                let actual = try receiveContractRow(start, request, manager: manager)
                log.check(label, actual.result == expected && actual.managed == managed,
                          "expected \(expected), managed=\(managed), got \(actual.result), managed=\(actual.managed)")
            } catch {
                log.check(label, false, "\(error)")
            }
        }
    }

    private enum ContractError: Error { case malformed, startState, admission, status }

    @MainActor private func receiveContractRow(_ start: [String: Any], _ request: [String: Any],
                                              manager: ConversationManager) throws -> (result: String, managed: Bool) {
        guard let generation = start["generation"] as? Int, let managed = start["managed"] as? Bool,
              start["token"] as? String == "$token", let type = request["type"] as? String else {
            throw ContractError.malformed
        }
        let offerID = start["offer_id"] as? String
        let known = start["intent"] as? Bool == true
        let replay = start["replay"] as? Bool == true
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

        func report(_ id: String?, updater: String = "ok", steps: [HostReport.Receipt] = []) throws {
            let offer = id.map { HostReport.Offer(offer_id: $0, version: "2", sequence: 2, host_api: 1) }
            let app = HostReport.App(version: "1", sequence: 1, offer: offer, checked_at: 10, check: "ok")
            try store.accept(.init(generation: generation, launch: .current, updater: updater, host_api_max: 1,
                                   app: app, steps: steps, notices_acked: []), now: now)
        }
        func status() -> UpgradeStatus { UpgradeStatus(now: now, blocked: false, store: store) }
        var previous: String?
        if let prior = start["previous_offer_id"] as? String {
            try report(prior)
            previous = status().host["token"] as? String
        }
        // Even after the host leaves, an existing intent retains its original offer.
        let originalOffer = known ? (offerID ?? "A") : offerID
        if managed || known || replay { try report(originalOffer) }
        guard let id = status().host["upgrade_token"] as? String else { throw ContractError.status }
        if known || replay {
            guard let saved = try store.admit(now: now, generation: generation, id: id, authority: .app,
                                              token: nil, offerID: originalOffer, bindCurrent: false),
                  saved.intent.id == id, !known || saved.intent.appReady else { throw ContractError.admission }
            if !managed {
                try report(nil, updater: "unavailable")
            } else if known {
                try report(offerID, steps: [.init(id: id, step_gen: 1, state: "claimed", txn: nil,
                                                 outcome: nil, claim: "claim")])
            }
        }
        let before = status()
        let displayed = before.host
        guard let snapshot = before.snapshot, snapshot.epoch.generation == generation,
              (snapshot.find(id) != nil) == (known || replay),
              displayed["managed"] as? Bool == managed, before.management.offer?.offer_id == offerID,
              let token = displayed["token"] as? String, previous != token else { throw ContractError.startState }
        if known {
            guard let intent = snapshot.find(id), intent.appReady, intent.app?.stepGen == 1,
                  intent.claim == (managed ? "claim" : nil) else { throw ContractError.startState }
        }

        // Add the transport ref omitted by the table. Preserve missing fields, explicit nulls and JSON booleans.
        var wire = request
        wire["ref"] = "c2"
        if var launch = wire["launch"] as? [String: Any], launch["instance_id"] as? String == "$instance" {
            launch["instance_id"] = HostContext.instanceID
            wire["launch"] = launch
        }
        if let name = wire["id"] as? String, name == "$id" || (known && name == "intent") { wire["id"] = id }
        if wire["token"] as? String == "$token" { wire["token"] = token }
        if wire["token"] as? String == "$previous" {
            guard let previous else { throw ContractError.status }
            wire["token"] = previous
        }
        let reply = manager.updateRequestForTesting(type, wire, store: store)
        let after = status()
        guard after.snapshot?.epoch.generation == generation, let resulting = after.host["managed"] as? Bool else {
            throw ContractError.status
        }
        return (contractResult(reply, type: type, id: id), resulting)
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
