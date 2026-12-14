import Foundation
import BrigliaLink

extension ConversationManager {
    func scheduleUpgradeResults(_ view: UpgradeIntentStore.Snapshot) {
        guard !HostQuit.shared.accepted, view.records.contains(where: {
            let needed = $0.recipients * ($0.outcome == "done" ? 2 : 1)
            let settled = $0.deliveries?.filter { $0.state != .attempted }.count ?? 0
            return !$0.active && settled < needed
        }) else { return }
        guard upgradeDelivery == nil else { upgradeDeliveryAgain = true; return }
        upgradeDeliveryAgain = false
        upgradeDelivery = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for record in view.records where !record.active {
                    let events = record.outcome == "done" ? ["restart", "final"] : ["final"]
                    for event in events {
                        for grant in record.grants where grant.authority != .terminal {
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
            guard var record = view.find(expected.id), record.generation == expected.generation, !record.active else { return false }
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
        let result: Delivery.State
        switch authority {
        case .terminal: return
        case .telegram(let bot, let chat):
            switch await telegramService.sendUpgradeNotice(line, bot: bot, chat: chat) {
            case .accepted: result = .delivered
            case .ambiguous: result = .uncertain
            default: result = .undelivered
            }
        case .phone(let key, _, let generation, let identity, let wipe):
            if let service = phoneLink, service.assistantPublicKeyHex == identity,
               service.snapshot().wipeGeneration == wipe,
               let device = service.pairedPhones()?.first(where: { $0.key.hex == key && $0.pairingGeneration == generation }),
               authority == .phone(device, link: identity, epoch: PhoneLinkEpoch.read(), wipe: wipe) {
                switch service.post(line, only: device.key, keepUndetermined: false, supervised: false) {
                case .taken: result = .delivered
                case .unknown: result = .uncertain
                case .refused: result = .undelivered
                }
            } else { result = .undelivered }
        }
        try store.transaction(now: upgradeClock()) { files, view in
            guard var record = view.find(expected.id), record.generation == expected.generation,
                  let i = record.deliveries?.firstIndex(where: matches) else { return }
            record.deliveries?[i].state = result
            try files.save(record)
        }
    }
}
