import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Provider operations for a managing program (Mac app plan H11, F10):
/// the capability list, the OpenRouter setup default and host read-back,
/// the caller's own request id (`request_id`, `setup-api result`), the
/// waiting changes and their cancel (`settings_pending`, `setup-api
/// cancel`), and the owner's admission of a caller id under its commit
/// token. Every `setup-api` call is a child process of this binary under the
/// group's private roots; nothing reaches a network.
enum HostContractProviderOps {
    static func setupAPI(_ verb: String, _ object: [String: Any]? = nil, rawInput: String? = nil) -> [String: Any]? {
        let input = rawInput ?? object.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            .map { String(decoding: $0, as: UTF8.self) }
        let r = HostContractLab.run([HostContractLab.selfPath, "setup-api", verb], environment: HostContractLab.childEnvironment(),
                                    input: input, timeout: 120)
        return HostContractLab.lastJSONLine(r.output)
    }

    static func code(_ reply: [String: Any]?) -> String? { (reply?["error"] as? [String: Any])?["code"] as? String }
    static var userName: String? { HostContractPairing.stored(KeychainHelper.userNameKey) }

    static func run(_ log: HostCheckLog) async {
        capabilitiesAndDefault(log)
        hostReadBack(log)
        requestIDs(log)
        await waitingChanges(log)
        await admission(log)
        retention(log)
    }

    // MARK: PO1 capabilities and the setup default

    private static func capabilitiesAndDefault(_ log: HostCheckLog) {
        let status = setupAPI("status")
        let wanted = ["request_id", "settings_result", "settings_cancel", "settings_pending",
                      "key_address_rule", "server_models", "openrouter_setup_default"]
        log.check("PO1a `status` lists the seven provider capabilities, exactly",
                  status?["capabilities"] as? [String] == wanted, "\(String(describing: status?["capabilities"]))")
        let discover = setupAPI("discover")
        log.check("PO1b `discover` lists the same capabilities",
                  discover?["capabilities"] as? [String] == wanted, "\(String(describing: discover?["capabilities"]))")
        let setupDefault = status?["openrouter_setup_default"] as? [String: Any]
        log.check("PO1c the OpenRouter setup default: DeepSeek V4.1 Flash 1017 on Together",
                  setupDefault?["model"] as? String == "deepseek/deepseek-v4.1-flash-1017"
                    && setupDefault?["host"] as? String == "together" && setupDefault?["host_name"] as? String == "Together",
                  "\(String(describing: setupDefault))")
        log.check("PO1d the setup default is the model a new OpenRouter setup gets and a preset that pins Together",
                  setupDefault?["model"] as? String == ProviderProfiles.openRouterSetupDefaultModel
                    && OpenRouterPresets.preset(forModel: ProviderProfiles.openRouterSetupDefaultModel)?.autoHost == "together")
        log.check("PO1e `status` states how many results it keeps (64) and lists no waiting change on a fresh install",
                  status?["result_retention"] as? Int == 64 && (status?["settings_pending"] as? [Any])?.isEmpty == true,
                  "\(String(describing: status?["result_retention"])) \(String(describing: status?["settings_pending"]))")
    }

    // MARK: PO2 the host the configured OpenRouter model runs on

    private static func hostReadBack(_ log: HostCheckLog) {
        let model = ProviderProfiles.openRouterSetupDefaultModel
        var store: [String: String] = [KeychainHelper.openRouterApiKeyKey: "sk-or-synthetic-po2", KeychainHelper.openRouterModelKey: model]
        log.check("PO2a no pin saved for the model: automatic",
                  SetupAPICore.openRouterHostStatus(store)?["choice"] as? String == "automatic")
        var map = OpenRouterPinMap.Map.fresh(iid: "po2")
        map.models[model] = OpenRouterPinMap.Entry(hosts: ["together"], by: .preset, at: "2026-12-09T00:00:00Z")
        do { try OpenRouterPinMap.store(map, into: &store) } catch { log.check("PO2 setup: a valid pin map", false, "\(error)") }
        let pinned = SetupAPICore.openRouterHostStatus(store)
        log.check("PO2b a saved pin for the model: pinned, with the host's name",
                  pinned?["choice"] as? String == "pinned" && pinned?["pins"] as? [String] == ["together"]
                    && pinned?["names"] as? [String] == ["Together"], "\(String(describing: pinned))")
        store[KeychainHelper.openRouterModelKey] = "openai/gpt-6-luna"
        log.check("PO2c a pin for another model is not this model's: automatic",
                  SetupAPICore.openRouterHostStatus(store)?["choice"] as? String == "automatic")
        store[OpenRouterPinMap.storageKey] = "{not json"
        log.check("PO2d unreadable saved hosts: not_known, never automatic",
                  SetupAPICore.openRouterHostStatus(store)?["choice"] as? String == "not_known")
        log.check("PO2e no OpenRouter key and no model: no host is reported",
                  SetupAPICore.openRouterHostStatus([:]) == nil)
    }

