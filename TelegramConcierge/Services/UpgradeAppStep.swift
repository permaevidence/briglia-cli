import Foundation

extension UpgradeIntent {
    var cli: Step? { steps.first { $0.kind == .cli } }
    var app: Step? { steps.first { $0.kind == .app } }
    var orderedSteps: [Step] { (appFirst == true ? [app, cli] : [cli, app]).compactMap { $0 } }
    var cliReady: Bool {
        guard cli?.state.terminal == false else { return false }
        return appFirst != true || (app?.state == .done && authorizationImage != .current)
    }
    var appReady: Bool {
        app?.state.terminal == false && (appFirst == true || cli == nil || cli?.state == .done)
    }
    var waitingFor: String? {
        if app?.state == .claimed || app?.state == .authorized { return nil }
        if appReady || (appFirst == true && cli?.state == .waiting && !cliReady) { return "host" }
        return cli?.state == .waiting ? "free" : nil
    }
    var cancellable: Bool {
        (cli?.state.terminal == false && !decided) || (app?.state.terminal == false && transactionID == nil)
    }
    static let appCodes: Set<String> = ["cancelled_user", "cancelled_stop", "leaving", "revoked", "host_gone",
        "not_started", "rolled_back", "damaged", "superseded", "not_opened", "failed", "expired", "offline"]

    var aggregate: String? {
        guard !active else { return nil }
        if steps.isEmpty { return "up_to_date" }
        if steps.allSatisfy({ $0.state == .done }) { return "done" }
        if steps.contains(where: { $0.state == .done }) { return "partial" }
        if orderedSteps.first?.state == .revoked { return "revoked" }
        if steps.allSatisfy({ $0.state == .cancelled }) { return "cancelled" }
        return "failed"
    }

    mutating func settle(_ now: Int) {
        updated = now
        outcome = aggregate
    }

    mutating func plan(_ check: UpgradeObservation, now: Int, maximum: Int = HostContext.hostMaximum) {
        if selection.pending { return }
        if check.noBuild {
            if app == nil {
                steps = [Step(kind: .cli, state: .failed, outcome: "no_build")]
            }
        } else if let minimum = check.minimumHostAPI, minimum > maximum, cli != nil {
            if let offer, offer.host_api >= minimum, app?.state.terminal == false {
                appFirst = true
            } else {
                finish(.failed, code: "needs_newer_host", now: now)
            }
        }
        settle(now)
    }

    mutating func endApp(_ state: State, _ code: String, detail: String? = nil, now: Int) {
        guard let i = steps.firstIndex(where: { $0.kind == .app && !$0.state.terminal }) else { return }
        steps[i].state = state
        steps[i].outcome = code
        steps[i].detail = detail
        if appFirst == true, cli?.state.terminal == false {
            if state != .done { finish(.failed, code: "prerequisite_failed", now: now) }
            // The engine would start in another process than the one that took it. The new app looks at it afresh.
            else if automatic == true { notStarted(now) }
        }
        settle(now)
    }

    /// Nobody is left who allows the app's part. For one that nobody asked for that says nothing against its version,
    /// and whatever ends its permission for the app ends the engine's too, if that hasn't begun.
    mutating func revokeApp(_ now: Int) {
        guard automatic == true else { return endApp(.revoked, "revoked", now: now) }
        if !decided { notStarted(now) }
        endApp(.failed, "not_started", now: now)
    }

    mutating func cancel(_ code: String, detail: String? = nil, now: Int) {
        if cli?.state.terminal == false && !decided {
            steps[0].state = .cancelled
            steps[0].outcome = code
            steps[0].detail = detail
            retryAt = nil
            initialCheck = nil
        }
        if transactionID == nil { endApp(.cancelled, code, detail: detail, now: now) }
        settle(now)
    }

    /// The app's part of one that nobody asked for has its hour, whatever the Mac app reports meanwhile.
    mutating func endLateApp(_ now: Int) {
        if transactionID == nil, automaticOver(Self.automaticApp, now: now) { endApp(.failed, "not_started", now: now) }
    }

    // Persist the start of an absence so a replacement or a later adoption
    // can't restart the 24-hour timer. A late report cannot reopen a step.
    mutating func observeHost(_ managed: Bool, now: Int) {
        endLateApp(now)
        guard app?.state.terminal == false else { return }
        if let since = missingSince ?? lastHostAt, since <= now - 86_400 {
            abandoned = true
            endApp(.failed, "host_gone", now: now)
        } else if managed {
            lastHostAt = now
            missingSince = nil
        } else if missingSince == nil {
            missingSince = now
        }
    }

    func matchesAdoption(_ reported: String?) -> Bool {
        adoptionID == nil || adoptionID == reported
    }

    private mutating func releaseApp(at index: Int, now: Int) {
        guard steps[index].stepGen < Int.max - 1 else { return }
        claim = nil
        adoptionID = nil
        transactionID = nil
        authorizationImage = nil
        steps[index].stepGen += 1
        steps[index].state = .wanted
        updated = now
        guard automatic == true else { return }
        if startedFor == nil { endApp(.failed, "not_started", now: now) }
        // Its window ended again and again before the exchange. Nobody is there to see it.
        else if steps[index].stepGen > Self.automaticClaims { endApp(.failed, "not_opened", now: now) }
    }

