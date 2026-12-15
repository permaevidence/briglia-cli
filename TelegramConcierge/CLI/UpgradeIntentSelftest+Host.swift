import ArgumentParser
import BrigliaLink
import Foundation

extension UpgradeIntentSelftest {
    @MainActor func hostUpdateChecks(_ log: HostCheckLog) async throws {
        let now = Self.instant
        let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = UpgradeIntentStore(root: root)
        let epoch = try store.startup(now: now).epoch
        hostWireChecks(log)
        #if os(macOS)
        try MacAppsFixture.checkHostIdentities(development: true)
        #endif
        let parent = HostPeer.Parent(pid: 7, seconds: 12345, micros: 123)
        log.check("host peer must be the same parent incarnation with valid code",
                  HostPeer.matches(parent, current: parent, pid: 7, valid: true)
                    && !HostPeer.matches(parent, current: parent, pid: 8, valid: true)
                    && !HostPeer.matches(parent, current: parent, pid: 7, valid: false)
                    && !HostPeer.matches(parent, current: .init(pid: 7, seconds: 12345, micros: 124), pid: 7, valid: true)
                    && !HostPeer.matches(nil, current: nil, pid: 7, valid: true))
        func state(_ features: String) -> HostContext.State {
            HostContext.read(environment: [HostContext.hostKey: "1", HostContext.featuresKey: features], pid: 3, headless: true)
        }
        let features = "unified_updates,host_api_max=2"
        log.check("feature negotiation and independent launch",
                  state(features).maximum == 2 && state(features).features.contains("unified_updates")
                    && ["", "0", "-1", "x", "2.0", "2 host_api_max=4"].allSatisfy { state("host_api_max=" + $0).maximum == 1 }
                    && HostContext.independentEnvironment([HostContext.featuresKey: features]).isEmpty)
        var adopted = state("unified_updates host_api_max=1")
        adopted.parent = HostPeer.parent()
        HostContext.setForTesting(adopted)
        defer {
            HostUpdates.shared.invalidate()
            HostContext.setForTesting(nil)
            HostDir.failReplaceFlushForTesting = nil
        }

        let id = epoch.issue(now: now)
        let offer = HostReport.Offer(offer_id: "verified", version: "0.1.5", sequence: 5, host_api: 2)
        func report(_ updater: String = "ok", _ receipts: [HostReport.Receipt] = [], ack: [String] = []) -> HostReport {
            .init(generation: epoch.generation, adoption_id: Self.testAdoptionID, launch: .current, updater: updater, host_api_max: 1,
                  app: .init(version: "0.1.4", sequence: 4, offer: offer, checked_at: now, check: "ok"),
                  steps: receipts, notices_acked: ack)
        }
        let managed = HostUpdates.View(kind: "managed", report: report(), at: now)
        func receipt(_ state: String, _ txn: String? = nil, gen: Int = 1) -> HostReport.Receipt {
            .init(id: id, step_gen: gen, state: state, txn: txn, outcome: nil)
        }
        func request(_ txn: String = "reserved", gen: Int = 1, claim: String = "claim") -> UpgradeIntent.Authorization {
            .init(id: id, step_gen: gen, offer_id: offer.offer_id, claim: claim, txn: txn, generation: epoch.generation)
        }
        let start = ContinuousClock.Instant.now
        let updates = HostUpdates.shared
        updates.record(report(), now: now, instant: start)
        let active = updates.view(generation: epoch.generation, instant: start)
        #if os(macOS)
        log.check("current authenticated report, 24-hour continuous expiry and generation fence",
                  active.managed && active.offer == offer
                    && updates.view(generation: 0, instant: start + .seconds(86_399)).managed
                    && !updates.view(generation: 0, instant: start + .seconds(86_400)).managed
                    && !updates.view(generation: 1, instant: start).managed)
        var changed = adopted
        changed.parent = nil
        HostContext.setForTesting(changed)
        log.check("parent loss ends management immediately", !updates.current.managed)
        changed = adopted
        changed.image += 1
        HostContext.setForTesting(changed)
        log.check("image replacement forgets the report", updates.current.kind == "host_unreported")
        HostContext.setForTesting(state(""))
        log.check("legacy host has no management", updates.current.kind == "legacy_host")
        HostContext.setForTesting(adopted)
        #else
        log.check("Linux can never be managed", !active.managed && active.kind == "none" && !HostPeer.authenticated(-1))
        #endif

        func manifest(_ field: Any) throws -> ReleaseSigning.Manifest {
            var m = Self.manifest()
            var fields = try JSONSerialization.jsonObject(with: m.payload) as! [String: Any]
            fields["min_host_api"] = field
            m.payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            return m
        }
        for bad in [true, "1", 0, -1, 1.5, NSNull()] as [Any] {
            let m = try manifest(bad)
            log.check("malformed min_host_api", UpgradeService.hostRefusal(m, maximum: 2) == "manifest_invalid"
                      && UpgradeObservation.verified(m, now: now, floor: nil).failure == "manifest_invalid")
        }
        let m = try manifest(2)
        let check = UpgradeObservation.verified(m, now: now, floor: nil)
        log.check("real gate preserves the observation for planning",
                  UpgradeService.hostRefusal(m, maximum: 1) == "needs_newer_host" && UpgradeService.hostRefusal(m, maximum: 2) == nil
                    && check.selection.cli != nil && check.minimumHostAPI == 2
                    && managed.selection(check).token != check.selection.token)
        func intent(_ maximum: Int) -> UpgradeIntent {
            var record = UpgradeIntent(id: id, generation: 0, now: now, selection: managed.selection(check), authority: .app)
            record.offer = offer
            record.lastHostAt = now
            record.plan(check, now: now, maximum: maximum)
            return record
        }
        var only = UpgradeIntent(id: id, generation: 0, now: now,
                                 selection: .init(offerID: offer.offer_id), authority: .app)
        only.offer = offer
        only.lastHostAt = now
        try appReceiptChecks(log, initial: only, host: managed, now: now)
        let unknown = only.authorizeApp(request(), host: managed, now: now, read: { _ in .unknown })
        let absent = only.authorizeApp(request(), host: .init(), now: now)
        log.check("app alone waits on unknown authority or missing management", only.valid && only.appReady
                  && unknown == .busy && absent == .busy && only.transactionID == nil)
        _ = only.authorizeApp(request(), host: managed, now: now)
        only.apply(report("ok", [receipt("done", "reserved")]), now: now)
        log.check("app alone settles without an engine restart", only.valid && only.cli == nil && only.outcome == "done")
        var normal = intent(2)
        log.check("CLI first blocks early authorization", normal.cliReady && !normal.appReady
                  && normal.authorizeApp(request(), host: managed, now: now) == .busy)
        normal.finish(.failed, code: "offline", now: now)
        log.check("CLI failure stops app", normal.valid && normal.app?.outcome == "not_started")
        var ready = intent(2)
        ready.finish(.done, code: "done", now: now)
        log.check("CLI proof makes the app wanted", ready.valid && ready.appReady && !ready.decided)
        var cancelled = ready
        cancelled.cancel("cancelled_user", now: now)
        log.check("cancel before authorization wins, completed engine stays done", cancelled.valid && cancelled.outcome == "partial"
                  && cancelled.authorizeApp(request(), host: managed, now: now) == .superseded)
        var revoked = ready
        revoked.grants[0].steps = [.cli]
        let refusal = revoked.authorizeApp(request(), host: managed, now: now)
        log.check("a CLI-only grant cannot authorize the app", refusal == .revoked && revoked.app?.state == .revoked)
        var abandoned = ready
        abandoned.observeHost(false, now: now)
        abandoned.apply(report(), now: now + 86_400)
        log.check("late adoption cannot resume an abandoned app", abandoned.app?.outcome == "host_gone")
        var leaving = ready
        leaving.apply(report("leaving"), now: now)
        log.check("leaving cancels the unauthorized app step", leaving.valid && leaving.app?.state == .cancelled)
        var first = intent(1)
        log.check("app API prerequisite", first.valid && !first.cliReady && first.orderedSteps.first?.kind == .app && first.appReady)
        first.apply(report("ok", [receipt("claimed")]), now: now)
        let authorized = first.authorizeApp(request(), host: managed, now: now)
        let wrong = first.authorizeApp(request(claim: "another"), host: managed, now: now)
        let replay = first.authorizeApp(request(), host: managed, now: now)
        let different = first.authorizeApp(request("other"), host: managed, now: now)
        log.check("claim and stable reserved transaction", wrong == .superseded && authorized == nil && replay == nil
                  && different == .superseded && first.valid)
        var partial = first
        partial.cancel("cancelled_user", now: now)
        partial.apply(report("leaving", [receipt("done", "other")]), now: now)
        log.check("late cancellation and unrelated transaction leave authorized step alone",
                  partial.valid && partial.app?.state == .authorized && partial.cli?.state == .cancelled)
        var released = first
        released.apply(report("ok", [receipt("released", "reserved")]), now: now)
        let old = released.authorizeApp(request(), host: managed, now: now)
        log.check("verified release increments generation and excludes old claimant", released.valid && released.app?.stepGen == 2 && old == .superseded)
        var failed = first
        failed.apply(report("ok", [receipt("rolled_back", "reserved")]), now: now)
        log.check("failed prerequisite ends dependent", failed.valid && failed.cli?.outcome == "prerequisite_failed")
        first.apply(report("ok", [receipt("done", "reserved")]), now: now)
        log.check("matching receipt waits for new image", first.valid && !first.cliReady)
        adopted.image += 1
        HostContext.setForTesting(adopted)
        log.check("new image reevaluates dependent engine", first.cliReady)
        do {
            try store.accept(managed.report!, now: now)
            log.check("old launch is refused", false)
        } catch HostReport.Failure.staleImage { log.check("old launch is refused", true) }
        for word in ["unavailable", "leaving"] {
            updates.record(report(word), now: now)
            log.check("management ends on \(word)", !updates.current.managed && updates.current.offer == nil)
        }
        updates.record(report(), now: now)
        try store.transaction(now: now) { files, _ in try files.save(ready) }
        #if os(macOS)
        let additional = root.appendingPathComponent("admissions")
        try FileManager.default.createDirectory(at: additional, withIntermediateDirectories: false)
        let admissions = UpgradeIntentStore(root: additional)
        let tokens = try admissions.startup(now: now).epoch
        try admissions.transaction(now: now) { files, _ in try files.write(check, "check.json") }
        let adm = tokens.issue(now: now)
        func submit(_ name: String, _ offerID: String?, _ token: String?) throws -> UpgradeIntentStore.Admission? {
            try admissions.admit(now: now, generation: 0, id: name, authority: .app, token: token,
                                 offerID: offerID, bindCurrent: false)
        }
        let selection = managed.selection(check)
        log.check("unknown offer, stale token and app-made id refused",
                  refuses(.superseded) { _ = try submit(adm, "unknown", selection.token) }
                    && refuses(.superseded) { _ = try submit(adm, offer.offer_id, check.selection.token) }
                    && refuses(.token) { _ = try submit("arbitrary", offer.offer_id, nil) })
        updates.record(report(), now: now, instant: start - .seconds(86_400))
        log.check("expired offer refused", refuses(.busy) { _ = try submit(adm, offer.offer_id, selection.token) })
        updates.record(report(), now: now)
        let made = try submit(adm, offer.offer_id, selection.token)
        let repeated = try submit(adm, offer.offer_id, selection.token)
        log.check("authenticated offer admitted once, ordered by host API", made?.intent.offer == offer
                  && made?.intent.orderedSteps.first?.kind == .app && repeated?.intent.id == adm
                  && admissions.read(now: now).value?.records.count == 1)
        let projection = UpgradeStatus(now: now, blocked: false, store: admissions)
        let wanted = projection.host["app_step_wanted"] as? [String: Any]
        let card = projection.phone
        log.check("one selection and management decision on both surfaces",
                  wanted?["id"] as? String == adm && wanted?["step_gen"] as? Int == 1
                    && wanted?["offer_id"] as? String == offer.offer_id
                    && (projection.host["cli"] as? [String: Any])?["eligible"] as? Bool == false
                    && card?.member("app")?.member("kind") == .string("managed")
                    && card?.member("app")?.member("offer")?.member("version") == .string(offer.version)
                    && card?.member("app")?.member("checked_at") == .integer(Int64(now))
                    && card?.member("token") == .string(selection.token) && (card?.encoded().utf8.count ?? 769) <= 768)
        _ = try admissions.cancel(now: now, generation: 0, id: adm)
        let offID = tokens.issue(now: now)
        let off = try submit(offID, nil, nil)
        let again = try submit(offID, nil, nil)
        log.check("Off submission retries its token without adding another app step",
                  off?.intent.app == nil && off?.intent.cli?.outcome == "needs_newer_host"
                    && again?.intent.id == offID && admissions.read(now: now).value?.records.count == 2)
        try admissions.withFiles { files in try files.write(UpgradeGeneration(generation: 1), "generation") }
        log.check("initial generation cannot cross a wipe", refuses(.stale) { _ = try submit(offID, nil, nil) })
        var confirms = 0
        HostDir.failReplaceFlushForTesting = { name in
            guard name == id + ".json" else { return false }
            confirms += 1
            return confirms > 1
        }
        do {
            _ = try store.authorize(request(), now: now)
            log.check("never acknowledge unconfirmed authorization", false)
        } catch is UpgradeIntentStore.Uncertain { log.check("never acknowledge unconfirmed authorization", true) }
        HostDir.failReplaceFlushForTesting = nil
        log.check("the uncertain decision was written", store.read(now: now).value?.active?.transactionID == "reserved")
        let recovered = try store.authorize(request(), now: now)
        log.check("lost authorization reply confirmed on retry", recovered == nil && store.read(now: now).value?.active?.transactionID == "reserved")
        #endif
        try store.withFiles { files in try files.write(PendingUpgradeWipe(root: root, old: 0), "pending-wipe") }
        log.check("a pending wipe refuses even an authorization replay", refuses(.unreadable) { _ = try store.authorize(request(), now: now) })
        try hostNoticeChecks(log, root: root, report: report(), now: now)
    }
}