    // MARK: PO3 request ids end to end (setup-api children)

    private static func requestIDs(_ log: HostCheckLog) {
        let first: [String: Any] = ["request_id": "po3-req-0001", "identity": ["user_name": "Ada One"]]
        let a = setupAPI("apply", first)
        log.check("PO3a `apply` with a caller id: saved, and the reply carries the id",
                  a?["ok"] as? Bool == true && a?["request_id"] as? String == "po3-req-0001" && userName == "Ada One", "\(String(describing: a))")
        let r = setupAPI("result", ["request_id": "po3-req-0001"])
        log.check("PO3b `result` by that id: applied", r?["ok"] as? Bool == true && r?["state"] as? String == "applied", "\(String(describing: r))")
        _ = setupAPI("apply", ["request_id": "po3-req-0002", "identity": ["user_name": "Ada Two"]])
        log.check("PO3c a second change with its own id is saved", userName == "Ada Two")
        let retry = setupAPI("apply", first)
        log.check("PO3d the first request sent again, identical: answered `duplicate` (applied) and NOT applied again",
                  retry?["ok"] as? Bool == true && retry?["duplicate"] as? Bool == true && retry?["state"] as? String == "applied"
                    && userName == "Ada Two", "\(String(describing: retry)) name \(String(describing: userName))")
        let reordered = setupAPI("apply", rawInput: #"{"identity":{"user_name":"Ada One"},"request_id":"po3-req-0001"}"#)
        log.check("PO3e the same request with its keys in another order is the same request (canonical digest): duplicate",
                  reordered?["duplicate"] as? Bool == true && userName == "Ada Two", "\(String(describing: reordered))")
        let conflict = setupAPI("apply", ["request_id": "po3-req-0001", "identity": ["user_name": "Ada Three"]])
        log.check("PO3f the same id with another content: `request_id_conflict`, nothing saved",
                  code(conflict) == "request_id_conflict" && conflict?["ok"] as? Bool == false && userName == "Ada Two",
                  "\(String(describing: conflict))")
        let pending = setupAPI("apply", ["request_id": "po3-req-0001", "accept_pending": true, "identity": ["user_name": "Ada One"]])
        log.check("PO3g `accept_pending` is part of the content: the same id with it added is a conflict",
                  code(pending) == "request_id_conflict" && userName == "Ada Two", "\(String(describing: pending))")
        for bad in ["short", "has space in it", String(repeating: "x", count: 65), "slash/inside-0001"] {
            let refused = setupAPI("apply", ["request_id": bad, "identity": ["user_name": "Ada Bad"]])
            log.check("PO3h a malformed id (\(bad.prefix(20))) is refused as `invalid_value`, nothing saved",
                      code(refused) == "invalid_value" && userName == "Ada Two", "\(String(describing: refused))")
        }
        let numeric = setupAPI("apply", rawInput: #"{"request_id":12345678,"identity":{"user_name":"Ada Num"}}"#)
        log.check("PO3i an id that is not a string is refused, nothing saved", code(numeric) == "invalid_value" && userName == "Ada Two")
        let unknown = setupAPI("result", ["request_id": "po3-never-sent"])
        log.check("PO3j `result` for an id never sent: unknown", unknown?["state"] as? String == "unknown", "\(String(describing: unknown))")
        let malformedLookup = setupAPI("result", ["request_id": "no"])
        log.check("PO3k `result` with a malformed id: invalid_value", code(malformedLookup) == "invalid_value")
        let plain = setupAPI("apply", ["identity": ["user_name": "Ada Plain"]])
        log.check("PO3l `apply` without an id: unchanged reply shape (no request_id, no duplicate field)",
                  plain?["ok"] as? Bool == true && plain?["request_id"] == nil && plain?["duplicate"] == nil && userName == "Ada Plain",
                  "\(String(describing: plain))")
        let doc = try? SettingsPendingStore.read()
        log.check("PO3m one caller record per id, and none for the change without an id",
                  doc?.callerRequests?.map(\.id) == ["po3-req-0001", "po3-req-0002"]
                    && doc?.callerRequests?.allSatisfy { $0.state == "applied" } == true,
                  "\(String(describing: doc?.callerRequests))")
    }

    // MARK: PO4 waiting changes: status, result and cancel

    @MainActor
    private static func waitingChanges(_ log: HostCheckLog) async {
        let (prepared, _) = await SettingsCapture.prepare(origin: "setup-api", label: "Your name") {
            await SetupAPICore.apply(["identity": ["user_name": "Waiting Name"]])
        }
        guard var change = prepared else { log.check("PO4 setup: a prepared change", false); return }
        change.id = "po4-wait-0001"
        change.requestDigest = "po4-digest"
        let ticket: String
        do { ticket = try SettingsWriter.stage(change) } catch { log.check("PO4 setup: staged", false, "\(error)"); return }
        let r = setupAPI("result", ["request_id": "po4-wait-0001"])
        log.check("PO4a `result` of a waiting change: pending, with its ticket, what and since",
                  r?["state"] as? String == "pending" && r?["ticket"] as? String == ticket && r?["what"] as? String == "Your name"
                    && (r?["since"] as? String)?.isEmpty == false, "\(String(describing: r))")
        let status = setupAPI("status")
        let listed = (status?["settings_pending"] as? [[String: Any]]) ?? []
        log.check("PO4b `status.settings_pending` lists it (ticket, request id, what, waiting)",
                  listed.count == 1 && listed.first?["ticket"] as? String == ticket && listed.first?["request_id"] as? String == "po4-wait-0001"
                    && listed.first?["state"] as? String == "waiting" && listed.first?["what"] as? String == "Your name",
                  "\(listed)")
        let wrong = setupAPI("cancel", ["ticket": "no-such-ticket"])
        log.check("PO4c `cancel` with an unknown ticket: not_found, the change still waits",
                  code(wrong) == "not_found" && ((try? SettingsPendingStore.read())?.slots.values.contains { $0.staged?.ticket == ticket } == true),
                  "\(String(describing: wrong))")
        let cancelled = setupAPI("cancel", ["ticket": ticket])
        log.check("PO4d `cancel` by ticket with no Briglia running: cancelled (under a short lease)",
                  cancelled?["ok"] as? Bool == true && cancelled?["state"] as? String == "cancelled", "\(String(describing: cancelled))")
        let after = setupAPI("result", ["request_id": "po4-wait-0001"])
        log.check("PO4e `result` afterwards: cancelled", after?["state"] as? String == "cancelled", "\(String(describing: after))")
        let again = setupAPI("cancel", ["ticket": ticket])
        log.check("PO4f a second cancel: not_found", code(again) == "not_found")
        let empty = setupAPI("status")?["settings_pending"] as? [Any]
        log.check("PO4g no waiting change is listed any more, and the name was never applied",
                  empty?.isEmpty == true && userName != "Waiting Name", "\(String(describing: empty))")
        // An unreadable pending store is "not known", never "nothing waiting".
        let url = SettingsPendingStore.url
        let saved = try? Data(contentsOf: url)
        try? Data("{broken".utf8).write(to: url)
        let damagedStatus = setupAPI("status")
        let damagedResult = setupAPI("result", ["request_id": "po3-req-0001"])
        log.check("PO4h an unreadable pending store: `settings_pending` is not_known and `result` says settings_unreadable",
                  damagedStatus?["settings_pending"] as? String == "not_known" && code(damagedResult) == "settings_unreadable",
                  "\(String(describing: damagedStatus?["settings_pending"])) \(String(describing: damagedResult))")
        let refusedApply = setupAPI("apply", ["request_id": "po4-damaged-01", "identity": ["user_name": "Ada Damaged"]])
        log.check("PO4i a caller id that cannot be checked (unreadable store) is never applied",
                  refusedApply?["ok"] as? Bool == false && userName != "Ada Damaged", "\(String(describing: refusedApply))")
        if let saved { try? saved.write(to: url) } else { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: PO5 the owner's admission under its commit token (in process)

    @MainActor
    private static func prepared(_ name: String, id: String, digest: String) async -> PreparedChange? {
        let (prepared, _) = await SettingsCapture.prepare(origin: "setup-api", label: "Your name") {
            await SetupAPICore.apply(["identity": ["user_name": name]])
        }
        guard var change = prepared else { return nil }
        change.id = id
        change.requestDigest = digest
        return change
    }

    @MainActor
    private static func admission(_ log: HostCheckLog) async {
        guard let one = await prepared("Race One", id: "po5-race-0001", digest: "d-one"),
              let two = await prepared("Race Two", id: "po5-race-0001", digest: "d-one") else {
            log.check("PO5 setup: prepared changes", false); return
        }
        let writer = OfflineOwner.writer
        async let first = writer.commit(one)
        async let second = writer.commit(two)
        let (r1, r2) = await (first, second)
        let duplicates = [r1, r2].filter(\.duplicate)
        log.check("PO5a two commits of one id with the same digest at once: one applied, the other answered as a duplicate",
                  [r1, r2].filter { $0.state == .applied && !$0.duplicate }.count == 1 && duplicates.count == 1
                    && duplicates.first?.state == .applied, "\(r1.json) \(r2.json)")
        let winner = userName
        guard let three = await prepared("Race Three", id: "po5-race-0002", digest: "d-a"),
              let four = await prepared("Race Four", id: "po5-race-0002", digest: "d-b") else {
            log.check("PO5 setup: prepared changes", false); return
        }
        async let third = writer.commit(three)
        async let fourth = writer.commit(four)
        let (r3, r4) = await (third, fourth)
        log.check("PO5b two commits of one id with different digests at once: one applied, the other refused as a conflict",
                  [r3, r4].filter { $0.state == .applied }.count == 1
                    && [r3, r4].filter { $0.code == SettingsCallerRequests.conflictCode }.count == 1,
                  "\(r3.json) \(r4.json) first winner \(String(describing: winner))")
        guard var plain = await prepared("No Id", id: "", digest: "") else { log.check("PO5 setup", false); return }
        plain.id = UUID().uuidString
        plain.requestDigest = nil
        let before = (try? SettingsPendingStore.read())?.callerRequests?.count ?? 0
        let r5 = await writer.commit(plain)
        log.check("PO5c a change without a caller id commits as before and adds no caller record",
                  r5.state == .applied && !r5.duplicate && ((try? SettingsPendingStore.read())?.callerRequests?.count ?? 0) == before,
                  "\(r5.json)")
    }

    // MARK: PO6 retention and the lookup's own order (pure)

    private static func retention(_ log: HostCheckLog) {
        var doc = SettingsPendingStore.Document()
        doc.callerRequests = [.init(id: "po6-flight-01", digest: "d", state: "in_flight", at: Date())]
        log.check("PO6a a record still in flight is answered uncertain, never applied or unknown",
                  SettingsCallerRequests.lookup("po6-flight-01", in: doc).state == "uncertain")
        doc.lastResults = [.init(ticket: "t", clientRequestId: "po6-flight-01", category: "ai", label: "AI model",
                                 state: "applied", message: nil, at: Date())]
        log.check("PO6b a settled result wins over the record's own state",
                  SettingsCallerRequests.lookup("po6-flight-01", in: doc).state == "applied")
        doc.callerRequests = [.init(id: "po6-gone-001", digest: "d", state: "pending", ticket: "t2", at: Date())]
        log.check("PO6c a waiting change that is neither waiting nor settled any more: unknown (aged out)",
                  SettingsCallerRequests.lookup("po6-gone-001", in: doc).state == "unknown")
        for stored in ["applied", "persisted", "busy", "refused", "dropped", "failed", "partial", "uncertain", "cancelled"] {
            let expected = ["applied": "applied", "persisted": "applied", "partial": "partial", "uncertain": "uncertain",
                            "cancelled": "cancelled"][stored] ?? "refused"
            log.check("PO6d stored \(stored) reads as \(expected)", SettingsCallerRequests.apiState(stored) == expected)
        }
        // The record keeps the last 64 ids (admitted through the store).
        let url = SettingsPendingStore.url
        let saved = try? Data(contentsOf: url)
        for i in 0..<70 {
            var change = PreparedChange(origin: "setup-api", label: "Your name", epoch: 0)
            change.id = String(format: "po6-keep-%04d", i)
            change.requestDigest = "d\(i)"
            _ = SettingsCallerRequests.admit(change)
            SettingsCallerRequests.record(change, SettingsCommitResult(state: .applied))
        }
        let kept = (try? SettingsPendingStore.read())?.callerRequests ?? []
        log.check("PO6e 70 caller ids: the last 64 are kept, the oldest aged out (unknown)",
                  kept.count == 64 && kept.first?.id == "po6-keep-0006" && kept.last?.id == "po6-keep-0069"
                    && SettingsCallerRequests.lookup("po6-keep-0000", in: (try? SettingsPendingStore.read()) ?? .init()).state == "unknown",
                  "\(kept.count) first \(String(describing: kept.first?.id))")
        if let saved { try? saved.write(to: url) } else { try? FileManager.default.removeItem(at: url) }
    }
}
