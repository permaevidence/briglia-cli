import ArgumentParser
import BrigliaLink
import Foundation

extension PhoneManagerLab {
    func advertiseUpdatesUI(_ phone: TransportPhone, id: String) async throws {
        let caps = try ControlMessage(.stateGet, [.init("id", .string(id)), .init("sections", .array([.string("status")])),
                                                  .init("caps", .array([.string("updates_ui")]))])
        // State inquiries are ephemeral while the link reconnects.
        let answered = await transportEventually(15) {
            try? await phone.simulator.request(caps)
            return await self.sgAwaitState(phone, id, 1) != nil
        }
        guard answered else { throw ExitCode(1) }
    }

    // Each case owns a separate isolated child. The feed and staged pair
    // are local, but the worker, publication, monitor and phone drain run.
    func workerProgress(_ name: String) async throws {
        let coordinated = name.hasSuffix("-coordinated")
        let managed = name.hasSuffix("-managed")
        let revoke = name.hasSuffix("-revoked")
        let m = await fresh()
        let reference = ConversationManager()
        let channel = SVRecordingChannel(kind: .phone)
        reference._svRegisterChannel(channel)
        guard let old = await pair(m, deviceName: "Legacy"), let ui = await pair(m, deviceName: "UI"),
              let service = m.phoneLink else { throw ExitCode(1) }
        try await advertiseUpdatesUI(ui, id: "worker-ui")
        var changing: TransportPhone?
        if managed { changing = await pair(m, deviceName: "Changing") }
        if coordinated { setenv(AssistantProfile.experimentalKey, "1", 1) }
        let time = UpgradeIntentSelftest.Clock()
        let fixture = try UpgradeIntentSelftest.Fixture(m, clock: time, coordinated: coordinated)
        defer { fixture.finish() }
        guard CoordinationMode.active == coordinated else { throw ExitCode(1) }
        let parent = HostPeer.Parent(pid: 8, seconds: 12345, micros: 123)
        let store = UpgradeIntentStore(root: UpgradeIntentStore.live.root, hostUpdates: HostUpdates(currentParent: { parent }))
        let epoch = try store.startup(now: time.now).epoch
        func report(_ steps: [HostReport.Receipt]) throws {
            let offer = HostReport.Offer(offer_id: "A", version: "2", sequence: 2, host_api: 1)
            try store.accept(.init(generation: epoch.generation, adoption_id: UpgradeIntentSelftest.testAdoptionID,
                launch: .current, updater: "ok", host_api_max: 1,
                app: .init(version: "1", sequence: 1, offer: offer, checked_at: time.now, check: "ok"),
                steps: steps, notices_acked: []), now: time.now)
        }
        if managed {
            var host = HostContractLab.hostedState()
            host.features.insert("unified_updates")
            host.parent = parent
            HostContext.setForTesting(host)
            try report([])
        }
        guard let identity = service.assistantPublicKeyHex, let devices = service.pairedPhones(),
              devices.count == (managed ? 3 : 2), devices.filter(\.updatesUI).count == 1 else { throw ExitCode(1) }
        // Both kinds must be actual grantees, so an accidental broadcast
        // or a missing per-send capability check is visible.
        if !managed {
            await sgCommand(old, "worker-old", "/upgrade")
            guard await sgAwaitResult(old, "worker-old")?.ok == true else { throw ExitCode(1) }
        }
        for device in devices {
            let authority = UpgradeAuthority.phone(device, link: identity, epoch: PhoneLinkEpoch.read(),
                                                   wipe: service.snapshot().wipeGeneration)
            _ = try m.admitCommandUpgrade(store: store, now: time.now, generation: epoch.generation,
                id: epoch.issue(now: time.now), authority: authority, token: nil, managed: managed)
        }
        guard let intent = store.read(now: time.now).value?.active, (intent.app != nil) == managed,
              intent.cliReady, intent.recipients == devices.count else { throw ExitCode(1) }
        let start = old.reports.shown.count
        let uiStart = ui.reports.shown.count
        let changedStart = changing?.reports.shown.count ?? 0
        let stage = LifeGate()
        defer { stage.release() }
        let staged = fixture.staged
        UpgradeService.stageOverrideForTesting = { _ in await stage.wait(); return staged }
        UpgradeService.restartInterceptForTesting = { exit(1) }
        if revoke {
            // Synchronous hook after the durable decision. The switch
            // revokes delivery without undoing publication.
            UpgradeService.swapHookForTesting = { event, _ in
                if event == "installing" { try? PhoneGrantEpoch.revoke() }
            }
        }

        // Reference the 0.2.83 command and coordinator lines over the old
        // chat route. Never feed these lines to the worker or its recipients.
        var download = "⬇ Updating \(adaCLIVersion) → 9.9.21…"
        if coordinated {
            download += " every assistant on this computer pauses at a quiet moment first (up to 10 minutes). /status shows who is still busy; /upgrade cancel stops waiting."
        }
        try await reference.sendText(download, to: appChat)
        if coordinated { try await reference.sendText("✔ Installed 9.9.21.", to: appChat) }
        if !revoke {
            try await reference.sendText("✅ 9.9.21 installed — restarting now. I'll confirm when I'm back online.", to: appChat)
        }
        let progress = channel.delivered.map { Data($0.utf8) }
        func bytes(_ phone: TransportPhone, from index: Int) -> [Data] {
            phone.reports.shown.dropFirst(index).map { Data($0.text.utf8) }
        }
        ConversationManager.phoneBeforeExecDrainForTesting = { [self] in
            let record = store.read(now: time.now).value?.active
            let barrier = UpgradeBarrier.current()
            log.check("\(name) committed before restart",
                      record?.cli?.state == .restartPending && barrier?.state == .committed
                        && barrier?.id == record?.barrierID && fixture.installed == record?.evidence?.pair)
            if !managed {
                let cancel = try? store.cancel(now: time.now, generation: epoch.generation, id: intent.id)
                log.check("\(name) late cancellation cannot reverse publication",
                          cancel?.cli?.state == .restartPending && cancel?.cli == record?.cli)
            }
        }
        ConversationManager.phoneExecObservedForTesting = { [self] in
            ConversationManager.phoneExecObservedForTesting = nil
            let next = await h.restart()
            self.manager = next
            let up = await transportEventually(20) { (next.phoneLink?.snapshot().relaysUp ?? 0) > 0 }
            let arrived = await transportEventually(10) { bytes(old, from: start).count >= progress.count }
            log.check("\(name) old chat bytes through actual exec drain", !service.snapshot().started && up && arrived
                      && progress.count == (revoke ? 1 : (coordinated ? 3 : 2)) && bytes(old, from: start) == progress)
            do {
                var settings = UpgradeCoordinator.Settings()
                settings.executable = fixture.executable
                try UpgradeCoordinator.reconcileDecision(settings, now: time.now, running: .init(version: "9.9.21", sequence: 999))
                if managed {
                    let request = UpgradeIntent.Authorization(id: intent.id, step_gen: 1, offer_id: "A", claim: "first",
                                                              txn: "reserved", generation: epoch.generation)
                    guard try store.authorize(request, now: time.now) == nil else { throw ExitCode(1) }
                    try report([.init(id: intent.id, step_gen: 1, state: "done", txn: "reserved", outcome: "done")])
                }
                guard let done = try store.startup(now: time.now).find(intent.id), done.cli?.state == .done else { throw ExitCode(1) }
                log.check("\(name) all selected steps completed", done.outcome == "done" && (!managed || done.app?.state == .done))
                next.upgradeClock = { time.now }
                next.activateUpgradeWorker(fixture.owner)
                await next.upgradeDelivery?.value
                let expected = revoke ? progress : progress + [Data("Briglia’s engine is updated, back online.".utf8), Data(done.line.utf8)]
                if revoke {
                    let entries = try store.startup(now: time.now).find(intent.id)?.deliveries ?? []
                    log.check("revocation after decision skips all later text", entries.count == 2 * devices.count
                              && entries.allSatisfy { $0.state == .undelivered && $0.destination.validity() == .revoked })
                }
                let complete = await transportEventually(10) { bytes(old, from: start).count >= expected.count }
                await relay?.replayEverything()
                await transportPause(0.3)
                log.check("\(name) exact progress, restart and final order without repeats", complete && bytes(old, from: start) == expected)
                log.check("\(name) no update chat to UI", ui.reports.shown.count == uiStart)
                if let changing {
                    log.check("new capability suppresses committed progress and results",
                              bytes(changing, from: changedStart) == [Data(download.utf8)])
                }
            } catch { log.check("\(name) restart reconciliation", false, "\(error)") }
            exit(PhoneChannelSelftest.summary(log))
        }
        fixture.start()
        let entered = await transportEventually(15) { stage.hasEntered }
        let downloading = await transportEventually(8) { old.reports.shown.count > start }
        log.check("\(name) only download at staging", entered && downloading && bytes(old, from: start) == [Data(download.utf8)]
                  && store.read(now: time.now).value?.active?.cli?.state == .checking && fixture.installed == fixture.old)
        if let changing {
            _ = await transportEventually(8) { changing.reports.shown.count > changedStart }
            try await advertiseUpdatesUI(changing, id: "during-stage")
        }
        stage.release()
        _ = await transportEventually(60) { false }
        log.check("\(name) intercepted restart reached", false)
    }
}
