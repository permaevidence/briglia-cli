import Foundation

extension UpgradeIntent {
    var line: String {
        if pending {
            if let target = displayed?.cli { return "Checking for an update… Only engine \(target.version) is selected. (\(id))" }
            return "Checking for an update… I’ll update the engine to what this check finds. (\(id))"
        }
        if active { return "Engine update \(id) is waiting. Will finish when \(AssistantName.current()) is free. /upgrade cancel \(id)" }
        let result = steps.first?.outcome ?? outcome ?? "unknown"
        if result == "superseded" { return "Briglia’s update changed. Look again. (\(id), superseded)" }
        return "Engine update \(id) — \(result)"
    }
}

extension ConversationManager {
    var activeUpgradeLine: String? {
        UpgradeIntentStore.live.read(now: upgradeClock()).value?.active?.line
    }

    /// The sole fall-through is a bare, ordinary upgrade. Keep the existing
    /// coordinator's status/cancel commands when it owns the update.
    func routeUpgrade(_ argument: String) async -> Bool {
        guard !isRestoringMind else {
            try? await sendText(Self.memoryReplacementRefusal)
            return true
        }
        let arg = argument.lowercased()
        let parts = arg.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let id = parts.count == 2 && UpgradeGeneration.hex(parts[1]) ? parts[1] : nil
        let phone = Self.commandCapture?.upgradePhone != nil
        let all = phone && parts.count == 2 && parts[0] == "all" && UpgradeGeneration.hex(parts[1], length: 16)
        let get = parts.first == "get" && id != nil
        let cancel = arg == "cancel" || (parts.first == "cancel" && id != nil)
        guard arg.isEmpty || arg == "status" || arg == "check" || get || cancel || all else {
            try? await sendText("Usage: /upgrade [check | status | get <id> | cancel [<id>]]")
            return true
        }
        if !AssistantProfile.isDefault {
            if arg == "status" || get {
                let read = UpgradeIntentStore.live.read(now: upgradeClock())
                if case .busy = read {
                    try? await sendText("The update store is busy. Please retry shortly.")
                    return true
                }
                let snapshot = read.value
                if let id { try? await sendText(snapshot?.find(id)?.line ?? "unknown") }
                else { try? await sendText(snapshot?.active?.line ?? "No update is in progress.") }
            } else {
                try? await sendText("Updates are installed for the whole computer from your default assistant — send /upgrade there.")
            }
            return true
        }
        let store = UpgradeIntentStore.live
        let now = upgradeClock()
        do {
            var stored = store.read(now: now)
            if case .absent = stored, !get && arg != "status" {
                stored = .value(try store.startup(now: now))
            }
            let view = stored.value
            if arg == "check" {
                let check = try await checkUpgradeNow(generation: view?.epoch.generation)
                try? await sendText(check.message)
                return true
            }
            if case .busy = stored { throw UpgradeRefusal.busy }
            if upgradeCoordinatorTask != nil, view?.active == nil,
               arg == "cancel" || arg == "status" || (arg.isEmpty && !phone) {
                return await handleUpgradeSubcommand(arg)
            }
            guard let view else { throw UpgradeRefusal.unreadable }
            if get, let id {
                try? await sendText(view.find(id)?.line ?? "unknown")
                return true
            }
            if arg == "status" {
                try? await sendText(view.active?.line ?? "No update is in progress.")
                return true
            }
            let generation = view.epoch.generation
            if cancel {
                guard id != nil || view.active != nil else { return await handleUpgradeSubcommand(arg) }
                let record = try store.cancel(now: now, generation: generation, id: id)
                if view.active?.id == record.id { cancelPendingCheck() }
                try? await sendText(record.line)
                return true
            }
            guard phone || view.active != nil else { return false }
            let authority = try upgradeAuthority()
            let requestID: String
            if all {
                guard let issued = Self.commandCapture?.upgradePhone?.requestID else { throw UpgradeRefusal.token }
                requestID = issued
            } else {
                requestID = view.epoch.issue(now: now)
            }
            guard let admission = try store.admit(now: now, generation: generation, id: requestID,
                                                  authority: authority, token: all ? parts[1] : nil, joinOnly: !phone) else {
                throw UpgradeRefusal.busy
            }
            let exclusions = admission.excluded.map { "\($0.rawValue)_step: not_included" }
            let prefix = admission.joined ? "Joined the waiting update. " : ""
            try? await sendText(([prefix + admission.intent.line] + exclusions).joined(separator: "\n"))
            resumeUpgradeIntent()
            return true
        } catch let uncertain as UpgradeIntentStore.Uncertain {
            if let id = uncertain.operationID {
                try? await sendText("Update request \(id) is uncertain. Check /upgrade get \(id).")
            } else {
                try? await sendText("Briglia couldn't confirm the update store was saved. Check /upgrade status.")
            }
            resumeUpgradeIntent()
            return true
        } catch UpgradeRefusal.busy {
            try? await sendText("The update store is busy. Please retry shortly.")
            return true
        } catch {
            let code = (error as? UpgradeRefusal) ?? .unreadable
            try? await sendText(code == .superseded ? "Briglia’s update changed. Look again. (superseded)" : "Update request refused (\(code.rawValue)).")
            return true
        }
    }

    func cancelPendingCheck() {
        pendingUpgradeCheck?.cancel()
        pendingUpgradeCheck = nil
    }

    enum UpdateStop {
        case none, cancelled, uncertain
        var warning: String? {
            self == .uncertain ? "Briglia couldn't confirm the update was cancelled; check /upgrade status." : nil
        }
    }

    func stopWaitingIntent() -> UpdateStop {
        guard AssistantProfile.isDefault else { return .none }
        guard !isRestoringMind else { return .uncertain }
        let now = upgradeClock()
        let store = UpgradeIntentStore.live
        switch store.read(now: now) {
        case .absent: return .none
        case .busy, .notKnown: return .uncertain
        case .value(let view):
            guard let active = view.active else { return .none }
            do {
                let record = try store.cancel(now: now, generation: active.generation, id: active.id, stopped: true)
                guard record.outcome == "cancelled" else { return .uncertain }
                cancelPendingCheck()
                return .cancelled
            } catch { return .uncertain }
        }
    }
}
