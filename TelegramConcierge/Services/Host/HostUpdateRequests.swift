import Foundation
import CoreFoundation

enum HostUpdateRequest {
    /// upgrade_request from the Mac uses "none" before the first status
    /// read, with null token and offer_id. It can only address generation
    /// zero. JSON null is never a generation.
    static func generation(_ object: [String: Any], fromApp: Bool, report: Bool = false) -> Int? {
        // Reports check the integer's value against the nonnegative store
        // generation only after authentication and complete receipt validation.
        if integer(object["generation"]), let n = object["generation"] as? NSNumber,
           let g = Int(n.stringValue), report || g >= 0 { return g }
        guard fromApp, object["token"] is NSNull, object["offer_id"] is NSNull,
              object["generation"] as? String == "none" else { return nil }
        return 0
    }

    static func integer(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
        return !["f", "d"].contains(String(cString: n.objCType)) && Int(n.stringValue) != nil
    }

    /// host_updates_report requires a string ref and both app fields.
    /// offer is null without an offer. checked_at is null exactly for
    /// check "none" (before the first check after install or reinstall),
    /// otherwise an integer. Check presence before optional decoding.
    static func report(_ object: [String: Any]) -> HostReport? {
        try? checkedReport(object)
    }

    // Missing wire fields are unreadable, including nullable keys that
    // Decodable would silently treat as nil. Only a complete report can
    // fail the domain checks with invalid_report.
    static func checkedReport(_ object: [String: Any]) throws -> HostReport {
        guard object["ref"] is String,
              let adoption = object["adoption_id"] as? String, UpgradeGeneration.hex(adoption),
              let app = object["app"] as? [String: Any], app["offer"] != nil,
              let checked = app["checked_at"] else { throw UpgradeRefusal.unreadable }
        guard checked is NSNull || integer(checked), integer(object["host_api_max"]),
              integer(app["sequence"]), integer((object["launch"] as? [String: Any])?["image"]) else {
            throw UpgradeRefusal.unreadable
        }
        if let offer = app["offer"] as? [String: Any] {
            guard integer(offer["sequence"]), integer(offer["host_api"]) else { throw UpgradeRefusal.unreadable }
        }
        guard let steps = object["steps"] as? [[String: Any]] else { throw UpgradeRefusal.unreadable }
        for step in steps {
            guard step["txn"] != nil, step["outcome"] is String, integer(step["step_gen"]) else {
                throw UpgradeRefusal.unreadable
            }
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        let report = try JSONDecoder().decode(HostReport.self, from: data)
        guard report.valid else { throw HostReport.Failure.invalidReport }
        return report
    }
}

extension ConversationManager {
    /// Called only by the same-uid socket. Authentication uses the accepted
    /// descriptor, never any credential supplied by the request.
    /// `freeAt`: nobody had anything to do at this work generation, looked at just now. Only for one that nobody asked for.
    func updateRequest(_ type: String, _ object: [String: Any], fd: Int32, freeAt work: UInt64? = nil) -> [String: Any] {
        receiveUpdateRequest(type, object, store: .live, freeAt: work) { HostPeer.authenticated(fd) }
    }

    /// `work`: the generation of a look that was made earlier.
    func updateRequestForTesting(_ type: String, _ object: [String: Any], store: UpgradeIntentStore, app: Bool = true,
                                 everyoneFree: Bool = true, work: UInt64? = nil) -> [String: Any] {
        precondition(adaCLIVersion.hasSuffix("-dev") && store.hostUpdates !== HostUpdates.shared &&
                     store.root != UpgradeIntentStore.live.root)
        return receiveUpdateRequest(type, object, store: store, freeAt: everyoneFree ? work ?? UpgradeWork.shared.free ?? 0 : nil) { app }
    }

