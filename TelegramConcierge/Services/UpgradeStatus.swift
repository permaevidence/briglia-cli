import BrigliaLink
import Foundation

/// Shared projection. No authority, delivery address, file or digest is
/// included in the public intent. Status never schedules a check.
struct UpgradeStatus {
    let now: Int
    let snapshot: UpgradeIntentStore.Snapshot?
    let observation: UpgradeObservation
    let isDefault: Bool
    let available: Bool

    init(now: Int, blocked: Bool) {
        self.now = now
        let view = UpgradeIntentStore.live.read(now: now).value
        snapshot = view
        observation = UpgradeObservation.current(view, now: now)
        isDefault = AssistantProfile.isDefault
        available = AssistantProfile.isDefault && !blocked && view != nil
    }

    private func intent(_ record: UpgradeIntent, compact: Bool) -> [String: Any] {
        let steps: [[String: Any]] = record.steps.map { step in
            ["kind": step.kind.rawValue, "state": step.state.rawValue,
             "outcome": step.outcome.map { $0 as Any } ?? NSNull(), "step_gen": step.stepGen]
        }
        var out: [String: Any] = [
            "id": record.id, "steps": steps, "outcome": record.outcome.map { $0 as Any } ?? NSNull(),
            "waiting_for": record.steps.first?.state == .waiting ? "free" as Any : NSNull()
        ]
        if !compact {
            out["aliases"] = record.aliases
            out["origin"] = record.grants.first?.authority.origin
            out["created"] = record.created
            out["updated"] = record.updated
            out["recipients"] = record.recipients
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
            if !compact { fields["sequence"] = latest.sequence }
            result["latest"] = fields
        }
        if compact { result["version"] = adaCLIVersion } else { result["eligible"] = observation.eligible }
        return result
    }

    private var common: [String: Any] {
        var result: [String: Any] = ["schema": 1, "token": NSNull(), "generation": NSNull(), "upgrade_token": NSNull()]
        if let epoch = snapshot?.epoch {
            result["generation"] = epoch.generation
            result["token"] = observation.selection.token
            if available, now > (epoch.expiredThrough ?? -1) { result["upgrade_token"] = epoch.issue(now: now) }
        }
        return result
    }

    var host: [String: Any] {
        var out = common
        let setting = UpdateNoticeStore.readSetting(.live)
        out["managed"] = false
        out["check_enabled"] = setting == .unreadable ? HostStoredState.notKnown as Any : setting.enabled
        out["executable"] = UpgradeService.executableURL.path
        out["cli"] = cli(compact: false)
        out["active"] = snapshot?.active.map { intent($0, compact: false) as Any } ?? NSNull()
        out["app_step_wanted"] = NSNull()
        out["notices"] = [[String: Any]]()
        out["host_report_at"] = NSNull()
        return out
    }

    var phone: LinkJSON? {
        guard adaCLIVersion.count <= 32, (observation.latest?.version.count ?? 0) <= 32 else { return nil }
        var out = common
        out["assistant"] = isDefault ? "default" : "other"
        out["cli"] = cli(compact: true)
        out["app"] = ["kind": "none", "version": NSNull(), "offer": NSNull(),
                      "check": "none", "checked_at": NSNull()] as [String: Any]
        let active = snapshot?.active
        out["active"] = active.map { intent($0, compact: true) as Any } ?? NSNull()
        if active == nil, let last = snapshot?.records.max(by: { $0.updated < $1.updated }),
           last.updated > now - 7 * 86400 {
            out["settled"] = intent(last, compact: true)
        }
        out["can_update"] = out["upgrade_token"] is String && active == nil && observation.selection.cli != nil
        out["can_cancel"] = available && active != nil && active?.decided == false
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return nil }
        return try? LinkJSON.parse(bytes: Array(data), maximumBytes: 768)
    }
}
