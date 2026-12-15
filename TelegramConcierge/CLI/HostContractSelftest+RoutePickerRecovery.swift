import Foundation

extension HostContractRoutePicker {
    static func recoveryCases(_ log: HostCheckLog, _ writer: SettingsWriter) async throws {
        let previous = SelectorAdmission.evidenceForTesting
        let oldHook = SettingsCallerRequests.afterAdmitForTesting
        let oldFailure = SettingsPendingStore.failWritesForTesting
        defer {
            SelectorAdmission.evidenceForTesting = previous
            SettingsCallerRequests.afterAdmitForTesting = oldHook
            SettingsPendingStore.failWritesForTesting = oldFailure
        }
        clock(1000)
        try install(goRuntime)
        let file = HostStoredState.settingsFile
        let pending = SettingsPendingStore.url
        let before = try Data(contentsOf: file)
        let picker = status()
        let first = try await prepare(request(String(vector.dropLast()) + "2", "opencode", "glm-5.3-flash", "low", from: picker))
        let second = try await prepare(request(String(vector.dropLast()) + "3", "opencode", "glm-5.3-flash", "low", from: picker))
        let lease = try InstanceLease.acquire(label: "selector recovery").get()
        defer { if lease.held { lease.release() } }
        guard SettingsCallerRequests.admit(first) == nil else { throw SettingsCommitError.refused("fixture admission") }
        let open = try Data(contentsOf: pending)
        let held = API.setupAPI("result", ["request_id": first.id])
        log.check("RP66 a read alone leaves an interrupted admission unresolved and writes no settings",
                  held?["state"] as? String == "uncertain" && held?["in_flight"] as? Bool == true
                  && held?["admission_closed"] == nil && (try? Data(contentsOf: pending)) == open
                  && (try? Data(contentsOf: file)) == before)
        try recoveryFailures(log, first, open)
        try SettingsRecovery.run()
        try await checkRecovered(log, first, writer, before, "before settings write")

        final class Observation { var liveProtected = false }
        let observation = Observation()
        SettingsCallerRequests.afterAdmitForTesting = {
            await MainActor.run {
                let deferred = (try? SettingsRecovery.run()) == nil
                let live = HostContractRoutePicker.lookup(second.id)
                observation.liveProtected = deferred && live["in_flight"] as? Bool == true && live["admission_closed"] == nil
                SettingsPendingStore.failWritesForTesting = true
            }
        }
        let saved = await OfflineOwner.writer.commit(second)
        SettingsCallerRequests.afterAdmitForTesting = oldHook
        SettingsPendingStore.failWritesForTesting = oldFailure
        let bytes = try Data(contentsOf: file)
        let failed = lookup(second.id)
        let doc = try SettingsPendingStore.read()
        log.check("RP67 borrowed lease cannot recover a live writer, failed receipt after a real unjournaled write stays open",
                  observation.liveProtected && saved.state == .applied && bytes != before && doc.attempts.isEmpty
                  && KeychainHelper.load(key: KeychainHelper.openAICompatibleReasoningEffortKey) == "low"
                  && failed["in_flight"] as? Bool == true && (failed["message"] as? String)?.contains("restart") == true)
        // A standalone owner, with no daemon, runs the same recovery before
        // its own operation. No ticket of this name exists.
        lease.release()
        let standalone = API.setupAPI("cancel", ["ticket": "rp-missing-ticket"])
        log.check("RP68 offline owner recovered without needing a running daemon", API.code(standalone) == "not_found")
        try await checkRecovered(log, second, writer, bytes, "after settings write")
        try recoveryEvidence(log, second)
    }

