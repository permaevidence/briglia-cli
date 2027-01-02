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
    static func setupAPI(_ verb: String, _ object: [String: Any]? = nil, rawInput: String? = nil,
                         environment extra: [String: String] = [:]) -> [String: Any]? {
        let input = rawInput ?? object.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            .map { String(decoding: $0, as: UTF8.self) }
        let r = HostContractLab.run([HostContractLab.selfPath, "setup-api", verb], environment: HostContractLab.childEnvironment(extra),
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
        scopeAndNoop(log)
        await noopRecorded(log)
        await ownerProtocol(log)
        settlementAndSlots(log)
        await offlineCancelRecovery(log)
        concurrentRetries(log)
        setupDefaultEndToEnd(log)
        await earlyDuplicates(log)
    }

    // MARK: PO1 capabilities and the setup default

    private static func capabilitiesAndDefault(_ log: HostCheckLog) {
        let status = setupAPI("status")
        let picker = status?["route_picker"] as? [String: Any]
        log.check("RP0 no route on a fresh install", picker?["active"] == nil && (picker?["providers"] as? [Any])?.isEmpty == true)
        // (0.2.80) Three more everywhere, and on macOS `responder_cdhash`.
        var wanted = ["request_id", "settings_result", "settings_cancel", "settings_pending",
                      "key_address_rule", "server_models", "openrouter_setup_default", "packs_setup",
                      "siwc_attempt_ids", "telegram_remove", "unpair_checked", "unified_updates"]
        #if os(macOS)
        wanted.append("responder_cdhash")
        #endif
        wanted += ["route_picker_v1", "route_picker_hosts"]
        log.check("PO1a `status` lists the capabilities, exactly (twelve, and responder_cdhash on macOS)",
                  status?["capabilities"] as? [String] == wanted, "\(String(describing: status?["capabilities"]))")
        let discover = setupAPI("discover")
        log.check("PO1b `discover` lists the same capabilities",
                  discover?["capabilities"] as? [String] == wanted, "\(String(describing: discover?["capabilities"]))")
        let setupDefault = status?["openrouter_setup_default"] as? [String: Any]
        log.check("PO1c the OpenRouter setup default: DeepSeek V4.1 Flash 1214 on Fireworks",
                  setupDefault?["model"] as? String == "deepseek/deepseek-v4.1-flash-1214"
                    && setupDefault?["host"] as? String == "fireworks" && setupDefault?["host_name"] as? String == "Fireworks",
                  "\(String(describing: setupDefault))")
        log.check("PO1d the setup default is the model a new OpenRouter setup gets and a preset that pins Fireworks",
                  setupDefault?["model"] as? String == ProviderProfiles.openRouterSetupDefaultModel
                    && OpenRouterPresets.preset(forModel: ProviderProfiles.openRouterSetupDefaultModel)?.autoHost == "fireworks")
        log.check("PO1e `status` states how many results it keeps (64), how long an id is remembered (1024) and lists no waiting change on a fresh install",
                  status?["result_retention"] as? Int == 64 && status?["request_id_window"] as? Int == 1024
                    && (status?["settings_pending"] as? [Any])?.isEmpty == true,
                  "\(String(describing: status?["result_retention"])) \(String(describing: status?["settings_pending"]))")
        log.check("PO1f the setup default says what the provider section must carry for the pin: preset_host_pin true",
                  (setupDefault?["apply_fields"] as? [String: Any])?["preset_host_pin"] as? Bool == true,
                  "\(String(describing: setupDefault))")
    }

    // MARK: PO2 the host the configured OpenRouter model runs on

    private static func hostReadBack(_ log: HostCheckLog) {
        let model = ProviderProfiles.openRouterSetupDefaultModel
        var store: [String: String] = [KeychainHelper.openRouterApiKeyKey: "sk-or-synthetic-po2", KeychainHelper.openRouterModelKey: model]
        log.check("PO2a no pin saved for the model: automatic",
                  SetupAPICore.openRouterHostStatus(store)?["choice"] as? String == "automatic")
        var map = OpenRouterPinMap.Map.fresh(iid: "po2")
        map.models[model] = OpenRouterPinMap.Entry(hosts: ["fireworks"], by: .preset, at: "2026-12-09T00:00:00Z")
        do { try OpenRouterPinMap.store(map, into: &store) } catch { log.check("PO2 setup: a valid pin map", false, "\(error)") }
        let pinned = SetupAPICore.openRouterHostStatus(store)
        log.check("PO2b a saved pin for the model: pinned, with the host's name",
                  pinned?["choice"] as? String == "pinned" && pinned?["pins"] as? [String] == ["fireworks"]
                    && pinned?["names"] as? [String] == ["Fireworks"], "\(String(describing: pinned))")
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
        // The record keeps outcomes for the last 64 ids and replay protection
        // (id, digest, state) for the last 1024 (pure, over a synthetic list).
        let synthetic = (0..<1030).map { i in
            SettingsPendingStore.CallerRecord(id: String(format: "po6-keep-%04d", i), digest: "d\(i)", state: "applied",
                                              code: "c", message: "m\(i)", ticket: "t\(i)", at: Date())
        }
        let kept = SettingsCallerRequests.compacted(synthetic)
        log.check("PO6e 1030 caller ids: the last 1024 are kept, the oldest 6 forgotten; full outcomes only for the last 64",
                  kept.count == 1024 && kept.first?.id == "po6-keep-0006" && kept.last?.id == "po6-keep-1029"
                    && kept.dropLast(64).allSatisfy { $0.message == nil && $0.code == nil && $0.ticket == nil && $0.state == "applied" }
                    && kept.suffix(64).allSatisfy { $0.message != nil }, "\(kept.count)")
        // Admitted through the store: an id whose full outcome aged out is
        // still known, so the same request is answered and never applied.
        let url = SettingsPendingStore.url
        let saved = try? Data(contentsOf: url)
        for i in 0..<70 {
            var change = PreparedChange(origin: "setup-api", label: "Your name", epoch: 0)
            change.id = String(format: "po6-real-%04d", i)
            change.requestDigest = "d\(i)"
            _ = SettingsCallerRequests.admit(change)
            SettingsCallerRequests.record(change, SettingsCommitResult(state: .applied, message: "done"))
        }
        var replay = PreparedChange(origin: "setup-api", label: "Your name", epoch: 0)
        replay.id = "po6-real-0000"
        replay.requestDigest = "d0"
        let again = SettingsCallerRequests.admit(replay)
        replay.requestDigest = "other"
        let other = SettingsCallerRequests.admit(replay)
        let stored = (try? SettingsPendingStore.read())?.callerRequests ?? []
        log.check("PO6f an id beyond the 64 full outcomes: the same request is a duplicate (never applied again), another content a conflict",
                  again?.duplicate == true && again?.state == .applied && other?.code == SettingsCallerRequests.conflictCode
                    && stored.first(where: { $0.id == "po6-real-0000" })?.message == nil
                    && stored.filter { $0.id.hasPrefix("po6-real-") }.count == 70,
                  "\(String(describing: again?.json)) \(String(describing: other?.json))")
        if let saved { try? saved.write(to: url) } else { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: PO7 where an id is accepted; a change that does nothing is recorded

    private static func scopeAndNoop(_ log: HostCheckLog) {
        for (label, request) in [("toolchain", ["request_id": "po7-scope-01", "toolchain": ["upgrade": true]] as [String: Any]),
                                 ("email_calendar", ["request_id": "po7-scope-02", "email_calendar": ["provider": "none"]]),
                                 ("assistant", ["request_id": "po7-scope-03", "assistant": ["name": "Other"]]),
                                 ("telegram", ["request_id": "po7-scope-04", "telegram": ["token": "x"]])] {
            let r = setupAPI("apply", request)
            log.check("PO7a `request_id` with the \(label) section is refused (invalid_value) before anything runs",
                      code(r) == "invalid_value", "\(String(describing: r))")
        }
        let sub = setupAPI("subscription", ["request_id": "po7-scope-05", "action": "status"])
        log.check("PO7b `request_id` on `subscription` is refused (invalid_value)", code(sub) == "invalid_value", "\(String(describing: sub))")
        // A Sign in with ChatGPT action is dispatched only after the id
        // check: a delayed retry can never cancel a newer sign-in.
        let siwc = setupAPI("subscription", ["request_id": "po7-scope-06", "action": "siwc_cancel"])
        log.check("PO7e `request_id` on a sign-in action (siwc_cancel) is refused (invalid_value) before it is dispatched",
                  code(siwc) == "invalid_value" && ((siwc?["error"] as? [String: Any])?["message"] as? String ?? "").contains("request_id"),
                  "\(String(describing: siwc))")
    }

    /// A change that does nothing, committed with a caller id: the owner
    /// still admits and records it (setup-api sends such a change to the
    /// owner instead of answering it locally).
    @MainActor
    private static func noopRecorded(_ log: HostCheckLog) async {
        var change = PreparedChange(origin: "setup-api", label: "Nothing", epoch: (try? ReplacementEpoch.read()) ?? 0)
        change.id = "po7-noop-0001"
        change.requestDigest = "d-noop"
        change.reply = PreparedChange.jsonText(["schema": 2, "ok": true, "applied": [String]()])
        let first = await OfflineOwner.writer.commit(change)
        let record = (try? SettingsPendingStore.read())?.callerRequests?.first { $0.id == "po7-noop-0001" }
        log.check("PO7c a caller change that does nothing is admitted and recorded (applied) by the owner",
                  change.isNoop && first.state == .applied && !first.duplicate && record?.state == "applied", "\(first.json) \(String(describing: record))")
        let again = await OfflineOwner.writer.commit(change)
        log.check("PO7d the same request again: a duplicate, so a late retry can never apply it after all",
                  again.duplicate && again.state == .applied, "\(again.json)")
    }

    // MARK: PO8 an older owner refuses an id-carrying change; lost replies

    @MainActor
    private static func ownerProtocol(_ log: HostCheckLog) async {
        guard var change = await prepared("Old Owner", id: "po8-old-0001", digest: "d-old") else { log.check("PO8 setup", false); return }
        var types: [String] = []
        OwnerSocket.transportForTesting = { object in
            types.append(object["type"] as? String ?? "")
            throw OwnerSocket.Failure.nack("unknown request type \(object["type"] as? String ?? "")")
        }
        let old = await SettingsClient.forward(change)
        log.check("PO8a an owner older than 0.2.78 refuses a caller change before changing anything: owner_protocol_unsupported, nothing saved",
                  old.code == "owner_protocol_unsupported" && types == ["settings_commit_caller"] && userName != "Old Owner", "\(old.json) \(types)")
        types = []
        var plain = change
        plain.requestDigest = nil
        _ = await SettingsClient.forward(plain)
        log.check("PO8b a change without a caller id still goes as `settings_commit`", types == ["settings_commit"], "\(types)")
        // A lost reply: the outcome comes from the durable record, digest-aware.
        OwnerSocket.transportForTesting = { _ in throw OwnerSocket.Failure.lost }
        change.id = "po8-lost-0001"
        let unknown = await SettingsClient.forward(change)
        log.check("PO8c a lost reply with nothing recorded: uncertain", unknown.state == .uncertain, "\(unknown.json)")
        _ = SettingsCallerRequests.admit(change)
        SettingsCallerRequests.record(change, SettingsCommitResult(state: .applied))
        let found = await SettingsClient.forward(change)
        log.check("PO8d a lost reply whose change is recorded with the same digest: that outcome (applied), from the record",
                  found.state == .applied && found.fromRecord && !found.duplicate, "\(found.json)")
        var conflicting = change
        conflicting.requestDigest = "d-someone-else"
        let mismatch = await SettingsClient.forward(conflicting)
        log.check("PO8e a lost reply where the record holds another digest for the id: the conflict, never the other request's success",
                  mismatch.code == SettingsCallerRequests.conflictCode, "\(mismatch.json)")
        OwnerSocket.transportForTesting = nil
        // The reply rendered from the record: read again with its digest,
        // and an explicit `uncertain` when it cannot be read.
        let recorded = SetupAPICore.recordedCallerReply("po8-lost-0001", digest: change.requestDigest, duplicate: false)
        let other = SetupAPICore.recordedCallerReply("po8-lost-0001", digest: "d-someone-else", duplicate: true)
        let unread = SetupAPICore.recordedCallerReply("po8-gone-0001", digest: "d-gone", duplicate: true)
        log.check("PO8f a record read back: its state with the same digest, the conflict with another, `uncertain` (never this retry's own fields) when unreadable",
                  recorded["state"] as? String == "applied" && code(other) == SettingsCallerRequests.conflictCode
                    && unread["state"] as? String == "uncertain" && unread["ok"] as? Bool == false && code(unread) == "uncertain"
                    && unread["duplicate"] as? Bool == true, "\(recorded) \(other) \(unread)")
    }

    // MARK: PO9 a waiting change's digest and settlement survive history limits

    private static func settlementAndSlots(_ log: HostCheckLog) {
        var doc = SettingsPendingStore.Document()
        var change = PreparedChange(origin: "setup-api", label: "AI model", epoch: 0)
        change.id = "po9-slot-0001"
        change.requestDigest = "d-slot"
        doc.slots["ai"] = .init(staged: .init(ticket: "t-po9", change: change, stagedAt: Date()), active: nil)
        let fromSlot = SettingsCallerRequests.lookup("po9-slot-0001", in: doc)
        log.check("PO9a a waiting change whose caller record is gone: its digest is read from the change itself",
                  fromSlot.state == "pending" && fromSlot.digest == "d-slot", "\(fromSlot)")
        doc.callerRequests = [.init(id: "po9-settle-01", digest: "d", state: "pending", ticket: "t9", at: Date())]
        doc.appendResult(.init(ticket: "t9", clientRequestId: "po9-settle-01", category: "ai", label: "AI model",
                               state: "cancelled", message: nil, at: Date()))
        for i in 0..<SettingsPendingStore.maxResults {
            doc.appendResult(.init(ticket: nil, clientRequestId: "other-\(i)", category: "ai", label: "x", state: "applied", message: nil, at: Date()))
        }
        log.check("PO9b a caller's change settles in its own record: still `cancelled` after the result history has moved on",
                  SettingsCallerRequests.lookup("po9-settle-01", in: doc).state == "cancelled")
    }

    // MARK: PO10 an offline cancel puts back a claim a dead owner left

    @MainActor
    private static func offlineCancelRecovery(_ log: HostCheckLog) async {
        guard let change = await prepared("Claimed Name", id: "po10-claim-01", digest: "d-claim") else { log.check("PO10 setup", false); return }
        do {
            try SettingsPendingStore.update { doc in
                doc.slots[change.category] = .init(staged: nil, active: .init(ticket: "t-po10", attempt: "dead-attempt", change: change,
                                                                               state: "claimed", claimedAt: Date()))
            }
        } catch { log.check("PO10 setup: a claimed slot", false, "\(error)"); return }
        let r = setupAPI("cancel", ["ticket": "t-po10"])
        log.check("PO10 a claim left by an owner that is gone is recovered first, then cancelled (never `already_applying`)",
                  r?["ok"] as? Bool == true && r?["state"] as? String == "cancelled", "\(String(describing: r))")
    }

    // MARK: PO11 two deliveries of one request at the same moment

    private static func concurrentRetries(_ log: HostCheckLog) {
        let request: [String: Any] = ["request_id": "po11-twin-0001", "identity": ["user_name": "Twin Name"]]
        var replies: [[String: Any]?] = [nil, nil]
        let lock = NSLock()
        let group = DispatchGroup()
        for i in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                let reply = setupAPI("apply", request)
                lock.lock(); replies[i] = reply; lock.unlock()
                group.leave()
            }
        }
        group.wait()
        let fresh = replies.filter { $0?["duplicate"] == nil }
        let dupes = replies.filter { $0?["duplicate"] as? Bool == true }
        log.check("PO11 the same request delivered twice at once: one saves it, the other is answered as a duplicate with the recorded state",
                  fresh.count == 1 && dupes.count == 1 && dupes.first??["state"] as? String == "applied"
                    && dupes.first??["request_id"] as? String == "po11-twin-0001" && userName == "Twin Name",
                  "\(replies)")
    }

    // MARK: PO12 F10 end to end: the default, the app's request, the pin read back

    private static func setupDefaultEndToEnd(_ log: HostCheckLog) {
        guard let server = try? FakeProviderServer() else { log.check("PO12 setup: a loopback server", false); return }
        defer { server.stop() }
        server.handler = { request in
            request.target.contains("/endpoints")
                ? (200, #"{"data":{"endpoints":[{"provider_name":"Fireworks","tag":"fireworks"},{"provider_name":"Other","tag":"other"}]}}"#)
                : (404, "{}")
        }
        let status = setupAPI("status")
        guard let setupDefault = status?["openrouter_setup_default"] as? [String: Any],
              let model = setupDefault["model"] as? String else { log.check("PO12 setup: the default", false); return }
        var provider: [String: Any] = ["profile": "openrouter", "api_key": "sk-or-synthetic-po12-0123456789", "model": model, "activate": true]
        for (k, v) in (setupDefault["apply_fields"] as? [String: Any]) ?? [:] { provider[k] = v }
        let input = (try? JSONSerialization.data(withJSONObject: ["request_id": "po12-first-key", "provider": provider], options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) }
        var environment = HostContractLab.childEnvironment()
        environment["BRIGLIA_OPENROUTER_API_BASE"] = server.base + "/api/v1"
        let run = HostContractLab.run([HostContractLab.selfPath, "setup-api", "apply"], environment: environment, input: input, timeout: 120)
        let reply = HostContractLab.lastJSONLine(run.output)
        let pin = reply?["openrouter_host_pin"] as? [String: Any]
        let host = ((setupAPI("status")?["providers"] as? [String: Any])?["profiles"] as? [String: Any])?["openrouter"] as? [String: Any]
        let readBack = host?["host"] as? [String: Any]
        log.check("PO12 the app's first-key request (the default's model plus its apply_fields): Fireworks pinned, and `status` reads it back",
                  reply?["ok"] as? Bool == true && pin?["result"] as? String == "pinned_default"
                    && readBack?["choice"] as? String == "pinned" && readBack?["pins"] as? [String] == ["fireworks"]
                    && readBack?["names"] as? [String] == ["Fireworks"] && host?["model"] as? String == model,
                  "\(String(describing: reply)) \(String(describing: readBack))")
    }

    // MARK: PO13 early duplicate apply, with synthetic snapshots and no real waits

    private static func earlyDuplicates(_ log: HostCheckLog) async {
        typealias Document = SettingsPendingStore.Document
        let id = "po13-retry-01"
        let at = Date(timeIntervalSince1970: 0)
        func snapshot(_ state: String, digest: String = "d", timed: Bool? = nil) -> Document {
            var doc = Document()
            doc.callerRequests = [.init(id: id, digest: digest, timedSelector: timed, state: state, at: at)]
            return doc
        }
        let flight = snapshot("in_flight")
        let applied = snapshot("applied")
        func replay(_ docs: [Document?], wait: Bool = true, oversleep: Duration = .zero, cancel: Bool = false)
            async -> (reply: [String: Any]?, reads: Int, waits: Int, elapsed: Duration) {
            let start = ContinuousClock.now
            var instant = start
            var reads = 0, waits = 0
            let reply = await SetupAPICore.knownCallerRequest(id, digest: "d", waitForOutcome: wait, read: {
                defer { reads += 1 }
                return docs[min(reads, docs.count - 1)]
            }, now: { instant }, sleepUntil: { wake in
                waits += 1
                if cancel { throw CancellationError() }
                instant = wake.advanced(by: oversleep)
            })
            return (reply, reads, waits, start.duration(to: instant))
        }
        func uncertain(_ reply: [String: Any]?) -> Bool {
            reply?["duplicate"] as? Bool == true && reply?["ok"] as? Bool == false
                && reply?["request_id"] as? String == id && reply?["state"] as? String == "uncertain"
                && code(reply) == "uncertain" && reply?["in_flight"] == nil
        }

        let saved = await replay([flight, flight, applied])
        log.check("PO13a early duplicate observes the recorded success",
                  saved.reads == 3 && saved.waits == 2 && saved.reply?["ok"] as? Bool == true
                    && saved.reply?["duplicate"] as? Bool == true && saved.reply?["state"] as? String == "applied"
                    && saved.reply?["request_id"] as? String == id)
        let unresolved = await replay([flight])
        let late = await replay([flight, applied], oversleep: .seconds(1))
        let cancelled = await replay([flight, applied], cancel: true)
        log.check("PO13b attempt limit, deadline and cancellation preserve uncertainty",
                  uncertain(unresolved.reply) && unresolved.waits == 12 && unresolved.reads == 13
                    && unresolved.elapsed > .zero && unresolved.elapsed <= .seconds(1)
                    && uncertain(late.reply) && late.waits == 1 && late.reads == 1
                    && uncertain(cancelled.reply) && cancelled.waits == 1 && cancelled.reads == 1)

        let mismatch = await replay([snapshot("in_flight", digest: "other")])
        var foreign = snapshot("applied", digest: "other")
        foreign.callerRequests?[0].message = "other outcome"
        foreign.callerRequests?[0].ticket = "other ticket"
        let changed = await replay([flight, foreign])
        func conflictWithoutOutcome(_ reply: [String: Any]?) -> Bool {
            let isConflict: Bool = code(reply) == "request_id_conflict"
            let isRejected: Bool = reply?["ok"] as? Bool == false
            let noOutcome: Bool = reply?["state"] == nil && reply?["ticket"] == nil && reply?["message"] == nil
            return isConflict && isRejected && noOutcome
        }
        let mismatchCounts: Bool = mismatch.reads == 1 && mismatch.waits == 0
        let changedCounts: Bool = changed.reads == 2 && changed.waits == 1
        log.check("PO13c digest conflicts before or during the wait reveal no outcome",
                  mismatchCounts && changedCounts && conflictWithoutOutcome(mismatch.reply)
                    && conflictWithoutOutcome(changed.reply))
        var orphan = Document()
        orphan.lastResults = [.init(ticket: "old", clientRequestId: id, category: "ai", label: "AI model",
                                    state: "applied", message: nil, at: at)]
        let unreadable = await replay([flight, nil, applied])
        let evicted = await replay([flight, Document(), applied])
        let unverified = await replay([flight, orphan, applied])
        log.check("PO13d unreadable or evicted duplicates stay uncertain",
                  [unreadable, evicted, unverified].allSatisfy {
                      uncertain($0.reply) && $0.reads == 2 && $0.waits == 1 && $0.reply?["ticket"] == nil
                  })

        let settled = await replay([applied])
        let terminal = await replay([snapshot("uncertain")])
        let timed = await replay([snapshot("in_flight", timed: true)])
        let afterPreparation = await replay([flight], wait: false)
        log.check("PO13e settled outcomes, timed selectors and later checks skip the wait",
                  settled.reply?["state"] as? String == "applied" && settled.reply?["duplicate"] as? Bool == true
                    && uncertain(terminal.reply) && uncertain(timed.reply) && uncertain(afterPreparation.reply)
                    && [settled, terminal, timed, afterPreparation].allSatisfy { $0.reads == 1 && $0.waits == 0 })
        var result = flight
        result.lastResults = orphan.lastResults
        result.lastResults[0].state = "uncertain"
        let recorded = await replay([result])
        var change = PreparedChange(origin: "setup-api", label: "AI model", epoch: 0)
        change.id = id
        change.requestDigest = "d"
        result.slots["ai"] = .init(staged: .init(ticket: "current", change: change, stagedAt: at), active: nil)
        let pending = await replay([flight, result])
        log.check("PO13f current tickets and settled results outrank stale admissions",
                  recorded.waits == 0 && uncertain(recorded.reply) && recorded.reply?["ticket"] as? String == "old"
                    && pending.waits == 1 && pending.reply?["state"] as? String == "pending"
                    && pending.reply?["ticket"] as? String == "current" && pending.reply?["duplicate"] as? Bool == true)
        let missing = await replay([Document()])
        let damaged = await replay([nil])
        let aged = await replay([snapshot("pending")])
        log.check("PO13g only initial misses or read failures defer to admission",
                  missing.reply == nil && damaged.reply == nil && aged.reply?["state"] as? String == "unknown"
                    && aged.reply?["duplicate"] as? Bool == true && aged.reply?["ok"] as? Bool == false
                    && [missing, damaged, aged].allSatisfy { $0.reads == 1 && $0.waits == 0 })
    }
}
