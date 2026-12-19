import Foundation

/// A competing descriptor acquired by the scripted server before replying.
private final class RoomContender: @unchecked Sendable {
    private let mutex = NSLock()
    private var held: ProfileFileLock?
    private var waiting: UUID?

    func acquire(_ url: URL) {
        mutex.withLock {
            guard held == nil, case .acquired(let lock) = ProfileFileLock.take(url) else { return }
            held = lock
        }
    }

    func observed(_ run: UUID) { mutex.withLock { waiting = run } }
    func blocked(_ run: UUID) -> Bool { mutex.withLock { held != nil && waiting == run } }

    @discardableResult
    func release() -> Bool {
        mutex.withLock {
            guard let held else { return false }
            held.release()
            self.held = nil
            return true
        }
    }
}

extension MidturnHarness {
    func roomContention(_ root: URL) async throws {
        let prior = RoomTool.currentForTesting
        defer { RoomTool.currentForTesting = prior }
        try await drainUnderPrivateLock(AssistantRoomSelftest.Fixture(root.appendingPathComponent("drain")))
        for restore in [false, true] {
            let fixture = try AssistantRoomSelftest.Fixture(root.appendingPathComponent("settle-\(restore)"))
            try await answerUnderPrivateLock(fixture, restore: restore)
        }
        try await stopWaitingRoomSend(AssistantRoomSelftest.Fixture(root.appendingPathComponent("send")))
        for transferred in [false, true] {
            let fixture = try AssistantRoomSelftest.Fixture(root.appendingPathComponent("hold-\(transferred)"))
            try await stopPendingRoomWake(fixture, transferred: transferred)
        }
        try await roomStopWriteFailure(AssistantRoomSelftest.Fixture(root.appendingPathComponent("write")))
    }

    private func drainUnderPrivateLock(_ fixture: AssistantRoomSelftest.Fixture) async throws {
        let receiver = try fixture.open(3), sender = try fixture.open(0)
        RoomTool.currentForTesting = receiver
        let manager = await roundFresh()
        try PrivateStorage.ensureDirectory(receiver.dataRoot)
        let lockURL = receiver.dataRoot.appendingPathComponent("room-delivery.lock")
        let contender = RoomContender()
        defer {
            contender.release()
            manager._testSetPolling(false)
        }
        let fyi = try sender.send(to: ["Dune"], text: "DEFER_FYI", wake: false, key: "fyi")
        let wake = try sender.send(to: ["Dune"], text: "DEFER_WAKE", wake: true, key: "wake")
        let expected = [fyi.id, wake.id]
        server.script([Self.chatText("[SKIP]")])
        manager._testSetPolling(true)
        contender.acquire(lockURL)
        // Time only the synchronous drain. Keep the competing descriptor
        // until after the mailbox check, even if the old ten-second wait returns.
        let start = ContinuousClock.now
        manager._testDrainAmbient()
        let elapsed = start.duration(to: .now)
        try check("idle drain defers promptly with all mail pending under private lock",
                  elapsed < .seconds(5) && !manager._testIsActive && requestBodies().isEmpty &&
                  manager.committedMessages.isEmpty && receiver.pending().messages.map(\.id) == expected)
        guard contender.release() else { throw AssistantRoom.Failure.busy }
        manager._testDrainAmbient()
        let idle = await manager._testAwaitIdle()
        manager._testDrainAmbient()
        try check("idle drain delivers the deferred batch once after private lock release",
                  idle && !manager._testIsActive && requestBodies().count == 1 &&
                  manager.committedMessages.compactMap(\.roomDelivery).flatMap(\.rows).map(\.id) == expected &&
                  receiver.pending().messages.isEmpty && receiver.takeDelivery(at: .turn) == nil)
        manager._testSetPolling(false)

        for point in [AssistantRoom.DeliveryPoint.turn, .round] {
            let sent = try sender.send(to: ["Dune"], text: "DEFER_\(point)", wake: point == .round, key: "\(point)")
            contender.acquire(lockURL)
            let before = ContinuousClock.now
            var busy = false
            do { _ = try receiver.takeDelivery(at: point) }
            catch AssistantRoom.Failure.busy { busy = true }
            let duration = before.duration(to: .now)
            try check("\(point) delivery returns busy promptly with mail pending under private lock",
                      busy && duration < .seconds(5) && receiver.pending().messages.map(\.id) == [sent.id])
            guard contender.release(), let batch = try receiver.takeDelivery(at: point) else {
                throw AssistantRoom.Failure.damaged
            }
            try receiver.finishDelivery(batch)
            try check("\(point) delivers deferred mail once after private lock release",
                      batch.rows.map(\.id) == [sent.id] && receiver.pending().messages.isEmpty &&
                      receiver.takeDelivery(at: point) == nil)
        }
    }

