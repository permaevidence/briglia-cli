import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension UpgradeIntentSelftest {
    @MainActor private func waiting(_ fixture: Fixture) throws -> UpgradeIntent {
        let store = UpgradeIntentStore.live
        let now = fixture.clock.now
        let epoch = try store.startup(now: now).epoch
        guard let record = try store.admit(now: now, generation: epoch.generation, id: epoch.issue(now: now),
                                           authority: .terminal, token: nil)?.intent,
              record.steps.first?.state == .waiting else { throw ExitCode(1) }
        return record
    }

    @MainActor func workerShutdown(_ point: String, killing: Bool) async throws {
        let after = point.hasSuffix("after")
        let root = StoragePaths.dataRoot.appendingPathComponent("terminal")
        let store = UpgradeIntentStore.live
        if !killing {
            let exe = root.appendingPathComponent("install/briglia")
            guard UpgradeBarrier.releaseIdentity(of: exe)?.sequence == (after ? 999 : 138),
                  UpgradeJournal.probeInstalled(exe, barrierId: ""),
                  let record = store.read(now: Self.instant).value?.active,
                  record.decided == after, record.steps.first?.state == (after ? .restartPending : .waiting)
            else { throw ExitCode(1) }
            return
        }
        let m = ConversationManager()
        let fx = try Fixture(m, clock: Clock(), root: root)
        defer { fx.finish() }
        let session = TerminalSession(sweepLeftoversAtEntry: false)
        await session.inputForTesting("/status", on: m)
        let record = try waiting(fx)
        let gate = LifeGate(), released = DispatchSemaphore(value: 0), joined = TransportFlag()
        UpgradeService.swapHookForTesting = { event, _ in
            guard event == (after ? "binary-aside" : "locked") else { return }
            Task { await gate.wait(); released.signal() }
            _ = released.wait(timeout: .now() + 8)
        }
        UpgradeService.restartInterceptForTesting = {
            guard after, joined.isOn, m.upgradeWorkerClosing,
                  fx.installed == UpgradeBarrier.identity(binary: fx.staged.binary, bundle: fx.staged.bundle),
                  UpgradeBarrier.current()?.state == .committed,
                  store.read(now: fx.clock.now).value?.find(record.id)?.steps.first?.state == .restartPending
            else { Foundation.exit(1) }
            UpgradeJournal.killPoint(point)
        }
        fx.start()
        guard await transportEventually(4, { gate.hasEntered }),
              FileManager.default.fileExists(atPath: fx.executable.path) != after,
              store.read(now: fx.clock.now).value?.active?.decided == after else { throw ExitCode(1) }
        let closing = Task { @MainActor in
            if point.contains("-quit-") { await session.inputForTesting("/quit", on: m) }
            else { await session.finishTerminalUpdates() }
            joined.turnOff()
        }
        guard await transportEventually(2, { m.upgradeWorkerClosing }), joined.isOn else { throw ExitCode(1) }
        gate.release()
        await closing.value
        m.resumeUpgradeIntent()
        m.scheduleUpgradeExecution(record)
        guard !after, m.upgradeExecution == nil, !m.ownsUpgradeWork, fx.installed == fx.old,
              case .absent = UpgradeBarrier.journal() else { throw ExitCode(1) }
        UpgradeJournal.killPoint(point)
    }

    private func reinstall(_ exe: URL) throws -> StagedUpgrade {
        let dir = exe.deletingLastPathComponent()
        let fm = FileManager.default
        for file in [exe, dir.appendingPathComponent(BundleCheck.bundleName)] where fm.fileExists(atPath: file.path) {
            // Keep the displaced inodes alive so neither can be reused.
            try fm.moveItem(at: file, to: dir.appendingPathComponent(UUID().uuidString))
        }
        return try Fixture.pair(dir, sequence: 999, version: "9.9.21")
    }

    func rollbackReinstall(_ settings: UpgradeCoordinator.Settings, _ record: UpgradeIntent, now: Int) throws {
        guard case .value(let j) = UpgradeBarrier.journal(), UpgradeJournal.originalInPlace(j),
              !FileManager.default.fileExists(atPath: j.backupBinary),
              FileManager.default.fileExists(atPath: j.backupBundle) else { throw ExitCode(1) }
        let pair = try reinstall(settings.executable)
        func identity(_ url: URL) throws -> HostDir.FileIdentity {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw ExitCode(1) }
            return HostDir.FileIdentity(info)
        }
        let binary = try identity(pair.binary), bundle = try identity(pair.bundle)
        // The next process really goes through daemon entry after the
        // independent install, before explicit recovery gets a turn.
        var env = ProcessInfo.processInfo.environment
        env["BRIGLIA_INTENT_CRASH_FIXTURE"] = "daemon-entry"
        let entry = HostContractLab.run([HostContractLab.selfPath, "__upgrade-intent-selftest", "--child"],
                                        environment: env, timeout: 10)
        guard entry.status == 75, UpgradeBarrier.current()?.state == .stuck,
              try identity(pair.binary) == binary, try identity(pair.bundle) == bundle else { throw ExitCode(1) }
        let lock = try UpgradeCoordinator.acquire().get()
        defer { lock.release() }
        for _ in 0..<2 {
            try UpgradeCoordinator.reconcileDecision(settings, now: now, running: nil)
            guard let barrier = UpgradeBarrier.current(), barrier.state == .stuck,
                  case .stuck = UpgradeJournal.recover(barrier, allowStuck: true),
                  try identity(pair.binary) == binary, try identity(pair.bundle) == bundle,
                  UpgradeJournal.verifyPair(j, expect: j.new),
                  UpgradeIntentStore.live.read(now: now).value?.active?.id == record.id else { throw ExitCode(1) }
        }
        try UpgradeCoordinator.acceptVerifiedReplacement(j.new, settings: settings, version: pair.version,
                                                          sequence: pair.sequence, clock: { now })
        guard UpgradeIntentStore.live.read(now: now).value?.find(record.id)?.outcome == "done",
              try identity(pair.binary) == binary, try identity(pair.bundle) == bundle else { throw ExitCode(1) }
    }

    @MainActor func orphanRepair(killing: Bool) async throws {
        let m = ConversationManager()
        let root = StoragePaths.dataRoot.appendingPathComponent("orphan")
        if killing {
            let fx = try Fixture(m, clock: Clock(), root: root)
            defer { fx.finish() }
            _ = try waiting(fx)
            let lock = try UpgradeCoordinator.acquire().get()
            defer { lock.release() }
            _ = try UpgradeJournal.swap(fx.staged, barrierId: UUID().uuidString.lowercased(),
                executable: fx.executable, afterJournal: { UpgradeJournal.killPoint("repair-orphan") })
            throw ExitCode(1)
        }
        let owner = try InstanceLease.acquire(label: "orphan-repair").get()
        defer { owner.release() }
        let exe = root.appendingPathComponent("install/briglia")
        guard UpgradeBarrier.current() == nil, case .value(let j) = UpgradeBarrier.journal(),
              j.phase == .prepared, let record = try UpgradeIntentStore.live.startup(now: Self.instant).active else { throw ExitCode(1) }
        m.upgradeClock = { Self.instant }
        m.upgradeOwner = owner
        m.upgradeExecutableForTesting = exe
        try await m.executeUpgrade(record)
        guard m.admissionPaused, m.upgradeRepairTask != nil else { throw ExitCode(1) }
        let pair = try reinstall(exe)
        var settings = UpgradeCoordinator.Settings()
        settings.executable = pair.binary
        guard let verified = UpgradeBarrier.identity(binary: exe, bundle: pair.bundle) else { throw ExitCode(1) }
        UpgradeService.restartInterceptForTesting = {
            guard m.admissionPaused, case .absent = UpgradeBarrier.journal(),
                  UpgradeBarrier.validatedInstalled(executable: pair.binary)?.sequence == 999 else { Foundation.exit(1) }
            Foundation.exit(0)
        }
        let lock = try UpgradeCoordinator.acquire().get()
        defer { lock.release() }
        try UpgradeCoordinator.acceptVerifiedReplacement(verified, settings: settings, version: pair.version,
                                                          sequence: pair.sequence, clock: { Self.instant })
        lock.release()
        try await Task.sleep(nanoseconds: 5_000_000_000)
        throw ExitCode(1)
    }

    @MainActor func repairChecks(_ point: String, settings: UpgradeCoordinator.Settings,
                                  record: UpgradeIntent, killing: Bool) async throws {
        let store = UpgradeIntentStore.live
        let now = Self.instant
        guard let evidence = record.evidence else { throw ExitCode(1) }
        if !killing && ["repair-closed", "repair-unlink"].contains(point) {
            guard case .value(let j) = UpgradeBarrier.journal(), j.phase == .moving,
                  UpgradeBarrier.current()?.state == .closed else { throw ExitCode(1) }
            // The update before this had noted its version. Interrupted right after it was closed, that is still there.
            guard UpgradeBarrier.automaticRefusal(999) == (point == "repair-closed" ? .putBack : nil) else { throw ExitCode(1) }
            // A subsequent journal is outside this repair's authority.
            let file = settings.paths.journal
            let original = try Data(contentsOf: file)
            try (original + Data([0x20])).write(to: file, options: .atomic)
            guard !UpgradeCoordinator.recoverCommand(settings).ok, case .value = UpgradeBarrier.journal(),
                  store.read(now: now).value?.active?.decided == true else { throw ExitCode(1) }
            try original.write(to: file, options: .atomic)
            // The closed write alone cannot authorize a different pair.
            let bundle = URL(fileURLWithPath: j.bundle)
            let saved = store.root.appendingPathComponent("temporarily-missing")
            try FileManager.default.moveItem(at: bundle, to: saved)
            guard !UpgradeCoordinator.recoverCommand(settings).ok, case .value = UpgradeBarrier.journal(),
                  store.read(now: now).value?.active?.decided == true else { throw ExitCode(1) }
            try FileManager.default.moveItem(at: saved, to: bundle)
            if point == "repair-unlink" {
                UpgradeJournal.failRepairUnlinkForTesting = true
                guard !UpgradeCoordinator.recoverCommand(settings).ok, case .value = UpgradeBarrier.journal(),
                      store.read(now: now).value?.active?.decided == true else { throw ExitCode(1) }
                UpgradeJournal.failRepairUnlinkForTesting = false
                guard UpgradeCoordinator.recoverCommand(settings).ok else { throw ExitCode(1) }
            }
            for _ in 0..<2 {
                let lock = try UpgradeCoordinator.acquire().get()
                defer { lock.release() }
                _ = try store.startup(now: now)
                try UpgradeCoordinator.reconcileDecision(settings, now: now, running: .init(version: "9.9.21", sequence: 999))
                guard store.read(now: now).value?.find(record.id)?.outcome == "done",
                      store.read(now: now).value?.find(record.id)?.evidence?.pair == evidence.pair,
                      case .absent = UpgradeBarrier.journal(), UpgradeCoordinator.settlePrevious(settings) == nil,
                      UpgradeJournal.verifyPair(j, expect: evidence.pair) else { throw ExitCode(1) }
                lock.release()
                guard UpgradeCoordinator.recoverCommand(settings).ok else { throw ExitCode(1) }
                guard UpgradeBarrier.automaticRefusal(999) == nil else { throw ExitCode(1) }
            }
            var next = settings
            next.solo = true
            let candidate = try Fixture.pair(store.root.appendingPathComponent("subsequent"), sequence: 1000, version: "10.0.0")
            let lock = try UpgradeCoordinator.acquire().get()
            defer { lock.release() }
            guard UpgradeCoordinator.settlePrevious(next) == nil,
                  case .committed = await UpgradeCoordinator.run(staged: candidate, settings: next, holding: lock),
                  UpgradeBarrier.validatedInstalled(executable: next.executable)?.sequence == 1000,
                  case .absent = UpgradeBarrier.journal() else { throw ExitCode(1) }
            return
        }
        let pair = try reinstall(settings.executable)
        func accept() throws {
            let held = try UpgradeCoordinator.acquire().get()
            defer { held.release() }
            try UpgradeCoordinator.acceptVerifiedReplacement(evidence.pair, settings: settings,
                version: pair.version, sequence: pair.sequence, clock: { now })
        }
        if killing {
            UpgradeJournal.failRepairUnlinkForTesting = point == "repair-unlink"
            guard refuses(.unreadable, { try accept() }), case .value = UpgradeBarrier.journal(),
                  store.read(now: now).value?.active?.decided == true else { throw ExitCode(1) }
            let lock = try UpgradeCoordinator.acquire().get()
            defer { lock.release() }
            UpgradeJournal.cleanup()
            guard UpgradeCoordinator.settlePrevious(settings) != nil, case .value = UpgradeBarrier.journal() else { throw ExitCode(1) }
            UpgradeJournal.killPoint(point)
            throw ExitCode(1)
        }
        let m = ConversationManager()
        let owner = try InstanceLease.acquire(label: "live-repair").get()
        defer { owner.release() }
        m.upgradeOwner = owner
        m.upgradeExecutableForTesting = pair.binary
        m.upgradeClock = { now }
        let channel = SVRecordingChannel(kind: .telegram)
        var lease: MemberLease?
        defer { lease?.release() }
        if point == "repair-member" {
            try registerExtra()
            let member = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant", sessionKind: "daemon", profile: "default")
            lease = member
            MemberEntry.setTestMember(member)
            let lock = try UpgradeCoordinator.acquire().get()
            defer { lock.release() }
            try UpgradeCoordinator.reconcileDecision(settings, now: now, running: nil)
            guard var barrier = UpgradeBarrier.current(), barrier.state == .stuck else { throw ExitCode(1) }
            barrier.participants = [.init(profile: "default", generation: nil, lease: member.uuid,
                                          incarnation: member.sidecar.incarnation, coordinator: false)]
            try UpgradeBarrier.writeBarrier(barrier)
            lock.release()
            await m.upgradeMonitorTick(lease: member)
            guard m.upgradeParkedFor == barrier.id else { throw ExitCode(1) }
        } else {
            try await m.executeUpgrade(record)
            guard m.upgradeRepairTask != nil else { throw ExitCode(1) }
            m.pairedChatId = 456
            m._svRegisterChannel(channel)
            channel.failAll(true)
            try? await m.sendText("parked status", to: m.telegramAddress)
            guard m.parkedOutbound.count == 1 else { throw ExitCode(1) }
            channel.failAll(false)
            ParkedOutboundQueue.clockOverrideForTesting = { Date().addingTimeInterval(60) }
        }
        guard m.admissionPaused else { throw ExitCode(1) }
        UpgradeService.restartInterceptForTesting = {
            guard m.admissionPaused, m.parkedOutbound.isEmpty, case .absent = UpgradeBarrier.journal(),
                  point == "repair-member" || channel.delivered == ["parked status"],
                  UpgradeBarrier.validatedInstalled(executable: pair.binary)?.sequence == 999 else { Foundation.exit(1) }
            Foundation.exit(0)
        }
        UpgradeJournal.failRepairUnlinkForTesting = true
        guard refuses(.unreadable, { try accept() }), case .value = UpgradeBarrier.journal() else { throw ExitCode(1) }
        UpgradeJournal.failRepairUnlinkForTesting = false
        if let lease { await m.upgradeMonitorTick(lease: lease) }
        try await Task.sleep(nanoseconds: 5_000_000_000)
        throw ExitCode(1)
    }
}

