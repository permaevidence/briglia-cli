import BrigliaLink
import Foundation

/// Shared projection. No authority, delivery address, file or digest is
/// included in the public intent. Status never schedules a check.
struct UpgradeStatus {
    let now: Int
    let snapshot: UpgradeIntentStore.Snapshot?
    private let snapshotBusy: Bool
    let observation: UpgradeObservation
    let isDefault: Bool
    let available: Bool
    let management: HostUpdates.View
    private let othersBusy: Bool

    /// What the Mac and the phone show now.
    @MainActor init(_ manager: ConversationManager) {
        self.init(now: manager.upgradeClock(), blocked: manager.isRestoringMind, othersBusy: !manager.upgradeWaitingFor.isEmpty)
    }

    /// `othersBusy`: a ready update still waits until the other assistants have finished.
    init(now: Int, blocked: Bool, othersBusy: Bool = false, store: UpgradeIntentStore = .live) {
        self.now = now
        self.othersBusy = othersBusy
        let read = store.read(now: now)
        if case .busy = read { snapshotBusy = true } else { snapshotBusy = false }
        let view = read.value
        snapshot = view
        management = view.map { store.hostUpdates.view(generation: $0.epoch.generation) } ?? store.hostUpdates.current
        observation = UpgradeObservation.current(view, now: now)
        isDefault = AssistantProfile.isDefault
        available = AssistantProfile.isDefault && !blocked && view != nil
    }

    static func intent(_ record: UpgradeIntent, compact: Bool = false, othersBusy: Bool = false) -> [String: Any] {
        let waiting = othersBusy && record.cli?.state == .accepted ? "free" : record.waitingFor
        let steps: [[String: Any]] = record.orderedSteps.map { step in
            ["kind": step.kind.rawValue, "state": step.state.rawValue,
             "outcome": step.publicOutcome.map { $0 as Any } ?? NSNull(), "step_gen": step.stepGen]
        }
        var out: [String: Any] = [
            "id": record.id, "steps": steps, "outcome": record.outcome.map { $0 as Any } ?? NSNull(),
            "waiting_for": waiting.map { $0 as Any } ?? NSNull()
        ]
        if !compact || !record.active { out["origin"] = record.ordinaryOrigin?.rawValue ?? record.grants.first?.authority.origin }
        if !compact {
            out["aliases"] = record.aliases
            out["created"] = record.created
            out["updated"] = record.updated
            out["recipients"] = record.recipients
            if record.automatic == true { out["automatic"] = true }
        }
        return out
    }

    private func cli(compact: Bool) -> [String: Any] {
        var result: [String: Any] = [
            "latest": NSNull(), "check": observation.check,
            "checked_at": observation.checkedAt > 0 ? observation.checkedAt as Any : NSNull()
        ]
        if let latest = observation.latest {
            var fields: [String: Any] = ["version": latest.version, "security": observation.security]
            if !compact {
                fields["sequence"] = latest.sequence
                fields["published"] = observation.published
                fields["automatic_at"] = observation.automaticFrom
            }
            result["latest"] = fields
        }
        if compact { result["version"] = adaCLIVersion } else { result["eligible"] = observation.installable }
        return result
    }

    private var common: [String: Any] {
        var result: [String: Any] = ["schema": 1, "token": NSNull(), "generation": NSNull(), "upgrade_token": NSNull()]
        if let epoch = snapshot?.epoch {
            result["generation"] = epoch.generation
            result["token"] = management.selection(observation).token
            if available, now > (epoch.expiredThrough ?? -1) { result["upgrade_token"] = epoch.issue(now: now) }
        }
        return result
    }

    var host: [String: Any] {
        var out = common
        if snapshotBusy { out["snapshot_busy"] = true }
        let setting = UpdateNoticeStore.readSetting(.live)
        out["managed"] = management.managed
        out["automatic_requests"] = 1
        out["check_enabled"] = setting == .unreadable ? HostStoredState.notKnown as Any : setting.enabled
        out["executable"] = UpgradeService.executableURL.path
        out["cli"] = cli(compact: false)
        out["active"] = snapshot?.active.map { Self.intent($0, compact: false, othersBusy: othersBusy) as Any } ?? NSNull()
        out["app_step_wanted"] = NSNull()
        if available, let record = snapshot?.active, record.appReady, let app = record.app,
           app.state == .wanted, let offer = management.offer, offer == record.offer,
           !record.automaticOver(UpgradeIntent.automaticApp, now: now),
           record.validity(for: .app, read: { $0.validity() }) == .valid {
            out["app_step_wanted"] = ["id": record.id, "step_gen": app.stepGen, "offer_id": offer.offer_id] as [String: Any]
        }
        out["notices"] = management.managed ? UpdateNoticeService.hostNotices(now: now) : [[String: Any]]()
        out["host_report_at"] = management.at.map { $0 as Any } ?? NSNull()
        return out
    }

    var phone: LinkJSON? {
        guard adaCLIVersion.count <= 32, (observation.latest?.version.count ?? 0) <= 32 else { return nil }
        var out = common
        out["assistant"] = isDefault ? "default" : "other"
        out["cli"] = cli(compact: true)
        let app = management.report?.app
        out["app"] = ["kind": management.kind, "version": app.map { $0.version as Any } ?? NSNull(),
                      "offer": management.offer.map { ["version": $0.version] as Any } ?? NSNull(),
                      "check": app?.check ?? "none", "checked_at": app?.checked_at.map { $0 as Any } ?? NSNull()] as [String: Any]
        let active = snapshot?.active
        out["active"] = active.map { Self.intent($0, compact: true, othersBusy: othersBusy) as Any } ?? NSNull()
        // One that started by itself and ended before it began anything is no news.
        if active == nil, let last = snapshot?.records.filter({ $0.automatic != true || $0.began })
            .max(by: { $0.updated < $1.updated }),
           last.updated > now - 7 * 86400 {
            out["settled"] = Self.intent(last, compact: true)
        }
        out["can_update"] = out["upgrade_token"] is String && active == nil && (management.offer != nil || (observation.selection.cli != nil && observation.installable))
        out["can_cancel"] = available && active?.cancellable == true
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return nil }
        return try? LinkJSON.parse(bytes: Array(data), maximumBytes: 768)
    }
}
