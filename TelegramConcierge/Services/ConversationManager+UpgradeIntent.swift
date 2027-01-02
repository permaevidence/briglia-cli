import Foundation

extension UpgradeIntent {
    /// An update waits for every assistant on the computer.
    private var whenFree: String {
        "Will finish when \(CoordinationMode.multi ? "every assistant" : AssistantName.current()) is free."
    }

    var line: String {
        if app != nil {
            if pending {
                let cancel = cancellable ? "\n/upgrade cancel \(id)" : ""
                if displayed != nil { return "Checking the selected Briglia update… (\(id))" + cancel }
                return "Checking for an engine update… I’ll use what this check finds and the selected Mac app. (\(id))" + cancel
            }
            let parts = orderedSteps.map { step in
                let name = step.kind == .cli ? "Engine" : "Briglia for Mac"
                return "\(name) — \(step.publicOutcome ?? step.state.rawValue)"
            }
            var guidance: [String] = []
            if waitingFor == "free" { guidance.append(whenFree) }
            if waitingFor == "host" { guidance.append("Waiting for Briglia for Mac on the computer.") }
            if cancellable { guidance.append("/upgrade cancel \(id)") }
            if steps.contains(where: { $0.state == .superseded }) { guidance.append("Briglia’s update changed. Look again.") }
            if cli?.publicOutcome == "unknown_outcome" || cli?.publicOutcome == "stuck_recovery" {
                guidance.append("Run briglia upgrade --recover or reinstall with the installer.")
            }
            if app?.outcome == "damaged" { guidance.append("Reinstall Briglia for Mac.") }
            return "Briglia update \(id) — \(outcome ?? "in progress")\n" + (parts + guidance).joined(separator: "\n")
        }
        if pending {
            if let target = displayed?.cli { return "Checking for an update… Only engine \(target.version) is selected. (\(id))" }
            return "Checking for an update… I’ll update the engine to what this check finds. (\(id))"
        }
        if active && decided { return "Engine update \(id) — installation has started." }
        if active, let state = steps.first?.state, state != .waiting {
            return "Updating Briglia… \(state.rawValue) (\(id))"
        }
        if active { return "Engine update \(id) is waiting. \(whenFree) /upgrade cancel \(id)" }
        let result = steps.first?.publicOutcome ?? outcome ?? "unknown"
        if result == "unknown_outcome" || result == "stuck_recovery" {
            return "Engine update \(id) — \(result). Run briglia upgrade --recover or reinstall with the installer."
        }
        if result == "superseded" { return "Briglia’s update changed. Look again. (\(id), superseded)" }
        return "Engine update \(id) — \(result)"
    }
}

extension UpgradeIntentStore.Admission {
    var line: String {
        let exclusions = excluded.map { "\($0.rawValue)_step: not_included" }
        let prefix = !joined || !intent.active ? "" : nothing ? "Another update is already running. " : "Joined the waiting update. "
        return ([prefix + intent.line] + exclusions).joined(separator: "\n")
    }
}

extension ConversationManager {
    var activeUpgradeLine: String? {
        UpgradeIntentStore.live.read(now: upgradeClock()).value?.active?.line
    }