    private func receiveUpdateRequest(_ type: String, _ object: [String: Any], store: UpgradeIntentStore, freeAt work: UInt64?,
                                      authenticated: () -> Bool) -> [String: Any] {
        let now = upgradeClock()
        func refuse(_ code: String) -> [String: Any] { ["ok": false, "refused": code] }
        let origin = object["origin"] as? String
        let fromApp = type == "upgrade_request" && origin == "app"
        let report = type == "host_updates_report"
        guard let generation = HostUpdateRequest.generation(object, fromApp: fromApp, report: report) else {
            return refuse("stale_generation")
        }
        // Only the Mac app starts one by itself, so only it may take one back as such.
        if report || type == "upgrade_authorize" || type == "upgrade_permit" || fromApp || object["automatic"] != nil {
            guard authenticated() else { return refuse("revoked") }
        }
        let id = object["id"] as? String
        if object["id"] != nil, id == nil, !report { return refuse("request_unreadable") }
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
        }
        do {
            if type == "upgrade_get" {
                let found = try store.withFiles { files -> UpgradeIntent in
                    let view = try files.snapshot(now: now, prune: false)
                    guard view.epoch.generation == generation else { throw UpgradeRefusal.stale }
                    guard let id, let record = view.find(id) else { throw UpgradeRefusal.unknown }
                    return try files.confirm(record, id: id).intent
                }
                return ["intent": UpgradeStatus.intent(found)]
            }
            guard AssistantProfile.isDefault, !upgradeWorkerClosing, !HostQuit.shared.accepted else { throw UpgradeRefusal.busy }
            if type == "upgrade_permit" {
                guard let view = store.read(now: now).value else { throw UpgradeRefusal.busy }
                guard view.epoch.generation == generation else { throw UpgradeRefusal.stale }
                guard let id, let record = view.active, record.id == id, record.automatic == true else { throw UpgradeRefusal.unknown }
                store.hostUpdates.permit(id)
                // It may be waiting for this word.
                resumeUpgradeIntent()
                return ["ok": true]
            }
            if report {
                let value = try HostUpdateRequest.checkedReport(object)
                if isRestoringMind {
                    try store.negativeHeartbeat(value, now: now)
                    throw UpgradeRefusal.busy
                }
                if let claimed = try store.accept(value, now: now), ownsUpgradeWork {
                    let key = UUID()
                    upgradeReportTasks[key] = Task { @MainActor [weak self] in
                        guard let self else { return }
                        defer { self.upgradeReportTasks[key] = nil }
                        await self.sendUpgradeProgress("Updating Briglia for Mac…", for: claimed, step: .app)
                    }
                }
                resumeUpgradeIntent()
                sendPhoneStateChanged()
                return ["ok": true]
            }
            guard !isRestoringMind else { throw UpgradeRefusal.busy }
            if type == "upgrade_authorize" {
                guard !admissionPaused else { throw UpgradeRefusal.busy }
                guard HostUpdateRequest.integer(object["step_gen"]) else { throw UpgradeRefusal.unreadable }
                let request = try decode(UpgradeIntent.Authorization.self)
                guard HostReport.identifier(request.claim), HostReport.identifier(request.txn) else { throw UpgradeRefusal.superseded }
                guard request.step_gen > 0, HostReport.identifier(request.id), HostReport.identifier(request.offer_id) else {
                    throw HostReport.Failure.invalidReport
                }
                let refusal = try store.authorize(request, now: now, freeAt: work, clock: upgradeClock)
                resumeUpgradeIntent()
                if let refusal { return refuse(refusal.rawValue) }
                return ["ok": true]
            }
            if type == "upgrade_request", let epoch = store.read(now: now).value?.epoch,
               generation != epoch.generation { throw UpgradeRefusal.stale }
            guard let id else { throw UpgradeRefusal.token }
            guard object["automatic"] == nil || object["automatic"] as? Bool == true else { throw UpgradeRefusal.unreadable }
            let automatic = object["automatic"] != nil
            guard !automatic || fromApp || type == "upgrade_cancel" else { throw UpgradeRefusal.revoked }
            if type == "upgrade_cancel" {
                let result = try store.cancel(now: now, generation: generation, id: id, automatic: automatic)
                resumeUpgradeIntent()
                return ["ok": true, "intent": UpgradeStatus.intent(result)]
            }
            guard type == "upgrade_request", object["origin"] != nil else { throw UpgradeRefusal.revoked }
            guard let origin else { throw UpgradeRefusal.unreadable }
            guard fromApp || origin == "terminal" else { throw HostReport.Failure.invalidReport }
            guard !admissionPaused else { throw UpgradeRefusal.busy }
            let token = object["token"] as? String
            let offer = fromApp ? object["offer_id"] as? String : nil
            guard object["token"] != nil, !fromApp || object["offer_id"] != nil else { throw UpgradeRefusal.token }
            guard token != nil || object["token"] is NSNull,
                  !fromApp || offer != nil || object["offer_id"] is NSNull else { throw UpgradeRefusal.unreadable }
            if let offer, !HostReport.identifier(offer) { throw HostReport.Failure.invalidReport }
            if automatic {
                lookAgainIfOld(store, now: now)
                // Whoever begins to work after this look is asked again before anything of it begins.
                guard work != nil else { throw UpgradeRefusal.busy }
            }
            guard let result = try store.admit(now: now, generation: generation, id: id,
                    authority: fromApp ? .app : .terminal, token: token, offerID: offer,
                    bindCurrent: !fromApp, automatic: automatic) else { throw UpgradeRefusal.busy }
            // Taking an automatic one isn't the Mac app's word that it may begin: somebody may have come back since it asked.
            resumeUpgradeIntent()
            var reply: [String: Any] = ["ok": true, "intent": UpgradeStatus.intent(result.intent)]
            for kind in result.excluded { reply[kind.rawValue + "_step"] = "not_included" }
            return reply
        } catch HostReport.Failure.invalidReport {
            return refuse("invalid_report")
        } catch HostReport.Failure.staleImage {
            return refuse("stale_image")
        } catch let refusal as UpgradeRefusal {
            return refuse(refusal.rawValue)
        } catch is UpgradeIntentStore.Uncertain {
            if type != "upgrade_get" { resumeUpgradeIntent() }
            return refuse("uncertain")
        } catch {
            return refuse("request_unreadable")
        }
    }

