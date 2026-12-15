import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension UpgradeIntentSelftest {
    @MainActor private func acceptedStop(_ manager: ConversationManager) async throws {
        var fds: [Int32] = [-1, -1]
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        guard socketpair(AF_UNIX, stream, 0, &fds) == 0 else { throw ExitCode(1) }
        let client = ClientHandle(id: 800, fd: fds[0])
        defer { client.closeConnection(); close(fds[1]) }
        let request: [String: Any] = ["attempt": "fixture", "seq": 1, "instance_id": HostContext.instanceID,
                                      "intent": "stop", "condition": "confirmed"]
        await HostQuit.shared.handle(type: "quit", object: request, ref: "q", manager: manager, client: client)
        // Still in the accepting turn, before carryOut hands off to shutdown.
        guard manager.upgradeWorkerClosing, HostQuit.shared.accepted,
              HostContractQuit.intent()?.requestID == "fixture" else { throw ExitCode(1) }
        await client.whenWritten(timeout: 1)
        var event = [UInt8](repeating: 0, count: 1024)
        let n = recv(fds[1], &event, 1024, Int32(MSG_DONTWAIT))
        guard n > 0, let reply = try JSONSerialization.jsonObject(with: Data(event.prefix(n))) as? [String: Any],
              reply["decision"] as? String == "accepted" else { throw ExitCode(1) }
    }

    /// Hold a real receiver-created progress task in the transport. The
    /// authenticated test receiver must have its own root. Mirror its claim
    /// in the isolated worker root for the production recipient re-read.
    @MainActor private func suspendReport(_ manager: ConversationManager, receiver: UpgradeIntentStore,
                                          gate: LifeGate, now: Int) throws -> [String: Any] {
        let live = UpgradeIntentStore.live
        let epoch = try live.startup(now: now).epoch
        let id = epoch.issue(now: now)
        let offer = HostReport.Offer(offer_id: "A", version: "2", sequence: 2, host_api: 1)
        var record = UpgradeIntent(id: id, generation: epoch.generation, now: now,
                                   selection: .init(offerID: "A"), authority: .telegram(bot: 123, chat: 456))
        record.offer = offer
        record.lastHostAt = now
        let report: [String: Any] = [
            "ref": "progress", "generation": epoch.generation, "adoption_id": Self.testAdoptionID,
            "launch": ["instance_id": HostContext.instanceID, "image": HostContext.image] as [String: Any],
            "updater": "ok", "host_api_max": 1,
            "app": ["version": "1", "sequence": 1, "checked_at": now, "check": "ok",
                    "offer": ["offer_id": "A", "version": "2", "sequence": 2, "host_api": 1]] as [String: Any],
            "steps": [["id": id, "step_gen": 1, "state": "claimed", "txn": NSNull(), "outcome": "claimed"] as [String: Any]],
            "notices_acked": [String]()
        ]
        guard try receiver.startup(now: now).epoch.generation == epoch.generation else { throw ExitCode(1) }
        try receiver.withFiles { try $0.save(record) }
        record.apply(try HostUpdateRequest.checkedReport(report), now: now)
        try live.withFiles { try $0.save(record) }
        TelegramBotService.transportOverrideForTesting = { request in
            guard let body = request.httpBody, String(decoding: body, as: UTF8.self).contains("Updating Briglia for Mac") else {
                throw ExitCode(1)
            }
            await gate.wait()
            guard Task.isCancelled, InstanceLease.isHeldInThisProcess else { Foundation.exit(1) }
            return (Data(#"{"ok":true,"result":{}}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let reply = manager.updateRequestForTesting("host_updates_report", report, store: receiver)
        guard reply["ok"] as? Bool == true, manager.upgradeReportTasks.count == 1, manager.upgradeHostWait != nil
        else { throw ExitCode(1) }
        return report
    }

    @MainActor func gracefulShutdown(_ scenario: String) async throws {
        let host = scenario.hasPrefix("host-")
        let report = scenario.hasSuffix("-report")
        let check = scenario.hasSuffix("-check")
        let explicit = scenario.hasSuffix("-explicit-check")
        let ordinary = scenario.contains("-ordinary-")
        let decided = scenario.hasSuffix("-after")
        let manager = ConversationManager()
        let session = TerminalSession(sweepLeftoversAtEntry: false)
        let fx = try Fixture(manager, clock: Clock())
        defer {
            withExtendedLifetime(session) {}
            if fx.owner.held { fx.finish() }
        }
        HostContext.setForTesting(host ? HostContractLab.hostedState() : HostContractLab.terminalState())
        let store = UpgradeIntentStore.live
        let now = fx.clock.now
        let epoch = try store.startup(now: now).epoch
        let isolated = StoragePaths.dataRoot.appendingPathComponent("receiver")
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: false)
        let receiver = UpgradeIntentStore(root: isolated, hostUpdates: HostUpdates(currentParent: { nil }))
        let gate = LifeGate()
        let holding = TransportFlag()
        let quit = HostQuit.shared
        let original = fx.old
        let new = UpgradeBarrier.identity(binary: fx.staged.binary, bundle: fx.staged.bundle)
        var input: [String: Any] = ["generation": epoch.generation, "ref": "closing"]
        let parked = HostQuit.parkedForTesting
        session.installShutdownForTesting(manager, lease: fx.owner) {
            let view = store.read(now: fx.clock.now).value
            guard !holding.isOn, !fx.owner.held, !InstanceLease.isHeldInThisProcess,
                  manager.upgradeWorkerClosing, manager.upgradeShutdown.exiting, !manager.ownsUpgradeWork,
                  quit.sealed, quit.accepted == host, manager.upgradeHostWait == nil,
                  manager.upgradeReportTasks.isEmpty, manager.pendingUpgradeCheck == nil, manager.upgradeShutdown.checks.isEmpty,
                  fx.installed == (decided ? new : original), let view else { Foundation.exit(1) }
            if report {
                guard view.active?.app?.state == .claimed else { Foundation.exit(1) }
            } else if explicit {
                guard view.records.isEmpty, view.observation?.checkedAt == now else { Foundation.exit(1) }
            } else if check {
                guard view.active?.pending == true else { Foundation.exit(1) }
            } else {
                guard HostQuit.parkedForTesting == parked + (decided ? 1 : 0) else { Foundation.exit(1) }
                if ordinary {
                    guard view.records.count == 1, view.records.first?.cli?.outcome == (decided ? "done" : "cancelled_user")
                    else { Foundation.exit(1) }
                } else {
                    guard view.active?.cli?.state == (decided ? .restartPending : .waiting),
                          view.active?.decided == decided else { Foundation.exit(1) }
                    if decided {
                        guard UpgradeBarrier.current()?.state == .committed else { Foundation.exit(1) }
                    } else if case .absent = UpgradeBarrier.journal() {} else { Foundation.exit(1) }
                }
            }
            print("passed " + scenario)
            fflush(stdout)
        }
        manager.upgradeOwner = fx.owner
        if report {
            let bot = "123:fixture"
            try KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: bot, KeychainHelper.telegramChatIdKey: "456"])
            await manager.telegramService.configure(token: bot)
            input = try suspendReport(manager, receiver: receiver, gate: gate, now: now)
        } else if check {
            ConversationManager.upgradeFetchForTesting = {
                await gate.wait()
                guard Task.isCancelled, InstanceLease.isHeldInThisProcess else { Foundation.exit(1) }
                return Self.manifest()
            }
            if explicit {
                fx.clock.now += 1
                Task { @MainActor in _ = await manager.handleTerminalCommand("/upgrade check") }
            } else {
                let pending = UpgradeIntent(id: epoch.issue(now: now), generation: epoch.generation, now: now,
                                            selection: .init(pending: true), authority: .terminal)
                try store.withFiles { try $0.save(pending) }
                manager.resumeUpgradeIntent()
            }
        } else {
            // The synchronous installer is off the main actor. No gate
            // suspends a lock-owning main actor or signals another process.
            let resume = DispatchSemaphore(value: 0)
            UpgradeService.swapHookForTesting = { event, _ in
                guard event == (decided ? (ordinary ? "aside" : "binary-aside") : "locked") else { return }
                Task { await gate.wait(); resume.signal() }
                guard resume.wait(timeout: .now() + 10) == .success, InstanceLease.isHeldInThisProcess else { Foundation.exit(1) }
            }
            if ordinary {
                UpgradeService.ordinaryFeedForTesting = { Self.manifest() }
                UpgradeService.standalonePairForTesting = (fx.staged, fx.executable)
                await session.inputForTesting("/upgrade", on: manager)
            } else {
                guard let record = try store.admit(now: now, generation: epoch.generation, id: epoch.issue(now: now),
                                                   authority: .terminal, token: nil)?.intent, record.cliReady else { throw ExitCode(1) }
                fx.start()
            }
        }
        guard await transportEventually(5, { gate.hasEntered }) else { throw ExitCode(1) }
        let wait = manager.upgradeHostWait
        let sending = manager.upgradeReportTasks.values.first
        let pending = manager.pendingUpgradeCheck
        if !check && !report && !ordinary {
            guard store.read(now: fx.clock.now).value?.active?.decided == decided else { throw ExitCode(1) }
        }
        if host {
            try await acceptedStop(manager)
        } else {
            guard kill(getpid(), SIGTERM) == 0 else { throw ExitCode(1) }
        }
        guard await transportEventually(2, { quit.sealed && manager.upgradeWorkerClosing }) else { throw ExitCode(1) }
        let refused = manager.updateRequestForTesting("host_updates_report", input, store: receiver)
        manager.resumeUpgradeIntent()
        if let record = store.read(now: fx.clock.now).value?.active {
            manager.scheduleHostWait(record)
            manager.scheduleUpgradeExecution(record)
        }
        guard refused["refused"] as? String == "busy", !manager.ownsUpgradeWork, fx.owner.held,
              manager.pendingUpgradeCheck == nil, !check || (explicit ? manager.upgradeShutdown.checks.values.first?.isCancelled == true : pending?.isCancelled == true),
              !report || (wait?.isCancelled == true && sending?.isCancelled == true),
              (!report && !check) || manager.upgradeExecution == nil else { throw ExitCode(1) }
        holding.turnOff()
        gate.release()
        // Only the installed graceful callback may finish this child.
        try await Task.sleep(nanoseconds: 20_000_000_000)
        throw ExitCode(1)
    }
}