extension UpgradeIntentSelftest {
    private func hostWireChecks(_ log: HostCheckLog) {
        var start: [String: Any] = ["generation": "none", "token": NSNull(), "offer_id": NSNull()]
        log.check("only an app can start with none", HostUpdateRequest.generation(start, fromApp: true) == 0
                  && HostUpdateRequest.generation(start, fromApp: false) == nil)
        for key in ["token", "offer_id"] {
            var bound = start
            bound[key] = "selection"
            log.check("none cannot bind \(key)", HostUpdateRequest.generation(bound, fromApp: true) == nil)
        }
        start["generation"] = NSNull()
        log.check("null generation refused", HostUpdateRequest.generation(start, fromApp: true) == nil)
        start["generation"] = 3
        log.check("numeric generation retained", HostUpdateRequest.generation(start, fromApp: true) == 3)

        let fresh: [String: Any] = ["version": "0.1.4", "sequence": 4, "check": "none",
                                    "checked_at": NSNull(), "offer": NSNull()]
        var wire: [String: Any] = ["type": "host_updates_report", "ref": "r", "generation": 0,
            "adoption_id": Self.testAdoptionID,
            "launch": ["instance_id": "test", "image": 1] as [String: Any], "updater": "ok",
            "host_api_max": 1, "app": fresh, "steps": [], "notices_acked": []]
        log.check("first heartbeat has no check or offer", HostUpdateRequest.report(wire) != nil)
        for key in ["ref", "offer", "checked_at"] {
            var missing = wire
            if key == "ref" { missing[key] = nil }
            else {
                var app = fresh
                app[key] = nil
                missing["app"] = app
            }
            log.check("missing \(key) refused", HostUpdateRequest.report(missing) == nil)
        }
        for check in ["ok", "failed", "off", "none"] {
            var app = fresh
            app["check"] = check
            wire["app"] = app
            log.check("null checked_at with \(check)", (HostUpdateRequest.report(wire) != nil) == (check == "none"))
            app["checked_at"] = 123
            wire["app"] = app
            log.check("integer checked_at with \(check)", (HostUpdateRequest.report(wire) != nil) == (check != "none"))
        }
        for bad in [true, "1", 1.5, 1.0, -1] as [Any] {
            var app = fresh
            app["check"] = "ok"
            app["checked_at"] = bad
            wire["app"] = app
            log.check("invalid checked_at \(bad)", HostUpdateRequest.report(wire) == nil)
        }
        wire["app"] = fresh
        var step: [String: Any] = ["id": "test", "step_gen": 1, "claim": "starter",
                                   "state": "failed", "outcome": "download:offline", "txn": NSNull()]
        wire["steps"] = [step]
        log.check("explicit null transaction and named claim", HostUpdateRequest.report(wire)?.steps.first?.claim == "starter")
        step["txn"] = nil
        wire["steps"] = [step]
        log.check("missing transaction is not a null transaction", HostUpdateRequest.report(wire) == nil)
    }

