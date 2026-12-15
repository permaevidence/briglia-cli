import Foundation
import BrigliaLink

extension UpgradeIntent {
    var ambientRestarts: [UpgradeAuthority] {
        guard cli?.state == .done else { return [] }
        return (terminalRestartPhones ?? []).filter { phone in !grants.contains { $0.authority == phone } }
    }
}

extension ConversationManager {
    func scheduleUpgradeResults(_ view: UpgradeIntentStore.Snapshot) {
        guard !upgradeWorkerClosing, !HostQuit.shared.accepted, view.records.contains(where: {
            let restart = $0.cli?.state == .done ? $0.recipients + $0.ambientRestarts.count : 0
            let settled = $0.deliveries?.filter { $0.state != .attempted }.count ?? 0
            return settled < restart + ($0.active ? 0 : $0.recipients)
        }) else { return }
        guard upgradeDelivery == nil else { upgradeDeliveryAgain = true; return }
        upgradeDeliveryAgain = false
        upgradeDelivery = Task { @MainActor [weak self] in
            guard let self else { return }
            var retry = false
            do {
                for record in view.records {
                    var deferred = Set<UpgradeAuthority>()
                    for phone in record.ambientRestarts {
                        if try await self.deliverUpgrade(record, event: "restart", to: phone) == false { retry = true }
                    }
                    let events = (record.cli?.state == .done ? ["restart"] : []) + (record.active ? [] : ["final"])
                    for event in events {
                        for grant in record.grants where grant.authority.receivesText {
                            // Keep restart before final for this destination,
                            // without holding up any of its siblings.
                            guard !deferred.contains(grant.authority) else { continue }
                            if try await self.deliverUpgrade(record, event: event, to: grant.authority) == false {
                                deferred.insert(grant.authority)
                                retry = true
                            }
                        }
                    }
                }
            } catch { retry = true }
            // A single sleeping owner coalesces new scheduling requests.
            // Resume from the store so a wipe or a completed sibling wins.
            if retry && !Task.isCancelled { await self.waitForUpgrade(2) }
            self.upgradeDelivery = nil
            if !Task.isCancelled && (retry || self.upgradeDeliveryAgain) { self.resumeUpgradeIntent() }
        }
    }

    // False means a proven non-write with no durable disposition yet.
    private func deliverUpgrade(_ expected: UpgradeIntent, event: String, to authority: UpgradeAuthority) async throws -> Bool {
        typealias Delivery = UpgradeIntent.Delivery
        func matches(_ item: Delivery) -> Bool { item.event == event && item.destination == authority }
        if let prior = expected.deliveries?.first(where: matches), prior.state != .attempted { return true }
        guard ownsUpgradeWork, !Task.isCancelled, !HostQuit.shared.accepted else { return true }
        let store = UpgradeIntentStore.live
        enum Admission { case retry, skip, send }
        let admitted = try store.transaction(now: upgradeClock()) { files, view -> Admission in
            guard var record = view.find(expected.id), record.generation == expected.generation,
                  !record.active || (event == "restart" && record.cli?.state == .done) else { return .skip }
            var entries = record.deliveries ?? []
            if let i = entries.firstIndex(where: matches) {
                guard entries[i].state == .attempted else { return .skip }
                entries[i].state = .uncertain
                record.deliveries = entries
                try files.save(record)
                return .skip
            }
            let validity = authority.validity()
            if case .phone = authority {
                if validity == .unknown { return .retry }
                if validity == .valid && phoneLink?.pairedPhones() == nil { return .retry }
            }
            _ = try files.confirm(record, id: record.id)
            let valid = validity == .valid
            entries.append(.init(destination: authority, event: event, state: valid ? .attempted : .undelivered))
            record.deliveries = entries
            try files.save(record)
            return valid ? .send : .skip
        }
        guard admitted == .send else { return admitted == .skip }
        let line: String
        if event == "restart", expected.ambientRestarts.contains(authority), let version = expected.selection.cli?.version {
            line = "✅ Update \(version) installed — Briglia restarted and is back online."
        } else {
            line = event == "restart" ? "Briglia’s engine is updated, back online." : expected.line
        }
        let result: Delivery.State?
        if case .phone = authority {
            result = sendPhoneUpgradeLine(line, to: authority, durableResult: true)
        } else {
            result = await sendUpgradeLine(line, to: authority)
        }
        try store.transaction(now: upgradeClock()) { files, view in
            guard var record = view.find(expected.id), record.generation == expected.generation,
                  let i = record.deliveries?.firstIndex(where: matches),
                  record.deliveries?[i].state == .attempted else { return }
            if let result { record.deliveries?[i].state = result }
            else { record.deliveries?.remove(at: i) }
            try files.save(record)
        }
        return result != nil
    }

    // Both transitions are synchronous on the main actor. No detached send
    // can race ahead of staging or fall behind the pre-exec phone drain.
    func sendPhoneCLIProgress(_ line: String, for expected: UpgradeIntent, barrierID: String? = nil) {
        guard ownsUpgradeWork, !HostQuit.shared.accepted, let service = phoneLink,
              let current = UpgradeIntentStore.live.read(now: upgradeClock()).value?.active,
              current.id == expected.id, current.generation == expected.generation, current.cliReady,
              current.barrierID == barrierID, current.decided == (barrierID != nil),
              barrierID != nil || (!Task.isCancelled && current.cli?.state == .checking) else { return }
        for grant in current.grants where grant.steps.contains(.cli) {
            guard case .phone = grant.authority, grant.authority.validity() == .valid else { continue }
            _ = service.postUpdate(line, to: grant.authority)
        }
    }

    /// Progress is ephemeral. Re-read the same per-step recipients after
    /// each suspension, including the pairing's latest UI capability.
    func sendUpgradeProgress(_ line: String, for expected: UpgradeIntent, step: UpgradeIntent.Kind) async {
        for grant in expected.grants where grant.steps.contains(step) && grant.authority.receivesText {
            guard ownsUpgradeWork, !Task.isCancelled, !HostQuit.shared.accepted,
                  let record = UpgradeIntentStore.live.read(now: upgradeClock()).value?.active,
                  record.id == expected.id, record.generation == expected.generation,
                  record.steps.first(where: { $0.kind == step }) == expected.steps.first(where: { $0.kind == step }) else { return }
            if grant.authority.validity() == .valid { _ = await sendUpgradeLine(line, to: grant.authority) }
        }
    }

    func sendUpgradeLine(_ line: String, to authority: UpgradeAuthority) async -> UpgradeIntent.Delivery.State {
        let result: UpgradeIntent.Delivery.State
        switch authority {
        case .terminal, .app: return .undelivered
        case .telegram(let bot, let chat):
            switch await telegramService.sendUpgradeNotice(line, bot: bot, chat: chat) {
            case .accepted: result = .delivered
            case .ambiguous: result = .uncertain
            default: result = .undelivered
            }
        case .phone:
            result = sendPhoneUpgradeLine(line, to: authority, durableResult: false) ?? .undelivered
        }
        return result
    }

    // nil only for a proven non-write. A crash with the attempt still
    // recorded continues to resolve to uncertain on the next pass.
    private func sendPhoneUpgradeLine(_ line: String, to authority: UpgradeAuthority,
                                      durableResult: Bool) -> UpgradeIntent.Delivery.State? {
        guard let service = phoneLink else { return nil }
        switch service.postUpdate(line, to: authority, durableResult: durableResult) {
        case .taken: return .delivered
        case .unknown: return .uncertain
        case .refused(.filesNotKnown), .refused(.storage): return nil
        case .refused: return .undelivered
        }
    }
}
