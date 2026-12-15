import ArgumentParser
import BrigliaLink
import Foundation

extension PhoneManagerLab {
    private enum Recovery: CaseIterable {
        case pairing, switchFile, sibling, rePair, phoneWipe, intentWipe, offOn, capability
        case managedTerminal, managedRePair, managedCapability, managedSwitchFile, unwritten, ambiguous

        var terminal: Bool { self == .managedTerminal || self == .managedRePair || self == .managedCapability || self == .managedSwitchFile }
        var switchHidden: Bool { self == .switchFile || self == .managedSwitchFile }
    }

    func updateResultRecovery() async throws {
        let muted = ConversationManager.phoneSecurityNoticesMutedForTesting
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer { ConversationManager.phoneSecurityNoticesMutedForTesting = muted }
        for path in Recovery.allCases { try await updateResultRecovery(path) }
    }

    private func updateResultRecovery(_ path: Recovery) async throws {
        let m = await fresh()
        let time = UpgradeIntentSelftest.Clock()
        let store = UpgradeIntentStore.live
        guard store.root.path.contains(PhoneChannelSelftest.rootPrefix),
              case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
        time.prepare(m)
        let epoch = try store.startup(now: time.now).epoch
        let owner = try InstanceLease.acquire(label: "update-result-recovery").get()
        let gate = LifeGate()
        defer {
            m.upgradeOwner = nil
            m.upgradeDelivery?.cancel()
            gate.release()
            owner.release()
            HostContext.setForTesting(nil)
            ConversationManager.upgradeFetchForTesting = nil
            _ = store.wipe(isDefault: true) { .done(note: nil) }
        }
        guard let old = await pair(m, deviceName: "Original"), let link = m.phoneLink,
              let device = link.pairedPhones()?.first, let identity = link.assistantPublicKeyHex else { throw ExitCode(1) }
        m.noteUserActivity(on: appChat)
        let authority = UpgradeAuthority.phone(device, link: identity, epoch: PhoneLinkEpoch.read(), wipe: link.snapshot().wipeGeneration)
        let id = epoch.issue(now: time.now)
        let restart = "Briglia’s engine is updated, back online."
        let back = "✅ Update 9.9.21 installed — Briglia restarted and is back online."
        var intent = UpgradeIntent(id: id, generation: epoch.generation, now: time.now,
            selection: UpgradeObservation.verified(UpgradeIntentSelftest.manifest(), now: time.now, floor: nil).selection,
            authority: authority)
        var sibling: TransportPhone?
        if path == .sibling {
            guard let phone = await pair(m, deviceName: "Already served"),
                  let second = m.releaseDestination(managed: false).phones?.first(where: { $0 != authority }) else { throw ExitCode(1) }
            sibling = phone
            let selection = intent.selection
            _ = intent.join(id: epoch.issue(now: time.now), authority: second, wanted: selection, now: time.now)
            intent.finish(.done, code: "done", now: time.now)
            // Resume a partially delivered record with real accepted writes.
            for (event, text) in [("restart", restart), ("final", intent.line)] {
                guard await m.sendUpgradeLine(text, to: second) == .delivered else { throw ExitCode(1) }
                intent.deliveries = (intent.deliveries ?? []) + [.init(destination: second, event: event, state: .delivered)]
            }
            guard await transportEventually(8, { phone.reports.shown.count == 2 }) else { throw ExitCode(1) }
        }
        let disk = link.diskForTesting
        let fm = FileManager.default
        let blocked = path.switchHidden ? PhoneGrantEpoch.url : StoragePaths.dataRoot.appendingPathComponent(Self.pairingsFile)
        guard blocked.path.contains(PhoneChannelSelftest.rootPrefix) else { throw ExitCode(1) }
        let backup = blocked.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        var hidden = false
        func restore() throws {
            if hidden {
                try fm.removeItem(at: blocked)
                if fm.fileExists(atPath: backup.path) { try fm.moveItem(at: backup, to: blocked) }
                hidden = false
            }
            disk.setUnreadableForTesting(Self.outboxFile, false)
            link.tickForTesting()
        }
        defer { if hidden { try? restore() } }
        if path != .ambiguous && path != .unwritten {
            if !path.switchHidden {
                // Pause the link first so it cannot rewrite the hidden file.
                disk.failNextSaveForTesting(of: Self.outboxFile, .before, thenUnreadable: true)
                guard link.post("unwritten", keepUndetermined: false) == .unknown else { throw ExitCode(1) }
            }
            if fm.fileExists(atPath: blocked.path) { try fm.moveItem(at: blocked, to: backup) }
            try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
            hidden = true
            guard authority.validity() == .unknown else { throw ExitCode(1) }
        }
        if path.terminal {
            let parent = HostPeer.Parent(pid: 8, seconds: 12345, micros: 123)
            var host = HostContractLab.hostedState()
            host.features.insert("unified_updates")
            host.parent = parent
            HostContext.setForTesting(host)
            let receiver = UpgradeIntentStore(root: store.root, hostUpdates: HostUpdates(currentParent: { parent }))
            try receiver.accept(.init(generation: epoch.generation, adoption_id: UpgradeIntentSelftest.testAdoptionID,
                launch: .current, updater: "ok", host_api_max: 1,
                app: .init(version: "1", sequence: 1, offer: nil, checked_at: time.now, check: "ok"),
                steps: [], notices_acked: []), now: time.now)
            intent = try m.admitCommandUpgrade(store: receiver, now: time.now, generation: epoch.generation, id: id,
                authority: .terminal, token: nil, managed: receiver.hostUpdates.current.managed).intent
            log.check("\(path) binds only existing identities during a failed recovery", (path.switchHidden || link.pairedPhones() == nil)
                      && intent.terminalRestartPhones == [authority] && intent.recipients == 0)
        }
        intent.finish(.done, code: "done", now: time.now)
        try store.withFiles { try $0.save(intent) }
        func entries() -> [UpgradeIntent.Delivery] {
            store.read(now: time.now).value?.find(id)?.deliveries?.filter { $0.destination == authority } ?? []
        }
        var delays: [Int] = []
        m.upgradeWaitForTesting = { delay in delays.append(delay); await gate.wait() }
        if path == .ambiguous { disk.failNextSaveForTesting(of: Self.outboxFile, .after, thenUnreadable: true) }
        if path == .unwritten { disk.failNextSaveForTesting(of: Self.outboxFile, .before) }
        m.activateUpgradeWorker(owner)
        let first = m.upgradeDelivery
        let paused = await transportEventually(5) { gate.hasEntered || m.upgradeDelivery == nil }
        for _ in 0..<3 { m.resumeUpgradeIntent() }
        let pending = entries()
        log.check("\(path) one delayed pass, no consumption before transport", paused && gate.hasEntered && delays == [2]
                  && (path == .ambiguous ? pending.count == 1 && pending.first?.state == .uncertain : pending.isEmpty))
        try restore()
        guard link.pairedPhones() != nil else { throw ExitCode(1) }
        var newcomer: TransportPhone?
        switch path {
        case .rePair, .managedRePair:
            guard link.unpair(device.key) == .taken else { throw ExitCode(1) }
            newcomer = await pair(m, deviceName: "Original")
            guard newcomer != nil else { throw ExitCode(1) }
        case .managedTerminal:
            newcomer = await pair(m, deviceName: "Later")
            guard newcomer != nil else { throw ExitCode(1) }
        case .phoneWipe:
            guard link.wipe() == .taken else { throw ExitCode(1) }
        case .intentWipe:
            guard case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
        case .offOn:
            let key = KeychainHelper.phoneAppEnabledKey
            let prior = KeychainHelper.load(key: key)
            defer { try? KeychainHelper.saveBatch([key: prior]) }
            try KeychainHelper.save(key: key, value: "false")
            try KeychainHelper.save(key: key, value: "true")
        case .capability, .managedCapability:
            try await advertiseUpdatesUI(old, id: "before-retry")
        default: break
        }
        m.upgradeWaitForTesting = nil
        gate.release()
        await first?.value
        await m.upgradeDelivery?.value
        m.resumeUpgradeIntent()
        await m.upgradeDelivery?.value
        let expected: [String]
        switch path {
        case .pairing, .switchFile, .sibling, .unwritten, .ambiguous: expected = [restart, intent.line]
        case .managedTerminal, .managedSwitchFile: expected = [back]
        default: expected = []
        }
        let arrived = await transportEventually(10) { old.reports.shown.count >= expected.count }
        await transportPause(0.25)
        let rows = entries()
        let events = path.terminal ? ["restart"] : ["restart", "final"]
        if path == .intentWipe {
            let view = try store.startup(now: time.now)
            log.check("intent wipe forgets deferred destinations", view.epoch.generation != epoch.generation && view.find(id) == nil)
        } else {
            let states: [UpgradeIntent.Delivery.State] = path == .ambiguous ? [.uncertain, .delivered]
                : Array(repeating: expected.isEmpty ? .undelivered : .delivered, count: events.count)
            log.check("\(path) durable result dispositions", rows.map(\.event) == events && rows.map(\.state) == states)
        }
        log.check("\(path) original audience only, in order, exactly once", arrived && old.reports.shown.map(\.text) == expected
                  && newcomer?.reports.shown.isEmpty != false && (sibling == nil || sibling?.reports.shown.map(\.text) == expected))
    }
}