    private func appReceiptChecks(_ log: HostCheckLog, initial: UpgradeIntent, host: HostUpdates.View, now: Int) throws {
        let source = host.report!
        func report(_ state: String, txn: String? = nil, claim: String? = nil,
                    outcome: String? = nil, gen: Int = 1) -> HostReport {
            let step = HostReport.Receipt(id: initial.id, step_gen: gen, state: state, txn: txn,
                                          outcome: outcome, claim: claim)
            return HostReport(generation: source.generation, adoption_id: source.adoption_id, launch: source.launch, updater: source.updater,
                              host_api_max: source.host_api_max, app: source.app, steps: [step], notices_acked: [])
        }
        func request(_ gen: Int) -> UpgradeIntent.Authorization {
            .init(id: initial.id, step_gen: gen, offer_id: initial.offer!.offer_id,
                  claim: "claim\(gen)", txn: "txn\(gen)", generation: initial.generation)
        }
        var claimed = initial
        claimed.apply(report("claimed", claim: "claim1"), now: now)
        claimed.apply(report("authorizing", claim: "other"), now: now)
        let other = UpgradeIntent.Authorization(id: initial.id, step_gen: 1, offer_id: initial.offer!.offer_id,
                                                claim: "other", txn: "txn1", generation: initial.generation)
        log.check("the first named claim owns this generation", claimed.valid && claimed.claim == "claim1"
                  && claimed.authorizeApp(other, host: host, now: now) == .superseded)
        for state in ["not_opened", "failed", "superseded"] {
            var direct = initial
            direct.apply(report(state, claim: "unbound"), now: now)
            log.check("unbound claim refused for \(state)", direct.app == initial.app)
            direct.apply(report(state), now: now)
            log.check("no claim before \(state)", direct.valid && !direct.active && direct.app?.outcome == state)
            var record = claimed
            record.apply(report(state, claim: "other"), now: now)
            record.apply(report(state, txn: "txn1", claim: "claim1"), now: now)
            log.check("wrong claim or non-null txn refused for \(state)", record.app == claimed.app && record.active)
            record.apply(report(state, claim: "claim1", outcome: state), now: now)
            log.check("matching pre-authorization \(state) settles", record.valid && !record.active
                      && record.app?.outcome == state && record.app?.state == (state == "superseded" ? .superseded : .failed))
        }
        for state in ["expired", "done", "damaged", "rolled_back"] {
            var record = claimed
            record.apply(report(state), now: now)
            log.check("\(state) requires authorization", record.app == claimed.app)
        }
        var authorized = claimed
        log.check("authorize reported claim", authorized.authorizeApp(request(1), host: host, now: now) == nil)
        var retry = authorized
        retry.apply(report("expired", txn: "other"), now: now)
        retry.apply(report("expired"), now: now)
        log.check("expiry needs the authorized txn", retry.valid && retry.app?.state == .authorized
                  && retry.transactionID == "txn1" && retry.app?.stepGen == 1)
        retry.apply(report("expired", txn: "txn1", outcome: "expired"), now: now)
        log.check("expiry retires the authorization", retry.valid && retry.app?.state == .wanted
                  && retry.app?.stepGen == 2 && retry.claim == nil && retry.transactionID == nil
                  && retry.authorizationImage == nil && retry.authorizeApp(request(1), host: host, now: now) == .superseded)
        retry.apply(report("claimed", claim: "claim2", gen: 2), now: now)
        log.check("new claim recorded before authorization", retry.valid && retry.app?.state == .claimed
                  && retry.claim == "claim2" && retry.transactionID == nil)
        let accepted = retry.authorizeApp(request(2), host: host, now: now)
        retry.apply(report("expired", txn: "txn1"), now: now)
        log.check("new generation can claim and authorize again", accepted == nil && retry.valid
                  && retry.app?.state == .authorized && retry.transactionID == "txn2" && retry.claim == "claim2"
                  && retry.authorizationImage == .current)

        let limit = String(repeating: "a", count: 24)
        for code in ["_", "9:_", "download:offline", limit, limit + ":" + limit] {
            for after in [false, true] {
                var record = after ? authorized : claimed
                record.apply(report("failed", txn: after ? "txn1" : nil, outcome: code), now: now)
                let saved = try JSONDecoder().decode(UpgradeIntent.self, from: JSONEncoder().encode(record))
                let steps = UpgradeStatus.intent(saved)["steps"] as? [[String: Any]]
                log.check("bounded failure retained privately \(code)", saved.valid && !saved.active
                          && saved.app?.outcome == code && saved.line.contains("Briglia for Mac — failed")
                          && steps?.first?["outcome"] as? String == "failed")
            }
        }
        for code in ["", "A", "a-b", "a b", "a\n", "é", "a:", ":b", "a:b:c", limit + "a", "a:" + limit + "a"] {
            let invalid = report("failed", outcome: code)
            var record = claimed
            record.apply(invalid, now: now)
            log.check("malformed failure refused", !invalid.valid && record.app == claimed.app)
            record.endApp(.failed, code, now: now)
            log.check("malformed stored failure refused", !record.valid)
        }
        for state in ["claimed", "not_opened", "superseded", "released", "expired", "done", "damaged", "rolled_back"] {
            let invalid = report(state, txn: "txn1", outcome: "complete")
            var record = authorized
            record.apply(invalid, now: now)
            log.check("mismatched outcome refused for \(state)", !invalid.valid && record.app == authorized.app)
        }
    }
}