    mutating func apply(_ report: HostReport, now: Int) {
        guard report.generation == generation else { return }
        if adoptionID == nil, app?.state == .claimed || app?.state == .authorized {
            adoptionID = report.adoption_id
        }
        let sameAdoption = matchesAdoption(report.adoption_id)
        // A replacement adoption can supply transaction evidence, but
        // cannot renew the absent owner's authorization or its wait.
        observeHost(report.updater == "ok" && (sameAdoption || transactionID == nil), now: now)
        // The dependent CLI step, if any, has already failed. Correct
        // only the abandoned app outcome, even on the first late report.
        if app?.outcome == "host_gone", let transactionID,
           let i = steps.firstIndex(where: { $0.kind == .app }),
           let receipt = report.steps.first(where: {
               $0.valid && $0.id == id && $0.step_gen == steps[i].stepGen && $0.txn == transactionID
                   && ($0.claim == nil || $0.claim == claim) && HostReport.Receipt.terminal.contains($0.state)
           }) {
            abandoned = true
            let code = receipt.outcome ?? receipt.state
            steps[i].state = receipt.state == "done" ? .done : (code == "superseded" ? .superseded : .failed)
            steps[i].outcome = code
            settle(now)
            return
        }
        guard let i = steps.firstIndex(where: { $0.kind == .app && !$0.state.terminal }) else { return }
        if !sameAdoption && transactionID == nil {
            releaseApp(at: i, now: now)
            // Retire the claim before applying the report-level cancellation.
            // None of this batch's receipts can name the new claim.
            if report.updater == "leaving" { endApp(.cancelled, "leaving", now: now) }
            return
        }
        for receipt in report.steps where receipt.id == id && receipt.step_gen == steps[i].stepGen && appReady {
            guard receipt.valid else { continue }
            switch receipt.state {
            case "claimed", "authorizing":
                guard transactionID == nil, report.updater == "ok",
                      claim == nil || receipt.claim == nil || receipt.claim == claim else { continue }
                adoptionID = report.adoption_id
                if let name = receipt.claim { claim = name }
                steps[i].state = .claimed
            case "released", "expired":
                // An authenticated expired receipt attests that the deadline
                // passed without exchange and no journal names this txn.
                guard sameAdoption, receipt.state != "expired" || transactionID != nil,
                      transactionID == receipt.txn,
                      receipt.claim == nil || receipt.claim == claim else { continue }
                releaseApp(at: i, now: now)
                continue
            case "done", "damaged", "rolled_back", "superseded", "not_opened", "failed":
                guard transactionID == receipt.txn, receipt.claim == nil || receipt.claim == claim,
                      transactionID != nil || HostReport.Receipt.preAuthorizationFailures.contains(receipt.state)
                else { continue }
                if receipt.state == "done" {
                    endApp(.done, "done", now: now)
                    // This is evidence of the original exchange only. Settle
                    // its interrupted dependency in the very same replacement.
                    if !sameAdoption, appFirst == true, cli?.state == .waiting {
                        abandoned = true
                        finish(.failed, code: "prerequisite_failed", now: now)
                    }
                } else {
                    let failure = receipt.outcome ?? receipt.state
                    endApp(failure == "superseded" ? .superseded : .failed, failure, now: now)
                }
                return
            default: continue
            }
            updated = now
        }
        guard transactionID == nil else { return }
        if report.updater == "leaving" { endApp(.cancelled, "leaving", now: now) }
        else if report.updater == "ok", report.app.offer != offer {
            endApp(.superseded, "superseded", now: now)
        }
    }

    struct Authorization: Decodable {
        let id: String
        let step_gen: Int
        let offer_id: String
        let claim: String
        let txn: String
        let generation: Int
    }

    mutating func authorizeApp(_ request: Authorization, host: HostUpdates.View, now: Int,
                               read: (UpgradeAuthority) -> UpgradeAuthority.Validity = { $0.validity() }) -> UpgradeRefusal? {
        guard request.generation == generation else { return .stale }
        guard request.id == id, request.step_gen == app?.stepGen, request.offer_id == selection.offerID,
              HostReport.identifier(request.claim), HostReport.identifier(request.txn),
              claim == nil || claim == request.claim else { return .superseded }
        guard abandoned != true, app?.outcome != "host_gone" else { return .superseded }
        // Check the reporting adoption even on an identical txn replay.
        // A negative heartbeat can identify it before management resumes.
        if let report = host.report, !matchesAdoption(report.adoption_id) { return .superseded }
        if let transactionID {
            guard transactionID == request.txn else { return .superseded }
            // Even a legacy reservation needs the first authenticated
            // heartbeat in this image. A negative heartbeat also identifies it.
            guard host.report != nil else { return .busy }
            return nil
        }
        guard app?.state.terminal == false else { return app?.state == .revoked ? .revoked : .superseded }
        endLateApp(now)
        guard app?.state.terminal == false else { return .superseded }
        guard host.managed, let report = host.report, appReady else { return .busy }
        guard offer == host.offer, !endForeign(report, now: now) else { return .superseded }
        for i in grants.indices where grants[i].steps.contains(.app) && read(grants[i].authority) == .revoked {
            grants[i].steps.removeAll { $0 == .app }
        }
        switch validity(for: .app, read: read) {
        case .unknown: return .busy
        case .revoked:
            revokeApp(now)
            return .revoked
        case .valid: break
        }
        // §3.3 row 123 permits first binding here for a wanted step.
        // A previously reported claim must already match (guard above).
        // Release retires the claim for this step generation.
        adoptionID = report.adoption_id
        claim = request.claim
        transactionID = request.txn
        authorizationImage = .current
        steps[steps.count - 1].state = .authorized
        updated = now
        return nil
    }
}