extension UpgradeIntentSelftest {
    private static let oldBot = "123456:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private static let newBot = "567890:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

    private static func boundaryBatch(_ point: String) throws -> Data {
        func message(_ id: Int, _ fields: [String: Any]) -> [String: Any] {
            var msg: [String: Any] = ["message_id": id, "date": 123,
                "from": ["id": 456, "first_name": "A", "is_bot": false], "chat": ["id": 456, "type": "private"]]
            msg.merge(fields) { _, value in value }
            return ["update_id": id, "message": msg]
        }
        let text = message(2, ["text": "old-owner-text"])
        let tail = message(3, ["text": "/commands"])
        let batch: [[String: Any]]
        switch point {
        case "privacy":
            let quoted = message(10, ["text": "/switchbot " + newBot + " discard"])
            batch = [message(1, ["text": " /switchbot@bot " + oldBot]),
                     message(2, ["text": "reply", "reply_to_message": quoted["message"]!]),
                     message(3, ["text": "/switchbot confirm"])]
        case "handover": batch = [message(1, ["text": "first"]), message(2, ["text": "/upgrade status"]), tail]
        case "cutover": batch = [message(1, ["text": "/switchbot confirm"]), text, tail]
        case "wipe-own": batch = [message(1, ["text": "/deleteuserdata CONFIRM"]), text, tail]
        case "wipe-fresh": batch = [message(1, ["text": "/deleteuserdata CONFIRM"]), text, tail]
        case "restart-telegram": batch = [message(1, ["text": "/restart"]), text, tail]
        case "restart-caption":
            batch = [message(1, ["caption": "read the retained document",
                                 "document": ["file_id": "doc", "file_unique_id": "doc",
                                              "file_name": "old-owner.txt"]]), text, tail]
        case "wipe-retain": batch = [message(1, ["text": "old-owner-text"]), message(2, ["text": "/stop"]), tail]
        default:
            batch = [message(1, ["document": ["file_id": "doc", "file_unique_id": "doc",
                                              "file_name": "old-owner.txt"]]), text, tail]
        }
        return try JSONSerialization.data(withJSONObject: ["ok": true, "result": batch])
    }