    private func answerUnderPrivateLock(_ fixture: AssistantRoomSelftest.Fixture, restore: Bool) async throws {
        let receiver = try fixture.open(3)
        RoomTool.currentForTesting = receiver
        let manager = await roundFresh()
        let empty = try receiver.backup()
        let sent = try fixture.open(0).send(to: ["Dune"], text: "PRIVATE_ONCE", wake: true, key: "once")
        let lockURL = receiver.dataRoot.appendingPathComponent("room-delivery.lock")
        let journal = receiver.historyRoot.appendingPathComponent("delivery.json")
        let contender = RoomContender()
        let prior = server.requestObserver
        let final = ConversationManager.beforeFinalDeliveryForTesting
        defer {
            server.requestObserver = prior
            ConversationManager.beforeFinalDeliveryForTesting = final
            contender.release()
            manager._testSetPolling(false)
        }
        let history = manager.conversationFileURL
        var atOutcome: [Data]?
        func snapshot() throws -> [Data] {
            let names = try AssistantRoom.Disk.names(receiver.historyRoot).filter { $0.hasPrefix("settled-") }
            guard names.count == 1 else { throw AssistantRoom.Failure.damaged }
            return try [history, journal, receiver.historyRoot.appendingPathComponent(names[0])].map { try Data(contentsOf: $0) }
        }
        var answered = false
        server.requestObserver = { _ in contender.acquire(lockURL) }
        ConversationManager.beforeFinalDeliveryForTesting = {
            ConversationManager.beforeFinalDeliveryForTesting = nil
            atOutcome = try? snapshot()
            answered = manager.roomInFlight == nil && manager.committedMessages.last?.content == "[SKIP]" &&
                manager.committedMessages.compactMap(\.roomDelivery).flatMap(\.rows).map(\.id) == [sent.id]
        }
        manager._testSetPolling(true)
        server.script([Self.chatText("[SKIP]")])
        manager._testDrainAmbient()
        let idle = await manager._testAwaitIdle()
        manager._testSetPolling(false)
        server.requestObserver = prior
        let after = try snapshot()
        let contended = contender.release()
        check("private lock through durable answer and teardown leaves the original retry on disk",
              contended && idle && answered && requestBodies().count == 1 && after == atOutcome &&
              String(decoding: after[1], as: UTF8.self).contains("PRIVATE_ONCE"))

        // Reopen the exact bytes present at the outcome save, before any
        // private cleanup. Exercise replacement of participant memory too.
        let reopened = try fixture.open(3)
        RoomTool.currentForTesting = reopened
        if restore { try reopened.restore(empty) }
        let next = await restart()
        next._testSetPolling(true)
        defer { next._testSetPolling(false) }
        next._testStartupPasses()
        next._testDrainAmbient()
        let replayed = next._testIsActive
        _ = await next._testAwaitIdle()
        try check("private receipt prevents another request after restart (memory replacement \(restore))",
                  !replayed && requestBodies().count == 1 && next._testMessages.last?.content == "[SKIP]" &&
                  reopened.takeDelivery(at: .turn) == nil)
    }

    /// Wait for a specific event. The deadline only fails a missing event.
    private func roomEvent(_ reached: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !reached() && ContinuousClock.now < deadline { await Task.yield() }
        return reached()
    }

    private func stopWaitingRoomSend(_ fixture: AssistantRoomSelftest.Fixture) async throws {
        let me = try fixture.open(3), peer = try fixture.open(0)
        RoomTool.currentForTesting = me
        let manager = await roundFresh()
        let lockURL = me.disk.root.appendingPathComponent("room.lock")
        let contender = RoomContender()
        let prior = server.requestObserver
        defer {
            server.requestObserver = prior
            contender.release()
            AssistantRoom.Disk.sendContentionForTesting = nil
            ConversationManager.stopCutoffInterleaveForTesting = nil
            ConversationManager.roundDeliveryInterleaveForTesting = nil
            StopMarkerStore.faultForTesting = nil
            manager._testSetPolling(false)
        }
        // Create the shared lock inode before the response reaches the executor.
        _ = try me.read()
        server.requestObserver = { _ in contender.acquire(lockURL) }
        AssistantRoom.Disk.sendContentionForTesting = { contender.observed($0) }
        let call = tools([(id: "waiting", name: "room", args: [
            "action": "send", "to": ["Aster"], "text": "WAITING_SEND", "wake": true
        ])], responses: false)
        server.script([call, Self.chatText("finished")])
        manager._testSetPolling(true)
        manager._testStartTurn(for: user("send to Aster"))
        guard let run = manager.activeRunId, let task = manager.activeProcessingTask,
              await roomEvent({ contender.blocked(run) }) else { throw AssistantRoom.Failure.busy }
        server.requestObserver = prior
        var batchReturned = false
        var beforeCancel = false
        var savingIntent = false
        onceAt("after-reads") {
            batchReturned = true
            _ = await self.roomEvent { task.isCancelled }
        }
        StopMarkerStore.faultForTesting = { stage in
            if stage == "append" { savingIntent = !task.isCancelled }
        }
        // Let the sender win room.lock while the real stop is suspended
        // before writing intent. Its entire tool batch must return first.
        ConversationManager.stopCutoffInterleaveForTesting = {
            ConversationManager.stopCutoffInterleaveForTesting = nil
            guard contender.release() else { return }
            let returned = await self.roomEvent { batchReturned }
            beforeCancel = returned && !task.isCancelled
        }
        await manager._testStop()
        await task.value
        StopMarkerStore.faultForTesting = nil
        AssistantRoom.Disk.sendContentionForTesting = nil
        ConversationManager.roundDeliveryInterleaveForTesting = nil
        try check("stop revokes a waiting real send before cancellation and saves intent first",
                  beforeCancel && savingIntent && task.isCancelled && me.read().latest == 0 &&
                  peer.pending().messages.isEmpty && me.history().isEmpty &&
                  AssistantRoom.Disk.names(me.disk.keys(me.owner)).isEmpty)
        server.script([call, Self.chatText("sent")])
        manager._testStartTurn(for: user("send to Aster now"))
        _ = await manager._testAwaitIdle()
        try check("a fresh run may send and wake after stop",
                  me.read().latest == 1 && peer.pending().messages.map(\.text) == ["WAITING_SEND"] &&
                  peer.pending().hasWake && manager.committedMessages.last?.content == "sent")
    }

