import Foundation
import CoreFoundation

enum HostUpdateRequest {
    /// upgrade_request from the Mac uses "none" before the first status
    /// read, with null token and offer_id. It can only address generation
    /// zero. JSON null is never a generation.
    static func generation(_ object: [String: Any], fromApp: Bool) -> Int? {
        if let n = object["generation"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
           let g = Int(n.stringValue), g >= 0 { return g }
        guard fromApp, object["token"] is NSNull, object["offer_id"] is NSNull,
              object["generation"] as? String == "none" else { return nil }
        return 0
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
        guard let ref = object["ref"] as? String, !ref.isEmpty,
              let app = object["app"] as? [String: Any], app["offer"] != nil,
              let checked = app["checked_at"] else { throw UpgradeRefusal.unreadable }
        if !(checked is NSNull) {
            guard let n = checked as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString: n.objCType)) else { throw UpgradeRefusal.unreadable }
        }
        guard let steps = object["steps"] as? [[String: Any]] else { throw UpgradeRefusal.unreadable }
        for step in steps {
            if let state = step["state"] as? String, HostReport.Receipt.preAuthorizationFailures.contains(state),
               step["txn"] == nil { throw UpgradeRefusal.unreadable }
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
    func updateRequest(_ type: String, _ object: [String: Any], fd: Int32) -> [String: Any] {
        receiveUpdateRequest(type, object, store: .live) { HostPeer.authenticated(fd) }
    }

    func updateRequestForTesting(_ type: String, _ object: [String: Any], store: UpgradeIntentStore) -> [String: Any] {
        precondition(adaCLIVersion.hasSuffix("-dev") && store.hostUpdates !== HostUpdates.shared &&
                     store.root != UpgradeIntentStore.live.root)
        return receiveUpdateRequest(type, object, store: store) { true }
    }

    private func receiveUpdateRequest(_ type: String, _ object: [String: Any], store: UpgradeIntentStore,
                                      authenticated: () -> Bool) -> [String: Any] {
        let now = upgradeClock()
        func refuse(_ code: String) -> [String: Any] { ["ok": false, "refused": code] }
        let origin = object["origin"] as? String
        let fromApp = type == "upgrade_request" && origin == "app"
        let report = type == "host_updates_report"
        if report || type == "upgrade_authorize" || fromApp {
            guard authenticated() else { return refuse("revoked") }
        }
        guard let generation = HostUpdateRequest.generation(object, fromApp: fromApp) else {
            return refuse("stale_generation")
        }
        let id = object["id"] as? String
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
            guard AssistantProfile.isDefault, !isRestoringMind, !HostQuit.shared.accepted else { throw UpgradeRefusal.busy }
            if report {
                let value = try HostUpdateRequest.checkedReport(object)
                if let claimed = try store.accept(value, now: now) {
                    Task { @MainActor [weak self] in
                        await self?.sendUpgradeProgress("Updating Briglia for Mac…", for: claimed, step: .app)
                    }
                }
                resumeUpgradeIntent()
                sendPhoneStateChanged()
                return ["ok": true]
            }
            if type == "upgrade_authorize" {
                guard !admissionPaused else { throw UpgradeRefusal.busy }
                let request = try decode(UpgradeIntent.Authorization.self)
                let refusal = try store.authorize(request, now: now)
                resumeUpgradeIntent()
                if let refusal { return refuse(refusal.rawValue) }
                return ["ok": true]
            }
            guard let id else { throw UpgradeRefusal.token }
            if type == "upgrade_cancel" {
                let result = try store.cancel(now: now, generation: generation, id: id)
                resumeUpgradeIntent()
                return ["ok": true, "intent": UpgradeStatus.intent(result)]
            }
            guard type == "upgrade_request", fromApp || origin == "terminal" else { throw UpgradeRefusal.revoked }
            guard !admissionPaused else { throw UpgradeRefusal.busy }
            let token = object["token"] as? String
            let offer = object["offer_id"] as? String
            guard token != nil || object["token"] is NSNull || (!fromApp && object["token"] == nil),
                  offer != nil || object["offer_id"] is NSNull else { throw UpgradeRefusal.token }
            guard let result = try store.admit(now: now, generation: generation, id: id,
                    authority: fromApp ? .app : .terminal, token: token, offerID: offer,
                    bindCurrent: false) else { throw UpgradeRefusal.busy }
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

    func scheduleHostWait(_ expected: UpgradeIntent) {
        guard upgradeHostWait == nil else { return }
        upgradeHostWait = Task { @MainActor [weak self] in
            while let self, self.ownsUpgradeWork, !Task.isCancelled, !HostQuit.shared.accepted {
                let now = self.upgradeClock()
                let waiting = try? UpgradeIntentStore.live.transaction(now: now) { files, view in
                    guard var current = view.active, current.id == expected.id,
                          current.app?.state.terminal == false else { return false }
                    let prior = current.missingSince
                    let host = HostUpdates.shared.view(generation: current.generation)
                    if !host.managed { current.observeHost(false, now: now) }
                    if current.transactionID == nil, current.validity(for: .app, read: { $0.validity() }) == .revoked {
                        current.endApp(.revoked, "revoked", now: now)
                    }
                    if current.app?.state.terminal == true || prior != current.missingSince { try files.save(current) }
                    return current.app?.state.terminal == false
                }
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
    @discardableResult
    func accept(_ report: HostReport, now: Int) throws -> UpgradeIntent? {
        guard report.launch == .current else { throw HostReport.Failure.staleImage }
        // A negative heartbeat ends management even when persistence is
        // temporarily unavailable. Never let a stale generation replace it.
        if report.updater != "ok", hostUpdates.current.report?.generation == report.generation {
            hostUpdates.record(report, now: now)
        }
        return try transaction(now: now) { files, view in
            guard view.epoch.generation == report.generation else { throw UpgradeRefusal.stale }
            hostUpdates.record(report, now: now)
            var claimed: UpgradeIntent?
            if var current = view.active, current.app?.state.terminal == false {
                let prior = current.app
                current.apply(report, now: now)
                try files.save(current)
                if prior != current.app && current.app?.state == .claimed { claimed = current }
            }
            try UpdateNoticeService.receiveHostReport(report, now: now)
            return claimed
        }
    }

    func authorize(_ request: UpgradeIntent.Authorization, now: Int) throws -> UpgradeRefusal? {
        try transaction(now: now) { files, view in
            guard view.epoch.generation == request.generation else { throw UpgradeRefusal.stale }
            guard var record = view.find(request.id) else { throw UpgradeRefusal.unknown }
            _ = try files.confirm(record, id: request.id)
            if record.transactionID != nil {
                return record.authorizeApp(request, host: hostUpdates.view(generation: request.generation), now: now)
            }
            return try UpgradeAuthority.serialized(record.grants) {
                let result = record.authorizeApp(request, host: hostUpdates.view(generation: request.generation), now: now)
                if result == nil || result == .revoked {
                    try files.save(record)
                    _ = try files.confirm(record, id: request.id)
                }
                return result
            }
        }
    }
}