    private actor BoundaryWire {
        let batch: Data
        let point: String
        let gate: LifeGate
        var sent: [(old: Bool, chat: Int, text: String)] = []
        var served = false
        var downloaded = false
        var cancelledDownload = false
        var offsets: [Int] = []
        init(_ point: String, gate: LifeGate) throws {
            self.point = point
            self.gate = gate
            batch = try UpgradeIntentSelftest.boundaryBatch(point)
        }

        func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url!
            var bytes = Data(#"{"ok":true,"result":true}"#.utf8)
            switch url.lastPathComponent {
            case "getUpdates":
                if point == "wipe-fresh" || point == "restart-replay" || point == "restart-caption" {
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                    guard let raw = query?.first(where: { $0.name == "offset" })?.value,
                          let offset = Int(raw) else { throw ExitCode(1) }
                    offsets.append(offset)
                    if offset == 4 { served = true }
                }
                bytes = served ? Data(#"{"ok":true,"result":[]}"#.utf8) : batch
                served = true
            case "getFile":
                bytes = Data(#"{"ok":true,"result":{"file_id":"doc","file_unique_id":"doc","file_path":"old-owner.txt"}}"#.utf8)
            case "old-owner.txt":
                await gate.wait()
                if point == "restart-replay" { try Task.checkCancellation() }
                if point == "restart-caption", Task.isCancelled {
                    // A transport need not surface Swift's CancellationError.
                    cancelledDownload = true
                    throw URLError(.networkConnectionLost)
                }
                downloaded = true
                bytes = Data("old-owner-bytes".utf8)
            case "sendMessage":
                let msg = try JSONDecoder().decode(TelegramSendMessageRequest.self, from: request.httpBody ?? Data())
                sent.append((url.path.contains(UpgradeIntentSelftest.oldBot), msg.chatId, msg.text))
                if point == "wipe-retain" && !gate.hasEntered { await gate.wait() }
                bytes = Data(#"{"ok":true,"result":{"message_id":42,"date":123,"chat":{"id":456,"type":"private"}}}"#.utf8)
            default: break
            }
            return (bytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @MainActor func telegramBoundary(_ point: String, killing: Bool) async throws {
        let gate = LifeGate()
        let wire = try BoundaryWire(point, gate: gate)
        TelegramBotService.transportOverrideForTesting = { try await wire.answer($0) }
        try UpdateNoticeStore.setEnabled(false, paths: .live, now: Date())
        Prefs.store.set(false, forKey: "should_resume_polling_on_launch")
        if killing {
            try KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: Self.oldBot, KeychainHelper.telegramChatIdKey: "456"])
        }
        let m = ConversationManager()
        await m._svRegisterTelegram()
        let service = m.telegramService
        let file = StoragePaths.dataRoot.appendingPathComponent("telegram_offset.json")
        var replayed: [Int] = [], owners: [Int] = []
        m.replayForTesting = { update in
            replayed.append(update.updateId)
            owners.append(m.pairedChatId ?? -1)
        }
        if point == "restart-telegram" {
            if killing {
                ConversationManager.phoneBeforeExecDrainForTesting = {
                    let sent = await wire.sent
                    guard sent.filter({ $0.old && $0.chat == 456 && $0.text == "🔄 Restarting now — I'll confirm when I'm back online." }).count == 1,
                          await service.confirmedCursor().lastUpdateId == 1 else { Foundation.exit(1) }
                }
                UpgradeService.restartInterceptForTesting = { UpgradeJournal.killPoint(point) }
                await m.startPolling()
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw ExitCode(1)
            }
            guard UpgradeService.consumeRestartMarker()?.kind == .restart,
                  await service.confirmedCursor().lastUpdateId == 1 else { throw ExitCode(1) }
            return
        }
        if point == "restart-replay" {
            if killing {
                m.pauseAdmission()
                let batch = try await service.getUpdates()
                try await m.retainDuringUpgrade(batch)
                guard try await service.getUpdates().isEmpty, await wire.offsets == [1, 4] else { throw ExitCode(1) }
                m.resumeAdmission()
                await m.startPolling()
                guard await transportEventually(3, { gate.hasEntered }), replayed == [1], m.pendingDocuments.isEmpty
                else { throw ExitCode(1) }
                ConversationManager.phoneBeforeExecDrainForTesting = {
                    // Also let cancellation reach the poller before exec.
                    // Neither the command nor the poller may pop the head.
                    guard await service.retainedHead()?.updateId == 1 else { Foundation.exit(1) }
                    gate.release()
                    guard await transportEventually(2, { m.telegramIngress == 0 }), !(await wire.downloaded),
                          await service.retainedHead()?.updateId == 1 else { Foundation.exit(1) }
                }
                UpgradeService.restartInterceptForTesting = { UpgradeJournal.killPoint(point) }
                await TerminalSession(sweepLeftoversAtEntry: false).inputForTesting("/restart", on: m)
                throw ExitCode(1)
            }
            guard UpgradeService.consumeRestartMarker()?.kind == .restart, await service.retainedHead()?.updateId == 1,
                  await service.confirmedCursor().lastUpdateId == 3 else { throw ExitCode(1) }
            gate.release()
            await m.startPolling()
            guard await transportEventually(8, { await wire.offsets.first == 4 }) else { throw ExitCode(1) }
            m.stopPolling()
            let messages = m.messages.filter { $0.content == "old-owner-text" }
            guard replayed == [1, 2, 3], await service.retainedHead() == nil, await wire.downloaded,
                  messages.count == 1, messages[0].documentFileNames.count == 1, let name = messages[0].documentFileName,
                  try Data(contentsOf: m.documentsDirectory.appendingPathComponent(name)) == Data("old-owner-bytes".utf8)
            else { throw ExitCode(1) }
            return
        }
        if point == "restart-caption" {
            let caption = "read the retained document"
            let earlier = ["previously buffered attachment note"]
            if killing {
                m.pauseAdmission()
                let batch = try await service.getUpdates()
                try await m.retainDuringUpgrade(batch)
                guard try await service.getUpdates().isEmpty, await wire.offsets == [1, 4],
                      await service.retainedHead()?.updateId == 1, await service.confirmedCursor().lastUpdateId == 3
                else { throw ExitCode(1) }
                m.resumeAdmission()
                m.pendingAttachmentNotes = earlier
                await m.startPolling()
                guard await transportEventually(3, { gate.hasEntered }), replayed == [1],
                      let poller = m.pollingTask, !poller.isCancelled, m.pendingDocuments.isEmpty,
                      m.pendingAttachmentNotes == earlier, m.persistPendingInboundBuffers() else { throw ExitCode(1) }
                let buffers = try Data(contentsOf: m.pendingAttachmentsFileURL)
                var drained = false
                ConversationManager.phoneBeforeExecDrainForTesting = {
                    guard poller.isCancelled, await service.retainedHead()?.updateId == 1 else { Foundation.exit(1) }
                    gate.release()
                    // Let the entire cancelled task finish, including any
                    // erroneous acceptance of a failure-prefixed caption.
                    await poller.value
                    guard await wire.cancelledDownload, !(await wire.downloaded), m.telegramIngress == 0,
                          replayed == [1], await service.retainedHead()?.message?.caption == caption,
                          await service.confirmedCursor().lastUpdateId == 3,
                          m.messages.isEmpty, m.pendingMidTurnMessages.isEmpty,
                          ConversationManager.storedMessageIds(at: m.conversationFileURL)?.isEmpty == true,
                          ConversationManager.storedMessageIds(at: m.pendingMidTurnFileURL)?.isEmpty == true,
                          ConversationManager.setupRepliesForTesting == 0, m.activeProcessingTask == nil,
                          m.error == nil, !(await wire.sent).contains(where: { $0.text.contains("old-owner.txt") }),
                          m.pendingDocuments.isEmpty, m.pendingAttachmentNotes == earlier,
                          (try? Data(contentsOf: m.pendingAttachmentsFileURL)) == buffers else { Foundation.exit(1) }
                    drained = true
                }
                UpgradeService.restartInterceptForTesting = {
                    guard drained else { Foundation.exit(1) }
                    UpgradeJournal.killPoint(point)
                }
                await TerminalSession(sweepLeftoversAtEntry: false).inputForTesting("/restart", on: m)
                throw ExitCode(1)
            }
            guard UpgradeService.consumeRestartMarker()?.kind == .restart,
                  let head = await service.retainedHead(), head.updateId == 1, head.message?.caption == caption,
                  head.message?.document?.fileId == "doc", await service.confirmedCursor().lastUpdateId == 3,
                  m.messages.isEmpty, try JSONDecoder().decode([Message].self, from: Data(contentsOf: m.conversationFileURL)).isEmpty
            else { throw ExitCode(1) }
            gate.release()
            await m.startPolling()
            guard await transportEventually(8, { await wire.offsets.first == 4 }) else { throw ExitCode(1) }
            m.stopPolling()
            let history = try JSONDecoder().decode([Message].self, from: Data(contentsOf: m.conversationFileURL))
            let users = history.filter { $0.role == .user }
            let bytes = Data("old-owner-bytes".utf8)
            let persisted = TelegramBotService()
            await persisted.configure(token: Self.oldBot)
            guard replayed == [1, 2, 3], await service.retainedHead() == nil,
                  await service.confirmedCursor().lastUpdateId == 3, await wire.downloaded,
                  await persisted.retainedHead() == nil, await persisted.confirmedCursor().lastUpdateId == 3,
                  m.setupDeferredInbound?.attachmentNotes == earlier, m.pendingDocuments.isEmpty,
                  m.pendingMidTurnMessages.isEmpty, ConversationManager.storedMessageIds(at: m.pendingMidTurnFileURL)?.isEmpty == true,
                  ConversationManager.setupRepliesForTesting == 2, m.messages.filter({ $0.role == .user }) == users,
                  users.map(\.content) == [caption, "old-owner-text"], users[1].mediaFileCount == 0,
                  users[0].mediaFileCount == 1, users[0].documentFileSizes == [bytes.count],
                  let name = users[0].documentFileName,
                  try Data(contentsOf: m.documentsDirectory.appendingPathComponent(name)) == bytes
            else { throw ExitCode(1) }
            return
        }
        if point == "wipe-fresh", killing {
            await m.startPolling()
            guard await transportEventually(8, { await wire.offsets.count >= 2 }),
                  await wire.offsets.prefix(2) == [1, 4], m.telegramBacklogEpoch == 1, replayed.isEmpty,
                  !(await wire.sent).contains(where: { $0.text.contains("Briglia commands") }),
                  !m.messages.contains(where: { $0.content == "old-owner-text" }) else { throw ExitCode(1) }
            m.stopPolling()
            UpgradeJournal.killPoint(point)
        }
        if killing {
            m.pauseAdmission()
            if point == "wipe-retain" {
                m.upgradeStarting = true
                await m.startPolling()
                guard await transportEventually(3, { gate.hasEntered && m.upgradeCancelFlag.value }) else { throw ExitCode(1) }
                m.upgradeStarting = false
                m.resumeAdmission()
            } else {
                let batch = try await service.getUpdates()
                try await m.retainDuringUpgrade(batch)
                guard await service.confirmedCursor().lastUpdateId == 3 else { throw ExitCode(1) }
                if point == "privacy" {
                    let notices = await wire.sent
                    guard notices.count == 2, notices.allSatisfy({ $0.old && $0.chat == 456 && $0.text.contains("retry /switchbot") })
                    else { throw ExitCode(1) }
                } else {
                    if point == "cutover" {
                        m.pendingBotSwitch = .init(newToken: Self.newBot, botDisplay: "new", code: "123456",
                            discovered: .init(chatId: 789, senderDisplay: "B"))
                    }
                    m.resumeAdmission()
                    await m.startPolling()
                }
            }
            if point == "wipe-retain" || point == "wipe-replay" {
                guard await transportEventually(3, { gate.hasEntered }) else { throw ExitCode(1) }
                var drainedBeforeCommit = false
                ConversationManager.wipeBeforeSecondBackgroundCheckForTesting = { @MainActor in
                    guard m.telegramIngress == 0 else { return }
                    if point == "wipe-replay" { drainedBeforeCommit = m.pendingDocuments.count == 1 }
                    else { drainedBeforeCommit = await service.confirmedCursor().lastUpdateId == 3 }
                }
                let wipe = Task { @MainActor in await m.deleteAllMemory() }
                guard await transportEventually(2, { m.isRestoringMind }), m.telegramBacklogEpoch == 0,
                      m.telegramIngress > 0 else { throw ExitCode(1) }
                gate.release()
                let result = await wipe.value
                guard drainedBeforeCommit, !result.contains(where: { $0.contains("ABORTED") }), m.telegramBacklogEpoch == 1 else { throw ExitCode(1) }
                if point == "wipe-replay" {
                    guard await wire.downloaded, replayed == [1] else { throw ExitCode(1) }
                }
            } else if point == "wipe-own" {
                guard await transportEventually(6, { m.telegramBacklogEpoch == 1 && !m.isRestoringMind && m.telegramIngress == 0 }),
                      replayed == [1] else { throw ExitCode(1) }
            } else if point == "cutover" {
                guard await transportEventually(9, { m.pairedChatId == 789 && m.pendingBotSwitch == nil && !m.botSwitchCutoverInProgress }),
                      replayed == [1, 2, 3], owners == [456, 456, 456],
                      m.messages.contains(where: { $0.content == "old-owner-text" }) else { throw ExitCode(1) }
                let sent = await wire.sent
                guard sent.filter({ $0.old }).count >= 4, sent.allSatisfy({ $0.chat == ($0.old ? 456 : 789) }),
                      sent.contains(where: { $0.old && $0.text.contains("Confirmed") }),
                      sent.contains(where: { $0.old && $0.text.contains("no AI provider is set up") }),
                      sent.contains(where: { $0.old && $0.text.contains("Briglia commands") }),
                      sent.contains(where: { !$0.old && $0.text.contains("Switch complete") }),
                      !sent.contains(where: { !$0.old && $0.text.contains("old-owner") }) else { throw ExitCode(1) }
            }
            m.stopPolling()
        }
        let raw = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        guard !raw.contains(Self.oldBot), !raw.contains(Self.newBot), !raw.contains("old-owner") else { throw ExitCode(1) }
        if point == "privacy" {
            guard await service.retainedHead()?.updateId == 3, await service.confirmedCursor().lastUpdateId == 3,
                  !raw.contains("reply_to_message") else { throw ExitCode(1) }
        } else {
            guard await service.retainedHead() == nil,
                  await service.confirmedCursor().lastUpdateId == (point == "cutover" ? 0 : 3) else { throw ExitCode(1) }
            if point == "cutover" {
                guard m.pairedChatId == 789, raw.contains(TelegramBotService.tokenFingerprint(Self.newBot)) else { throw ExitCode(1) }
            } else {
                guard m.pendingDocuments.isEmpty, !m.messages.contains(where: { $0.content.contains("old-owner") }),
                      !raw.contains("/commands") else { throw ExitCode(1) }
                let files = try FileManager.default.contentsOfDirectory(at: m.documentsDirectory, includingPropertiesForKeys: nil)
                guard !files.contains(where: { (try? Data(contentsOf: $0)) == Data("old-owner-bytes".utf8) }) else { throw ExitCode(1) }
            }
        }
        UpgradeJournal.killPoint(point)
    }

    /// Three launches per profile: die between fsync and rename, wipe,
    /// then inspect again before any startup cleanup can hide a missed file.
    @MainActor func interruptedOffset(_ m: ConversationManager, point: String) async throws {
        let service = m.telegramService
        await service.configure(token: Self.oldBot)
        let root = StoragePaths.dataRoot
        let prefix = ".telegram_offset.json.tmp-"
        let keep = root.appendingPathComponent(prefix + "00000000-0000-0000-0000-000000000000.bak")
        let unrelated = Data("unrelated".utf8)
        let environment = ProcessInfo.processInfo.environment
        if environment["BRIGLIA_UPGRADE_KILL"] != nil {
            let batch = try JSONDecoder().decode(TelegramResponse<[TelegramUpdate]>.self, from: Self.boundaryBatch(point))
            guard let updates = batch.result, updates.count == 3 else { throw ExitCode(1) }
            try await service.retainPaused([updates[0]], through: 1)
            try PrivateStorage.writeAtomically(unrelated, to: keep)
            PrivateStorage.failRenameForTesting = { target in
                guard target == root.appendingPathComponent("telegram_offset.json").standardizedFileURL.path else { return false }
                // A concurrent sweep must leave this writer's sibling alone.
                PrivateStorage.sweep()
                UpgradeJournal.killPoint(point)
                return true
            }
            try await service.retainPaused(Array(updates.dropFirst()), through: 3)
            throw ExitCode(1)
        }
        let fm = FileManager.default
        if environment["BRIGLIA_RECOVERY_PASS"] == "wipe" {
            let names = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(prefix) && $0 != keep.lastPathComponent }
            guard names.count == 1, await service.retainedHead()?.updateId == 1,
                  let copy = HostContractLab.json(root.appendingPathComponent(names[0])),
                  copy["lastUpdateId"] as? Int == 3, (copy["retained"] as? [Any])?.count == 3 else { throw ExitCode(1) }
            let result = await m.deleteAllMemory()
            guard !result.contains(where: { $0.contains("ABORTED") }), m.telegramBacklogEpoch == 1 else { throw ExitCode(1) }
        }
        try await service.requireReadableCursor()
        guard await service.retainedHead() == nil, await service.confirmedCursor().lastUpdateId == 1,
              try Data(contentsOf: keep) == unrelated else { throw ExitCode(1) }
        for file in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            var info = stat()
            guard lstat(file.path, &info) == 0 else { throw ExitCode(1) }
            if info.st_mode & S_IFMT != S_IFREG { continue }
            let bytes = try Data(contentsOf: file)
            guard bytes.range(of: Data("old-owner".utf8)) == nil, bytes.range(of: Data("/commands".utf8)) == nil,
                  !file.lastPathComponent.hasPrefix(prefix) || file.lastPathComponent == keep.lastPathComponent
            else { throw ExitCode(1) }
        }
        if environment["BRIGLIA_RECOVERY_PASS"] == nil {
            let orphan = root.appendingPathComponent(prefix + UUID().uuidString)
            try PrivateStorage.writeAtomically(unrelated, to: orphan)
            PrivateStorage.sweep(apply: false)
            guard try Data(contentsOf: orphan) == unrelated else { throw ExitCode(1) }
            PrivateStorage.sweep()
            guard case .absent = HostFiles.read(orphan), try Data(contentsOf: keep) == unrelated else { throw ExitCode(1) }
        }
    }

    func extraWipeParent(_ point: String, killing: Bool) throws {
        let store = UpgradeIntentStore.live
        if killing {
            try registerExtra()
            let epoch = try store.startup(now: Self.instant).epoch
            _ = try store.admit(now: Self.instant, generation: epoch.generation, id: epoch.issue(now: Self.instant),
                                authority: .terminal, token: nil)
        }
        let roots = [store.root.appendingPathComponent("upgrade").path]
        let before = HostContractLab.treeFingerprint(roots)
        var env = ProcessInfo.processInfo.environment
        env[AssistantProfile.experimentalKey] = "1"
        env["BRIGLIA_TEST_EXTRA_TIME"] = String(Self.instant)
        let child = HostContractLab.run([HostContractLab.selfPath, "--profile", "work", "__upgrade-intent-selftest", "--child"],
                                        environment: env, timeout: 10)
        guard child.status == (killing ? 91 : 0), !before.isEmpty, HostContractLab.treeFingerprint(roots) == before,
              store.read(now: Self.instant).value?.active != nil else { throw ExitCode(1) }
        UpgradeJournal.killPoint(point)
    }

    @MainActor func extraWipe(_ m: ConversationManager, point: String) async throws {
        let service = m.telegramService
        await service.configure(token: Self.oldBot)
        if ProcessInfo.processInfo.environment["BRIGLIA_UPGRADE_KILL"] != nil {
            let updates = try JSONDecoder().decode(TelegramResponse<[TelegramUpdate]>.self, from: Self.boundaryBatch(point))
            try await service.retainPaused(updates.result!, through: 3)
            TelegramBotService.failBacklogClearForTesting = point == "extra-wipe-failed"
            let result = await m.deleteAllMemory()
            guard point == "extra-wipe-failed", result.contains(where: { $0.contains("ABORTED") }),
                  case .value = HostFiles.read(ExtraBacklogWipe.marker), await service.retainedHead() == nil,
                  (try? await service.requireReadableCursor()) == nil else { throw ExitCode(1) }
            UpgradeJournal.killPoint(point)
        }
        try await service.requireReadableCursor()
        let file = StoragePaths.dataRoot.appendingPathComponent("telegram_offset.json")
        guard await service.retainedHead() == nil, await service.confirmedCursor().lastUpdateId == 3,
              case .absent = HostFiles.read(ExtraBacklogWipe.marker),
              !String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("old-owner") else { throw ExitCode(1) }
    }
}

extension UpgradeIntentSelftest {
    @MainActor func handoverBatchCheck(_ log: HostCheckLog) async throws {
        let manager = ConversationManager()
        HostQuit.shared.resetForTesting()
        let service = manager.telegramService
        let gate = LifeGate()
        let channel = SVRecordingChannel(kind: .telegram)
        manager.pairedChatId = 456
        manager._svRegisterChannel(channel)
        await service.configure(token: Self.oldBot)
        let wire = try BoundaryWire("handover", gate: gate)
        TelegramBotService.transportOverrideForTesting = { try await wire.answer($0) }
        defer {
            channel.release(call: 1)
            TelegramBotService.transportOverrideForTesting = nil
            HostQuit.shared.resetForTesting()
            manager.resumeAdmission()
        }
        manager._svSetLastUserAddress(.init(kind: .telegram, chatId: "456"))
        channel.hold(call: 1)
        let request = HostQuit.Request(attempt: "batch", seq: 1, instanceID: HostContext.instanceID,
                                       stop: false, confirmed: false)
        // The polling loop drops upgradePollingProducers during getUpdates,
        // but owns telegramIngress through the cursor/backlog replacement.
        manager.telegramIngress += 1
        let decision = Task { @MainActor in await HostQuit.shared.updateHandover(request, manager: manager) }
        let paused = await transportEventually(3) { manager.admissionPaused }
        let batch = try await service.getUpdates()
        let retaining = Task { @MainActor in
            defer { manager.telegramIngress -= 1 }
            try await manager.retainDuringUpgrade(batch)
        }
        let held = await transportEventually(3) { channel.hasStarted(call: 1) }
        await transportPause(0.15)
        log.check("update handover waits for mixed batch and control reply", paused && held && !HostQuit.shared.accepted
                  && manager.telegramIngress > 0)
        channel.release(call: 1)
        try await retaining.value
        let answer = await decision.value
        let reopened = TelegramBotService()
        await reopened.configure(token: Self.oldBot)
        let cursor = await reopened.confirmedCursor()
        let first = await reopened.retainedHead()
        await reopened.confirmProcessed(updateId: 1)
        let last = await reopened.retainedHead()
        log.check("handover drains ordered backlog with control consumed once",
                  answer == .accepted && cursor.lastUpdateId == 3 && first?.updateId == 1 && last?.updateId == 3
                  && channel.delivered.count == 1 && manager.telegramIngress == 0)
    }
}