    /// An automatic one needs a look from the last hour, and the regular ones are hours apart. It is refused now; the
    /// Mac app asks again after a quarter of an hour, and by then there is one.
    private func lookAgainIfOld(_ store: UpgradeIntentStore, now: Int) {
        guard let view = store.read(now: now).value, !UpgradeObservation.current(view, now: now).fresh(now: now) else { return }
        let at = Date(timeIntervalSince1970: TimeInterval(now))
        _ = try? UpdateNoticeStore.transaction(.live, now: at) { setting, s in
            guard setting.enabled else { return (false, ()) }
            UpdateNotice.checkSoon(&s, now: at)
            return (true, ())
        }
    }

    func scheduleHostWait(_ expected: UpgradeIntent) {
        guard ownsUpgradeWork, upgradeHostWait == nil else { return }
        upgradeHostWait = Task { @MainActor [weak self] in
            while let self, self.ownsUpgradeWork, !Task.isCancelled, !HostQuit.shared.accepted {
                let now = self.upgradeClock()
                let waiting = try? UpgradeIntentStore.live.hostWaitTick(expected, now: now)
                if waiting == false {
                    self.upgradeHostWait = nil
                    self.resumeUpgradeIntent()
                    return
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            self?.upgradeHostWait = nil
        }
    }
}

extension UpgradeIntentStore {
    func hostWaitTick(_ expected: UpgradeIntent, now: Int) throws -> Bool {
        try transaction(now: now) { files, view in
            guard var current = view.active, current.id == expected.id,
                  current.app?.state.terminal == false else { return false }
            let prior = current.missingSince
            current.endLateApp(now)
            let host = hostUpdates.view(generation: current.generation)
            if !host.managed || !current.matchesAdoption(host.report?.adoption_id) {
                current.observeHost(false, now: now)
            }
            if current.transactionID == nil, current.validity(for: .app, read: { $0.validity() }) == .revoked {
                current.revokeApp(now)
            }
            if current.app?.state.terminal == true || prior != current.missingSince { try files.save(current) }
            return current.app?.state.terminal == false
        }
    }

    // A verified negative is effective even while restore holds the
    // replacement gate. Read only if nullability depends on a reservation.
    func negativeHeartbeat(_ report: HostReport, now: Int) throws {
        guard report.valid else { throw HostReport.Failure.invalidReport }
        guard report.updater != "ok", hostUpdates.current.report?.generation == report.generation else { return }
        if report.steps.contains(where: { $0.txn == nil }) {
            try withFiles { files in
                let view = try files.snapshot(now: now, prune: false)
                try files.validateTransactions(report, in: view, retired: files.retiredTransactions())
                guard view.epoch.generation == report.generation else { throw UpgradeRefusal.stale }
            }
        }
        guard report.launch == .current else { throw HostReport.Failure.staleImage }
        hostUpdates.record(report, now: now)
    }

    @discardableResult
    func accept(_ report: HostReport, now: Int) throws -> UpgradeIntent? {
        try negativeHeartbeat(report, now: now)
        return try transaction(now: now, prune: false) { files, view in
            var retired = try files.retiredTransactions()
            try files.validateTransactions(report, in: view, retired: retired)
            guard view.epoch.generation == report.generation else { throw UpgradeRefusal.stale }
            guard report.launch == .current else { throw HostReport.Failure.staleImage }
            if !view.retiring.isEmpty {
                // Receipt grammar and generation are now known good. Move
                // expired reservations before acknowledging this batch.
                _ = try files.snapshot(now: now, prune: true)
                retired = try files.retiredTransactions()
            }
            hostUpdates.record(report, now: now)
            try files.reconcileRetired(retired, receipts: report.steps)
            var claimed: UpgradeIntent?
            for var current in view.records {
                if current.endForeign(report, now: now) { try files.save(current) }
                guard let prior = current.app else { continue }
                if prior.state.terminal {
                    guard report.steps.contains(where: {
                        $0.id == current.id && $0.step_gen == prior.stepGen && $0.txn == current.transactionID
                            && ($0.claim == nil || $0.claim == current.claim)
                    }) else { continue }
                    // A previous terminal save can be visible but uncertain.
                    // Confirm even if no active intent remains to be written.
                    _ = try files.confirm(current, id: current.id)
                    guard prior.outcome == "host_gone", current.transactionID != nil else { continue }
                }
                current.apply(report, now: now)
                if prior.state.terminal && current.app == prior { continue }
                try files.save(current)
                if prior != current.app && current.app?.state == .claimed { claimed = current }
            }
            try UpdateNoticeService.receiveHostReport(report, now: now)
            return claimed
        }
    }

    /// `freeAt`: see `updateRequest`. It still has to hold when the permission is stored, and so does the hour by `clock`.
    func authorize(_ request: UpgradeIntent.Authorization, now: Int, freeAt work: UInt64? = nil, clock: (() -> Int)? = nil) throws -> UpgradeRefusal? {
        try transaction(now: now) { files, view in
            guard view.epoch.generation == request.generation else { throw UpgradeRefusal.stale }
            guard var record = view.find(request.id) else { throw UpgradeRefusal.unknown }
            _ = try files.confirm(record, id: request.id)
            if record.transactionID != nil {
                return record.authorizeApp(request, host: hostUpdates.view(generation: request.generation), now: now)
            }
            return try UpgradeAuthority.serialized(record.grants, for: .app) {
                func allow(_ now: Int) throws -> UpgradeRefusal? {
                    let before = record.app
                    let result = record.authorizeApp(request, host: hostUpdates.view(generation: request.generation), now: now)
                    if result == nil || before != record.app {
                        try files.save(record)
                        _ = try files.confirm(record, id: request.id)
                    }
                    return result
                }
                guard record.automatic == true else { return try allow(now) }
                // Nobody has begun anything since the look, and nobody can until this is stored. The Mac app asks again
                // until its time is over.
                let answer: UpgradeRefusal?? = try UpgradeWork.shared.withFree { $0 == work ? try allow(clock?() ?? now) : .busy }
                return answer ?? .busy
            }
        }
    }
}