    private func stopPendingRoomWake(_ fixture: AssistantRoomSelftest.Fixture, transferred: Bool) async throws {
        let me = try fixture.open(3), peer = try fixture.open(0)
        RoomTool.currentForTesting = me
        let manager = await roundFresh()
        manager._testSetPolling(true)
        defer {
            ConversationManager.historyWriteFaultForTesting = nil
            manager._testSetPolling(false)
        }
        let fyi = try peer.send(to: ["Dune"], text: "WAITING_FYI", wake: false, key: "later")
        let old = try peer.send(to: ["Dune"], text: "EARLIER_WAKE", wake: true, key: "earlier")
        if transferred {
            ConversationManager.historyWriteFaultForTesting = { throw AssistantRoom.Failure.damaged }
            manager._testDrainAmbient()
            ConversationManager.historyWriteFaultForTesting = nil
            try check("failed chat save leaves a private batch before stop",
                      !manager._testIsActive && me.pending().messages.isEmpty && manager.committedMessages.isEmpty)
        }
        let url = me.disk.root.appendingPathComponent("room.lock")
        guard case .acquired(let lock) = ProfileFileLock.take(url) else { throw AssistantRoom.Failure.busy }
        defer { lock.release() }
        await manager._testStop()
        manager._testDrainAmbient()
        manager._testSetPolling(false)
        lock.release()
        check("shared contention alone needs no room stop warning",
              !manager._testIsActive && manager.maintenanceNotice?.contains("room stop") != true)
        let reopened = try fixture.open(3)
        RoomTool.currentForTesting = reopened
        // In one case the new message is already waiting before recovery.
        // A cutoff deferred until the first successful lock would lose it.
        func sendFresh() throws -> UUID {
            try peer.send(to: ["Dune"], text: "LATER_WAKE", wake: true, key: "later-wake").id
        }
        let early = transferred ? try sendFresh() : nil
        let next = await restart()
        next._testSetPolling(true)
        defer { next._testSetPolling(false) }
        server.script([Self.chatText("[SKIP]"), Self.chatText("continued")])
        next._testStartupPasses()
        if early == nil {
            next._testDrainAmbient()
            check("pre-stop work cannot restart", !next._testIsActive && requestBodies().isEmpty)
        }
        let fresh = try early ?? sendFresh()
        next._testDrainAmbient()
        _ = await next._testAwaitIdle()
        let rows = next.committedMessages.compactMap(\.roomDelivery).flatMap(\.rows)
        check("fresh wake still starts once with the held backlog",
              requestBodies().count == 1 && rows.map(\.id) == [fyi.id, old.id, fresh])
        let later = try peer.send(to: ["Dune"], text: "NORMAL_FYI", wake: false, key: "normal")
        next._testDrainAmbient()
        check("ordinary FYI still waits for a natural turn", !next._testIsActive && requestBodies().count == 1)
        next._testStartTurn(for: user("continue"))
        _ = await next._testAwaitIdle()
        try check("natural turn takes the new FYI exactly once",
                  requestBodies().count == 2 && reopened.pending().messages.isEmpty &&
                  next.committedMessages.compactMap(\.roomDelivery).flatMap(\.rows).map(\.id) ==
                    [fyi.id, old.id, fresh, later.id])
    }

    private func roomStopWriteFailure(_ fixture: AssistantRoomSelftest.Fixture) async throws {
        let me = try fixture.open(3)
        RoomTool.currentForTesting = me
        let manager = await roundFresh()
        _ = try fixture.open(0).send(to: ["Dune"], text: "pending", wake: true, key: "pending")
        let prior = PrivateStorage.failRenameForTesting
        defer { PrivateStorage.failRenameForTesting = prior }
        PrivateStorage.failRenameForTesting = { $0.hasSuffix("/held-wakes.json") }
        await manager._testStop()
        try check("a real cutoff write failure still warns and retains mail",
                  manager.maintenanceNotice?.contains("room stop") == true && me.pending().hasWake)
    }
}
