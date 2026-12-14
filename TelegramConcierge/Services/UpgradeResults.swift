import Foundation
import BrigliaLink

extension ConversationManager {
    func scheduleUpgradeResults(_ view: UpgradeIntentStore.Snapshot) {
        guard !HostQuit.shared.accepted, view.records.contains(where: {
            let needed = $0.recipients * ($0.cli?.state == .done ? 2 : 1)
            let settled = $0.deliveries?.filter { $0.state != .attempted }.count ?? 0
            return settled < ($0.active ? ($0.cli?.state == .done ? $0.recipients : 0) : needed)
        }) else { return }
        guard upgradeDelivery == nil else { upgradeDeliveryAgain = true; return }
        upgradeDeliveryAgain = false
        upgradeDelivery = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for record in view.records {
                    let events = (record.cli?.state == .done ? ["restart"] : []) + (record.active ? [] : ["final"])
                    for event in events {
                        for grant in record.grants where grant.authority.receivesText {
                            try await self.deliverUpgrade(record, event: event, to: grant.authority)
                        }
                    }
                }
            } catch {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if self.ownsUpgradeWork && !Task.isCancelled {
                    self.upgradeDelivery = nil
                    self.resumeUpgradeIntent()
                    return
                }
            }
            self.upgradeDelivery = nil
            if self.upgradeDeliveryAgain { self.resumeUpgradeIntent() }
        }
    }

    private func deliverUpgrade(_ expected: UpgradeIntent, event: String, to authority: UpgradeAuthority) async throws {
        typealias Delivery = UpgradeIntent.Delivery
        func matches(_ item: Delivery) -> Bool { item.event == event && item.destination == authority }
        if let prior = expected.deliveries?.first(where: matches), prior.state != .attempted { return }
        guard ownsUpgradeWork, !Task.isCancelled, !HostQuit.shared.accepted else { return }
        let store = UpgradeIntentStore.live
        let admitted = try store.transaction(now: upgradeClock()) { files, view -> Bool in
            guard var record = view.find(expected.id), record.generation == expected.generation, !record.active || (event == "restart" && record.cli?.state == .done) else { return false }
            var entries = record.deliveries ?? []
            if let i = entries.firstIndex(where: matches) {
                guard entries[i].state == .attempted else { return false }
                entries[i].state = .uncertain
                record.deliveries = entries
                try files.save(record)
                return false
            }
            _ = try files.confirm(record, id: record.id)
            let valid = authority.validity() == .valid
            entries.append(.init(destination: authority, event: event, state: valid ? .attempted : .undelivered))
            record.deliveries = entries
            try files.save(record)
            return valid
        }
        guard admitted else { return }
        let line = event == "restart" ? "Briglia’s engine is updated, back online." : expected.line
        let result = await sendUpgradeLine(line, to: authority)
        try store.transaction(now: upgradeClock()) { files, view in
            guard var record = view.find(expected.id), record.generation == expected.generation,
                  let i = record.deliveries?.firstIndex(where: matches) else { return }
            record.deliveries?[i].state = result
            try files.save(record)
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
            if let service = phoneLink, let device = service.updateRecipient(authority) {
                switch service.post(line, only: device.key, keepUndetermined: false, supervised: false) {
                case .taken: result = .delivered
                case .unknown: result = .uncertain
                case .refused: result = .undelivered
                }
            } else { result = .undelivered }
        }
        return result
    }
}