extension UpgradeIntentSelftest {
    @MainActor private func hostNoticeChecks(_ log: HostCheckLog, root: URL, report: HostReport, now: Int) throws {
        let paths = UpdateNoticeStore.Paths(setting: root.appendingPathComponent("setting"),
                                            lock: root.appendingPathComponent("notice.lock"),
                                            state: root.appendingPathComponent("notice.json"))
        let date = Date(timeIntervalSince1970: Double(now))
        let domain = UpdateNoticeService.noticeDomain(.effective)
        let service = UpdateNoticeService(deps: .init(paths: paths, now: { date }, installed: adaCLIReleaseSequence,
            installedVersion: adaCLIVersion, policy: .effective, platform: UpgradeService.platformKey,
            fetch: { Self.manifest() }, trustFloor: { ReleaseTrustStore.floor(at: ReleaseTrustStore.fileURL, for: ReleasePolicy.effective.trustDomain) },
            jitter: { 0 }, newClassId: { "0000000000000001" }, language: { "en" }, isIdle: { true },
            destination: { .init(channelKind: "host", chatId: nil, channelGeneration: 0) },
            channelGeneration: { _ in 0 }, send: { _ in .ambiguous }, log: { _ in }))
        try UpdateNoticeStore.transaction(paths, now: date) { _, state in
            UpdateNotice.observe(&state, .init(domain: domain, sequence: adaCLIReleaseSequence + 1, version: "9.9.21",
                contentId: "test", manifestDigest: "test", expires: date.addingTimeInterval(86400),
                security: .absent, components: .none, hasBuild: true), env: service.env)
            return (true, ())
        }
        guard let release = service.consumeNext(), let id = release.hostID else { throw ExitCode(1) }
        var reminder = release
        reminder.kind = .reminder
        reminder.hostID = HostContext.newInstanceID()
        try UpdateNoticeStore.transaction(paths, now: date) { _, state in
            state.attempts.append(reminder)
            return (true, ())
        }
        func notices(_ at: Int) -> [String] {
            UpdateNoticeService.hostNotices(now: at, paths: paths).compactMap { $0["id"] as? String }
        }
        log.check("durable host transport, distinct release and reminder", release.text.isEmpty && notices(now).count == 2)
        let ack = HostReport(generation: report.generation, adoption_id: report.adoption_id, launch: report.launch, updater: "ok", host_api_max: 1,
                             app: report.app, steps: [], notices_acked: [id])
        for _ in 0..<2 { try UpdateNoticeService.receiveHostReport(ack, now: now, paths: paths) }
        log.check("ack replay cannot consume the reminder", notices(now) == [reminder.hostID!]
                  && UpdateNoticeStore.snapshot(paths).1?.lastOutcome?.outcome == .accepted)
        try UpdateNoticeStore.transaction(paths, now: date) { _, state in
            var refused = release
            refused.channelKind = "telegram"
            refused.hostID = nil
            state.attempts.append(refused)
            return (true, ())
        }
        try UpdateNoticeService.receiveHostReport(report, now: now, paths: paths)
        log.check("management settles refused chat", UpdateNoticeStore.snapshot(paths).1?.attempt(.release) == nil
                  && UpdateNoticeStore.snapshot(paths).1?.lastOutcome?.outcome == .dropped)
        try UpdateNoticeService.receiveHostReport(report, now: now + 3600, paths: paths)
        log.check("unacknowledged host notice expires", notices(now + 3600).isEmpty
                  && UpdateNoticeStore.snapshot(paths).1?.attempts.isEmpty == true)
    }
}

