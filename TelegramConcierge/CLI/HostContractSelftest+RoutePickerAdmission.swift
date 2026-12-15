import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension HostContractRoutePicker {
    static let vector = "mac-r3-0000000012345678-0000000000000550-0123456789abcdef"
    static let bootUUID = "00000000-1234-5678-90ab-0123456789ab"
    static let goRuntime: Store = [
        ProviderProfiles.activeProfileKey: "opencode", KeychainHelper.llmProviderKey: "openai_compatible",
        KeychainHelper.openAICompatibleBaseURLKey: OpenCodeGo.baseURL, KeychainHelper.openAICompatibleApiKeyKey: "rp-go",
        KeychainHelper.openAICompatibleModelKey: "glm-5.3-flash", KeychainHelper.openAICompatibleReasoningEffortKey: "high",
        ProviderProfiles.opencodeApiKeyKey: "rp-go", ProviderProfiles.opencodeModelKey: "gpt-5.6-luna",
        ProviderProfiles.opencodeReasoningEffortKey: "medium"
    ]

    static func clock(_ seconds: UInt64, uuid: String? = nil) {
        let sample = SelectorAdmission.Evidence(uuid: uuid ?? bootUUID, ticks: seconds * 1_000_000_000, numerator: 1, denominator: 1)
        SelectorAdmission.evidenceForTesting = { sample }
    }

    static func lookup(_ id: String) -> Object { SetupAPICore.result(["request_id": id]) }

    static func admissionCases(_ log: HostCheckLog, _ writer: SettingsWriter, _ host: FakeSettingsOwner) async throws {
        typealias Evidence = SelectorAdmission.Evidence
        let original = SelectorAdmission.evidenceForTesting
        defer { SelectorAdmission.evidenceForTesting = original; host.busy = false }
        try install(goRuntime)
        let sample = Evidence(uuid: bootUUID, ticks: 1_000_750_000_000, numerator: 1, denominator: 1)
        let parsed = SelectorAdmission(vector)
        let large = Evidence(uuid: bootUUID, ticks: UInt64.max, numerator: 3, denominator: 3)
        log.check("RP60 shared boot, 1000.75 seconds, 360 second deadline and nonce vector, full-width conversion",
                  sample?.seconds == 1000 && parsed?.boot == sample?.boot && parsed?.deadline == 1360
                  && large?.seconds == UInt64.max / 1_000_000_000
                  && Evidence(uuid: "bad", ticks: 1, numerator: 1, denominator: 1) == nil
                  && Evidence(uuid: bootUUID, ticks: 1, numerator: 1, denominator: 0) == nil)
        let change = try await prepare(request(vector, "opencode", "glm-5.3-flash", "low", from: status()))
        let before = try Data(contentsOf: HostStoredState.settingsFile)
        let pending = try Data(contentsOf: SettingsPendingStore.url)
        clock(1359)
        guard let token = await writer.gate.acquire() else { throw SettingsCommitError.refused("selector fixture gate") }
        let forwarded = Task { await SettingsClient.forward(change) }
        let queued = await HostContractLab.waitUntilAsync(5) { writer.gate.queued == 1 }
        let open = lookup(vector)
        clock(1360)
        let expired = lookup(vector)
        writer.gate.release(token)
        let refused = await forwarded.value
        log.check("RP61 socket owner queued before admission, open then closed at T, cannot commit after release",
                  queued && open["state"] as? String == "unknown" && open["admission_closed"] == nil
                  && expired["state"] as? String == "unknown" && expired["request_id"] as? String == vector
                  && expired["admission_closed"] as? Bool == true && expired["admission_closed"].map(BashTools.isJSONBoolean) == true
                  && refused.state == .refused && refused.code == "invalid_value"
                  && (try? Data(contentsOf: HostStoredState.settingsFile)) == before
                  && (try? Data(contentsOf: SettingsPendingStore.url)) == pending)
        let undelivered = String(vector.dropLast()) + "0"
        let never = lookup(undelivered)
        clock(1, uuid: "10000000-1234-5678-90ab-0123456789ab")
        let rebooted = lookup(vector)
        let otherBoot = await writer.commit(change)
        SelectorAdmission.evidenceForTesting = { nil }
        let missing = await writer.commit(change)
        log.check("RP62 never delivered, verified reboot and unavailable evidence",
                  never["admission_closed"] as? Bool == true && never["request_id"] as? String == undelivered
                  && rebooted["admission_closed"] as? Bool == true && otherBoot.state == .refused
                  && missing.state == .refused && lookup(vector)["admission_closed"] == nil)
        clock(1359)
        let malformed = [String(vector.dropLast()), vector + "0", String(vector.dropLast()) + "F",
                         vector.replacingOccurrences(of: "mac-r3-", with: "mac-r3_"),
                         vector.replacingOccurrences(of: "mac-r3-", with: "Mac-r3-"),
                         vector.replacingOccurrences(of: "12345678-", with: "12345678_"),
                         vector.replacingOccurrences(of: "0550-", with: "055g-"),
                         vector.replacingOccurrences(of: "12345678", with: "1234567A"),
                         vector.replacingOccurrences(of: "0550-", with: "0550_"), "mac-r3-x"]
        var rejected = true
        for id in malformed {
            var bad = change
            bad.id = id
            let reply = await writer.commit(bad)
            if SelectorAdmission(id) != nil || reply.state != .refused || lookup(id)["admission_closed"] != nil { rejected = false }
        }
        log.check("RP63 exact lowercase ASCII groups, old IDs never gain proof",
                  rejected && SelectorAdmission(String(vector.dropLast()) + "é") == nil
                  && lookup("mac-ordinary-old")["admission_closed"] == nil
                  && (try? Data(contentsOf: SettingsPendingStore.url)) == pending)

        clock(1361)
        var plain = PreparedChange(origin: "setup-api", label: "ordinary", epoch: try ReplacementEpoch.read())
        plain.id = String(vector.dropLast()) + "5"
        plain.requestDigest = String(repeating: "a", count: 64)
        plain.reply = PreparedChange.jsonText(["ok": true])
        let ordinary = await writer.commit(plain)
        log.check("RP63b ordinary caller retains its ID rules even with selector-shaped text",
                  ordinary.state == .applied && lookup(plain.id)["state"] as? String == "applied")
        clock(1359)
        host.busy = true
        let staged = await SettingsClient.forward(change)
        let records = (try? SettingsPendingStore.read().callerRequests) ?? []
        let traffic = (0..<SettingsCallerRequests.replayWindow).map { index in
            SettingsPendingStore.CallerRecord(id: "rp-window-\(index)", digest: "d", state: "applied", at: Date())
        }
        let protected = SettingsCallerRequests.compacted(records + traffic)
        clock(1361)
        let aged = SettingsCallerRequests.compacted(protected)
        log.check("RP64b only a still-admissible selector keeps replay protection beyond the ordinary window",
                  protected.first?.id == vector && protected.first?.digest == change.requestDigest
                  && protected.count == traffic.count + 1 && aged == traffic)
        let duplicate = await SettingsClient.forward(change)
        let waiting = lookup(vector)
        host.busy = false
        let applied = await writer.applyStaged(category: "ai")
        let again = await writer.commit(change)
        log.check("RP64 admitted before T, replay and idle apply after T preserve exactly one outcome",
                  staged.state == .pending && staged.ticket != nil && duplicate.duplicate && duplicate.ticket == staged.ticket
                  && waiting["state"] as? String == "pending" && waiting["admission_closed"] == nil
                  && applied?.state == .applied && again.duplicate && again.state == .applied
                  && lookup(vector)["admission_closed"] == nil && KeychainHelper.load(key: KeychainHelper.openAICompatibleReasoningEffortKey) == "low")
        try racingRead(log, change)
    }

    /// Simulate the other process holding the real pending flock after
    /// checking T, before rename. Bypass the in-process mutex on its side.
    static func racingRead(_ log: HostCheckLog, _ change: PreparedChange) throws {
        let id = String(vector.dropLast()) + "1"
        var doc = try SettingsPendingStore.read()
        guard let digest = change.requestDigest else { throw SettingsCommitError.refused("missing fixture digest") }
        doc.callerRequests?.append(.init(id: id, digest: digest, timedSelector: true, state: "in_flight", at: Date()))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(doc)
        let fd = open(SettingsPendingStore.lockURL.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw SettingsCommitError.refused("fixture lock") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw SettingsCommitError.refused("fixture flock") }
        let sampled = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let expired = SelectorAdmission.Evidence(uuid: bootUUID, ticks: 1_360_000_000_000, numerator: 1, denominator: 1)
        SelectorAdmission.evidenceForTesting = { sampled.signal(); return expired }
        final class Reply: @unchecked Sendable { var result: [String: Any] = [:] }
        let reply = Reply()
        DispatchQueue.global().async {
            reply.result = SetupAPICore.result(["request_id": id])
            done.signal()
        }
        let waiting = sampled.wait(timeout: .now() + 2) == .success && done.wait(timeout: .now() + 0.1) == .timedOut
        _ = try PrivateStorage.writeAtomically(bytes, to: SettingsPendingStore.url, mode: 0o600)
        _ = flock(fd, LOCK_UN)
        let read = waiting && done.wait(timeout: .now() + 2) == .success
        log.check("RP65 proof lookup serializes behind the earlier admission and reads the new document",
                  read && reply.result["state"] as? String == "uncertain" && reply.result["in_flight"] as? Bool == true
                  && reply.result["admission_closed"] == nil && (try? Data(contentsOf: SettingsPendingStore.url)) == bytes)
    }
}