    static func recoveryFailures(_ log: HostCheckLog, _ change: PreparedChange, _ bytes: Data) throws {
        let fm = FileManager.default
        let lock = SettingsPendingStore.lockURL
        let spare = lock.appendingPathExtension("rp-saved")
        let url = SettingsPendingStore.url
        clock(1360)
        let never = String(vector.dropLast()) + "4"
        try fm.moveItem(at: lock, to: spare)
        try fm.createDirectory(at: lock, withIntermediateDirectories: false)
        let blocked = lookup(never)
        let lockFailed = (try? SettingsRecovery.run()) == nil
        try fm.removeItem(at: lock)
        try fm.moveItem(at: spare, to: lock)
        _ = try PrivateStorage.writeAtomically(Data("{".utf8), to: url, mode: 0o600)
        let damaged = lookup(never)
        let readFailed = (try? SettingsRecovery.run()) == nil
        let intact = try Data(contentsOf: url) == Data("{".utf8)
        _ = try PrivateStorage.writeAtomically(bytes, to: url, mode: 0o600)
        SettingsPendingStore.failWritesForTesting = true
        let writeFailed = (try? SettingsRecovery.run()) == nil
        SettingsPendingStore.failWritesForTesting = false
        let outstanding = lookup(change.id)
        log.check("RP69 lock, strict read and write failures preserve evidence and never prove closure",
                  lockFailed && readFailed && intact && writeFailed && API.code(blocked) == "settings_unreadable"
                  && API.code(damaged) == "settings_unreadable" && blocked["admission_closed"] == nil
                  && damaged["admission_closed"] == nil && outstanding["in_flight"] as? Bool == true
                  && outstanding["admission_closed"] == nil && (try? Data(contentsOf: url)) == bytes)
        clock(1000)
    }

    static func checkRecovered(_ log: HostCheckLog, _ change: PreparedChange, _ writer: SettingsWriter,
                               _ bytes: Data, _ name: String) async throws {
        let pending = try Data(contentsOf: SettingsPendingStore.url)
        let result = API.setupAPI("result", ["request_id": change.id])
        let again = await writer.commit(change)
        var different = change
        different.requestDigest = String(repeating: "b", count: 64)
        let conflict = await writer.commit(different)
        log.check("RP70 interrupted \(name) recovers terminal uncertainty, never replays or loses the digest",
                  result?["state"] as? String == "uncertain" && result?["in_flight"] as? Bool == false
                  && result?["admission_closed"] == nil && again.duplicate && again.state == .uncertain
                  && conflict.code == SettingsCallerRequests.conflictCode && (try? Data(contentsOf: SettingsPendingStore.url)) == pending
                  && (try? Data(contentsOf: HostStoredState.settingsFile)) == bytes)
    }

    static func recoveryEvidence(_ log: HostCheckLog, _ template: PreparedChange) throws {
        let lease = try InstanceLease.acquire(label: "selector evidence").get()
        defer { lease.release() }
        guard let digest = template.requestDigest else { throw SettingsCommitError.refused("missing fixture digest") }
        var staged = PreparedChange(origin: "setup-api", label: "ordinary", category: "email", epoch: template.epoch)
        staged.requestDigest = digest
        var active = template
        staged.id = "rp-surviving-staged"
        active.id = "rp-surviving-claim"
        let original = try SettingsPendingStore.read()
        let bytes = try Data(contentsOf: HostStoredState.settingsFile)
        try SettingsPendingStore.update { doc in
            for id in [staged.id, active.id, "rp-journal", "rp-settled"] {
                doc.callerRequests?.append(.init(id: id, digest: digest, state: "in_flight", at: Date()))
            }
            doc.slots["email"] = .init(staged: .init(ticket: "ticket-s", change: staged, stagedAt: Date()))
            doc.slots["ai"] = .init(active: .init(ticket: "ticket-a", attempt: "claim", change: active,
                                                 state: "claimed", claimedAt: Date()))
            doc.attempts["intent"] = .init(attempt: "intent", operation: "commit", category: "ai",
                clientRequestId: "rp-journal", label: "journal", authEffect: false, secretsKeys: [],
                steps: ["intent"], startedAt: Date())
            doc.lastResults.append(.init(clientRequestId: "rp-settled", category: "ai", label: "saved",
                                         state: "applied", at: Date()))
        }
        let report = try SettingsRecovery.run()
        let doc = try SettingsPendingStore.read()
        func state(_ id: String) -> String? { doc.callerRequests?.last { $0.id == id }?.state }
        log.check("RP71 tickets survive, claims restage, journal evidence and settled results take priority",
                  state(staged.id) == "pending" && state(active.id) == "pending" && report.restaged == ["ticket-a"]
                  && lookup(staged.id)["ticket"] as? String == "ticket-s" && lookup(active.id)["ticket"] as? String == "ticket-a"
                  && state("rp-journal") == "failed" && state("rp-settled") == "applied" && state(template.id) == "uncertain"
                  && (try? Data(contentsOf: HostStoredState.settingsFile)) == bytes)
        try SettingsPendingStore.update { $0 = original }
    }
}