    /// The sole fall-through is a bare, ordinary upgrade.
    func routeUpgrade(_ argument: String) async -> Bool {
        guard !isRestoringMind else {
            Self.phoneUpgradeCode("busy")
            try? await sendText(Self.memoryReplacementRefusal)
            return true
        }
        Self.phoneUpgradeCode("done")
        let arg = argument.lowercased()
        let parts = arg.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let id = parts.count == 2 && UpgradeGeneration.hex(parts[1]) ? parts[1] : nil
        let phone = Self.commandCapture?.upgradePhone != nil
        let all = phone && parts.count == 2 && parts[0] == "all" && UpgradeGeneration.hex(parts[1], length: 16)
        let get = parts.first == "get" && id != nil
        if upgradeWorkerClosing && !get && arg != "status" {
            Self.phoneUpgradeCode("busy")
            try? await sendText(HostQuit.closingText)
            return true
        }
        let cancel = arg == "cancel" || (parts.first == "cancel" && id != nil)
        guard arg.isEmpty || arg == "status" || arg == "check" || get || cancel || all else {
            try? await sendText("Usage: /upgrade [check | status | get <id> | cancel [<id>]]\n" + UpgradeBarrier.repairMessage)
            return true
        }
        if !AssistantProfile.isDefault && arg != "status" && !get {
            Self.phoneUpgradeCode("revoked")
            try? await sendText("Updates are installed for the whole computer from your default assistant — send /upgrade there.")
            return true
        }
        if arg == "cancel" {
            let reply = cancelUpdates(stopped: false)
            try? await sendText(reply ?? "No update is in progress.")
            return true
        }
        let phoneAdmission = phone && (arg.isEmpty || all)
        func reply(_ line: String) async {
            let prefix = phoneAdmission && ordinaryUpgradeRunning ? "An update is already running.\n" : ""
            try? await sendText(prefix + line)
        }
        let store = UpgradeIntentStore.live
        let now = upgradeClock()
        do {
            if get, let id {
                let admission = try store.lookup(now: now, id: id)
                try? await sendText(admission?.line ?? "unknown")
                return true
            }
            if arg == "check" {
                let message = try await checkUpgradeNow()
                try? await sendText(message)
                return true
            }
            var stored = store.read(now: now)
            if arg == "status", let progress = coordinatedUpgradeLine {
                let intent: String?
                switch stored {
                case .value(let view): intent = view.active?.line
                case .absent: intent = nil
                case .busy, .notKnown: intent = "Briglia couldn't check for a waiting update. Please retry shortly."
                }
                try? await sendText([progress, intent].compactMap { $0 }.joined(separator: "\n"))
                return true
            }
            if case .absent = stored, arg != "status" {
                stored = .value(try store.startup(now: now))
            }
            if case .busy = stored { throw UpgradeRefusal.busy }
            let view = stored.value
            if !AssistantProfile.isDefault {
                try? await sendText(view?.active?.line ?? "No update is in progress.")
                return true
            }
            if arg.isEmpty, !phone, view?.active == nil, let progress = coordinatedUpgradeLine {
                try? await sendText(progress)
                return true
            }
            guard let view else { throw UpgradeRefusal.unreadable }
            if arg == "status" {
                try? await sendText(view.active?.line ?? "No update is in progress.")
                return true
            }
            let generation = view.epoch.generation
            if cancel, let id {
                let record = try store.cancel(now: now, generation: generation, id: id)
                if view.active?.id == record.id && !record.active { cancelPendingCheck(); resumeUpgradeIntent() }
                try? await sendText(record.line)
                return true
            }
            let managed = HostUpdates.shared.view(generation: generation).managed
            guard phone || managed || view.active != nil else { return false }
            let authority = try upgradeAuthority()
            let requestID: String
            if all {
                guard let issued = Self.commandCapture?.upgradePhone?.requestID else { throw UpgradeRefusal.token }
                requestID = issued
            } else {
                requestID = view.epoch.issue(now: now)
            }
            let admission = try admitCommandUpgrade(store: store, now: now, generation: generation, id: requestID,
                                                    authority: authority, token: all ? parts[1] : nil, managed: managed)
            resumeUpgradeIntent()
            if !admission.excluded.isEmpty { Self.phoneUpgradeCode("not_included") }
            await reply(admission.line)
            return true
        } catch let uncertain as UpgradeIntentStore.Uncertain {
            Self.phoneUpgradeCode("uncertain")
            if !get { resumeUpgradeIntent() }
            let recovery = phone ? "Look at Status › Update in a moment."
                : uncertain.operationID.map { "Check /upgrade get \($0)." } ?? "Check /upgrade status."
            if let visible = uncertain.visible {
                await reply("Update request saved, but not yet confirmed on disk; ask again shortly. \(recovery)\n\(visible.line)")
            } else if let id = uncertain.operationID {
                await reply("Update request \(id) is uncertain. \(recovery)")
            } else {
                await reply("Briglia couldn't confirm the update store was saved. \(recovery)")
            }
            return true
        } catch UpgradeRefusal.busy {
            Self.phoneUpgradeCode("busy")
            await reply("The update store is busy. Please retry shortly.")
            return true
        } catch {
            let code = (error as? UpgradeRefusal) ?? .unreadable
            Self.phoneUpgradeCode(code.rawValue)
            await reply(code == .superseded ? "Briglia’s update changed. Look again. (superseded)" : "Update request refused (\(code.rawValue)).")
            return true
        }
    }

    func admitCommandUpgrade(store: UpgradeIntentStore, now: Int, generation: Int, id: String,
                             authority: UpgradeAuthority, token: String?, managed: Bool) throws -> UpgradeIntentStore.Admission {
        // A bare terminal upgrade announced its successful restart on the
        // latest channel. Managed execution suppresses the ordinary marker,
        // so bind the old phones for that one event only.
        let latestPhone = lastUserChannelAddress?.kind == .phone && phoneReach == .notKnown
        let restartPhones = authority == .terminal && managed &&
            (latestPhone || restartNoticeAddress(carried: nil)?.kind == .phone)
            ? phoneLink?.terminalRestartAudience() : nil
        guard let admission = try store.admit(now: now, generation: generation, id: id,
                authority: authority, token: token, joinOnly: authority.origin != "phone" && !managed,
                terminalRestartPhones: restartPhones) else { throw UpgradeRefusal.busy }
        return admission
    }

    func cancelPendingCheck() {
        pendingUpgradeCheck?.cancel()
        pendingUpgradeCheck = nil
        pendingUpgradeCheckID = nil
    }

    /// Unqualified cancellation only. Signal the coordinator before any store
    /// access and collect both outcomes without suspending the stop cutoff.
    func cancelUpdates(stopped: Bool) -> String? {
        let running = cancelCoordinatedUpgrade()
        guard AssistantProfile.isDefault else { return running }
        func combined(_ line: String) -> String {
            [running, line].compactMap { $0 }.joined(separator: "\n")
        }
        let warning = running == nil ? "Briglia couldn't confirm the update was cancelled; check /upgrade status."
            : "Briglia couldn't confirm the waiting update request was cancelled. Check /upgrade status."
        guard !isRestoringMind else { return combined(warning) }
        let now = upgradeClock()
        let store = UpgradeIntentStore.live
        switch store.read(now: now) {
        case .absent: return running
        case .busy, .notKnown: return combined(warning)
        case .value(let view):
            guard let active = view.active else { return running }
            do {
                let record = try store.cancel(now: now, generation: active.generation, id: active.id, stopped: stopped)
                if !record.active { cancelPendingCheck(); resumeUpgradeIntent() }
                return combined(stopped && record.outcome == "cancelled" ? "The waiting engine update was cancelled." : record.line)
            } catch is UpgradeIntentStore.Uncertain {
                resumeUpgradeIntent()
                return combined("\(warning) (\(active.id))")
            } catch { return combined(warning) }
        }
    }
}