extension HostContractSocket {
    @MainActor static func updates(_ log: HostCheckLog, manager: ConversationManager) async {
        reset(manager)
        defer { reset(manager) }
        var hosted = HostContractLab.hostedState()
        hosted.features.insert("unified_updates")
        hosted.parent = HostPeer.parent()
        HostContext.setForTesting(hosted)
        let now = manager.upgradeClock()
        guard let view = try? UpgradeIntentStore.live.startup(now: now) else { return log.check("updates startup", false) }
        let generation = view.epoch.generation
        let id = view.epoch.issue(now: now)
        await checkUpdateFraming(log, id: id, generation: generation, now: now)
        for verb in ["host_updates_report", "upgrade_request", "upgrade_authorize"] {
            let response = await ask(["type": verb, "origin": "app", "generation": generation, "id": id], reply: verb + "_result")
            log.check("same UID without parent identity refused for \(verb)", response?["refused"] as? String == "revoked")
        }
        for verb in ["upgrade_get", "upgrade_request", "upgrade_cancel"] {
            let response = await ask(["type": verb, "origin": "terminal", "generation": generation + 1, "id": id,
                                      "offer_id": NSNull()], reply: verb + "_result")
            log.check("socket generation \(verb)", response?["refused"] as? String == "stale_generation")
        }
        let created = await ask(["type": "upgrade_request", "origin": "terminal", "generation": generation,
                                 "id": id, "token": NSNull(), "offer_id": NSNull()], reply: "upgrade_request_result")
        let got = await ask(["type": "upgrade_get", "generation": generation, "id": id], reply: "upgrade_get_result")
        let stopped = await ask(["type": "upgrade_cancel", "generation": generation, "id": id], reply: "upgrade_cancel_result")
        log.check("terminal wire admission, read and cancel", created?["ok"] as? Bool == true
                  && (got?["intent"] as? [String: Any])?["id"] as? String == id && stopped?["ok"] as? Bool == true)
        let job = UUID()
        manager.watcherChecksInFlight.insert(job)
        let instance = HostContext.instanceID
        let busy = await quit("update", 90, instance, intent: "handover", condition: "update_ready")
        manager.watcherChecksInFlight.remove(job)
        let again = await quit("update", 90, instance, intent: "handover", condition: "update_ready")
        log.check("background watcher blocks only update hand-over, refusal kept",
                  busy?["decision"] as? String == "refused" && (busy?["reason"] as? String)?.hasPrefix("busy:") == true
                    && again?["reason"] as? String == busy?["reason"] as? String && !manager.admissionPaused)

        let clean = ConversationManager()
        clean.upgradePollingProducers = true
        let request = HostQuit.Request(attempt: "drain", seq: 91, instanceID: instance, stop: false, confirmed: false)
        let drain = Task { @MainActor in await HostQuit.shared.updateHandover(request, manager: clean) }
        let paused = await HostContractLab.waitUntilAsync(3) { clean.admissionPaused }
        let cancel = HostQuit.shared.cancel(attempt: request.attempt, seq: request.seq)
        clean.upgradePollingProducers = false
        let result = await drain.value
        log.check("handover closes admission, drains and honors cancellation",
                  paused && cancel.decision == "cancelled" && result == .cancelled && !clean.admissionPaused)
        var next = request
        next.seq += 1
        next.attempt = "ready"
        let accepted = await HostQuit.shared.updateHandover(next, manager: clean)
        log.check("drained handover keeps admission closed", accepted == .accepted && clean.admissionPaused)
        reset(clean)
    }
}
