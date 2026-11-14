import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A write can fail AFTER it replaced the file (the directory barrier comes
/// after the rename). With the carrier rule on, the core therefore takes a
/// rejected item back out on disk as well and decides the outcome by reading
/// the store's file back: `.notSaved` only when the file does not hold the
/// item, `.saveUncertain` when it does or cannot be read. These rows inject
/// the failure after the replacement, make the rollback succeed or fail, and
/// follow the item across a restart.
extension MidturnHarness {

    /// A fault that fires once.
    final class InboundOneShot: @unchecked Sendable {
        private var armed = true
        var also: (() -> Void)?
        func fire() throws {
            guard armed else { return }
            armed = false
            also?()
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func inboundStoredHistoryIds() -> Set<UUID>? { ConversationManager.storedMessageIds(at: inboundHistoryURL) }
    func inboundStoredQueueIds() -> Set<UUID>? { ConversationManager.storedMessageIds(at: inboundQueueURL) }

    func inboundClearFaults() {
        ConversationManager.historyWriteFaultForTesting = nil
        ConversationManager.historyPostWriteFaultForTesting = nil
        ConversationManager.heldQueueWriteFaultForTesting = false
        ConversationManager.heldQueuePostWriteFaultForTesting = nil
    }

    // MARK: uncertain — idle path (the history file)

    func inboundUncertainIdleSection() async throws {
        let origin = Self.inboundOrigin
        defer { inboundClearFaults() }
        // IU1: the save fails after replacing the file; the rollback save works.
        do {
            let manager = await freshManager(history: [user("IU1 earlier exchange")])
            server.script([Self.chatText("must not run")])
            let fault = InboundOneShot()
            ConversationManager.historyPostWriteFaultForTesting = { try fault.fire() }
            let log = InboundTransportLog()
            let item = InboundItem(content: "IU1 written, then reported failed", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: log.transport())
            inboundClearFaults()
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IU1a save failed after the file was replaced, rollback saved: notSaved, the transport told once, nothing starts",
                  outcome == .notSaved && log.events == ["notDurablyAccepted"] && !manager._testIsActive
                    && server.completeRequests.isEmpty, "\(outcome) \(log.events)")
            check("IU1b the item is out of memory AND out of the file the failed write had replaced",
                  !manager._testMessages.contains { $0.id == item.message.id }
                    && inboundStoredHistoryIds()?.contains(item.message.id) == false
                    && inboundStoredHistoryIds()?.count == 1)
            let next = await restart()
            next._testStartupPasses()
            _ = await next._testAwaitIdle(timeout: 3)
            check("IU1c after a restart the rejected item is nowhere and nothing runs",
                  !next._testMessages.contains { $0.id == item.message.id } && next._testQueue.isEmpty
                    && server.completeRequests.isEmpty)
        }
        // IU2: the save fails after replacing the file and the rollback save
        // fails before touching it: the file still holds the item.
        do {
            let manager = await freshManager(history: [user("IU2 earlier exchange")])
            server.script([Self.chatText("must not run")])
            let fault = InboundOneShot()
            fault.also = { ConversationManager.historyWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) } }
            ConversationManager.historyPostWriteFaultForTesting = { try fault.fire() }
            let log = InboundTransportLog()
            let item = InboundItem(content: "IU2 on disk although reported failed", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: log.transport())
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IU2a save failed after the file was replaced, rollback failed: saveUncertain, never notSaved",
                  outcome == .saveUncertain && log.events == ["notDurablyAccepted"], "\(outcome) \(log.events)")
            check("IU2b uncertain: nothing starts and the item is out of memory, while the file does hold it",
                  !manager._testIsActive && server.completeRequests.isEmpty
                    && !manager._testMessages.contains { $0.id == item.message.id }
                    && inboundStoredHistoryIds()?.contains(item.message.id) == true)
            // Same process, storage works again: the next save of the store
            // drops the uncertain copy; the item, sent again after a lookup
            // found it absent, is accepted once.
            inboundClearFaults()
            server.clear()
            server.script([Self.chatText("IU2 other answered"), Self.chatText("IU2 answered once")])
            let other = InboundItem(content: "IU2 another message", origin: origin, requireSavedCarrier: true)
            let otherOutcome = await manager.acceptInbound(other, via: InboundTransportLog().transport())
            _ = await manager._testAwaitIdle()
            check("IU2c the next save of the store drops the uncertain copy from the file",
                  otherOutcome == .startedTurn(saved: true) && inboundStoredHistoryIds()?.contains(item.message.id) == false)
            let again = await manager.acceptInbound(item, via: InboundTransportLog().transport())
            _ = await manager._testAwaitIdle()
            check("IU2d looked up absent and sent again: accepted, one copy in the file, one request for it",
                  again == .startedTurn(saved: true)
                    && inboundSavedHistory().filter { $0.id == item.message.id }.count == 1
                    && server.completeRequests.count == 2, "requests \(server.completeRequests.count)")
        }
        // IU3: the same uncertain state, then a restart before any rewrite.
        do {
            let manager = await freshManager(history: [user("IU3 earlier exchange")])
            let fault = InboundOneShot()
            fault.also = { ConversationManager.historyWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) } }
            ConversationManager.historyPostWriteFaultForTesting = { try fault.fire() }
            let item = InboundItem(content: "IU3 on disk, then a restart", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: InboundTransportLog().transport())
            inboundClearFaults()
            server.clear()
            server.script([Self.chatText("must not run")])
            let next = await restart()
            next._testStartupPasses()
            _ = await next._testAwaitIdle(timeout: 3)
            check("IU3a uncertain, then a restart: the stored copy loads once, under the item's own id (the lookup finds it)",
                  outcome == .saveUncertain && next._testMessages.filter { $0.id == item.message.id }.count == 1)
            check("IU3b the restart starts no turn for it by itself", server.completeRequests.isEmpty && !next._testIsActive)
            // A blind resend after the restart: the stored copy is the item.
            let again = await next.acceptInbound(item, via: InboundTransportLog().transport())
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IU3c sent again blind after the restart: alreadyStored — no second copy, no turn",
                  again == .alreadyStored && next._testMessages.filter { $0.id == item.message.id }.count == 1
                    && server.completeRequests.isEmpty && !next._testIsActive, "\(again)")
        }
        // IU4: the history file cannot be read back at all.
        do {
            let manager = await freshManager()
            try inboundBreakHistory()
            defer { inboundRepairHistory() }
            server.script([Self.chatText("must not run")])
            let log = InboundTransportLog()
            let item = InboundItem(content: "IU4 the store cannot be read back", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: log.transport())
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IU4 a store that cannot be read back is never read as absent: saveUncertain, nothing starts",
                  outcome == .saveUncertain && log.events == ["notDurablyAccepted"] && inboundStoredHistoryIds() == nil
                    && !manager._testIsActive && server.completeRequests.isEmpty
                    && !manager._testMessages.contains { $0.id == item.message.id }, "\(outcome)")
        }
    }

    // MARK: uncertain — busy path (the queue file)

    func inboundUncertainBusySection() async throws {
        let origin = Self.inboundOrigin
        defer { inboundClearFaults() }
        // IU5: the queue write fails after replacing the file; the rollback
        // write works.
        do {
            let manager = await freshManager(history: [user("IU5 earlier exchange")])
            manager._testSetActiveRunPlaceholder(true)
            let earlier = InboundItem(content: "IU5 earlier, safely queued", origin: origin, requireSavedCarrier: true)
            _ = await manager.acceptInbound(earlier, via: InboundTransportLog().transport())
            let fault = InboundOneShot()
            ConversationManager.heldQueuePostWriteFaultForTesting = { try fault.fire() }
            let log = InboundTransportLog()
            let item = InboundItem(content: "IU5 written to the queue, then reported failed", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: log.transport())
            inboundClearFaults()
            check("IU5a queue write failed after the file was replaced, rollback written: notSaved, told once, never 'queued'",
                  outcome == .notSaved && log.events == ["notDurablyAccepted"], "\(outcome) \(log.events)")
            check("IU5b the item is out of the queue AND out of the queue file; the earlier message is in both",
                  manager._testQueue.map(\.id) == [earlier.message.id] && inboundStoredQueueIds() == [earlier.message.id]
                    && manager.midTurnGeneration[item.message.id] == nil)
            manager._testSetActiveRunPlaceholder(false)
            server.clear()
            server.script([Self.chatText("IU5 recovered answer")])
            let next = await restart()
            next._testStartupPasses()
            _ = await next._testAwaitIdle()
            let bodies = requestBodies().joined()
            check("IU5c after a restart only the earlier message is recovered; the rejected item is never consumed",
                  bodies.contains("IU5 earlier, safely queued") && !bodies.contains("IU5 written to the queue")
                    && !next._testMessages.contains { $0.id == item.message.id })
        }
        // IU6: the queue write fails after replacing the file and the
        // rollback write fails before touching it (the reviewed reproduction).
        do {
            let manager = await freshManager(history: [user("IU6 earlier exchange")])
            manager._testSetActiveRunPlaceholder(true)
            let earlier = InboundItem(content: "IU6 earlier, safely queued", origin: origin, requireSavedCarrier: true)
            _ = await manager.acceptInbound(earlier, via: InboundTransportLog().transport())
            let fault = InboundOneShot()
            fault.also = { ConversationManager.heldQueueWriteFaultForTesting = true }
            ConversationManager.heldQueuePostWriteFaultForTesting = { try fault.fire() }
            let log = InboundTransportLog()
            let item = InboundItem(content: "IU6 in the queue file although reported failed", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: log.transport())
            check("IU6a queue write failed after the file was replaced, rollback failed: saveUncertain, never notSaved",
                  outcome == .saveUncertain && log.events == ["notDurablyAccepted"], "\(outcome) \(log.events)")
            check("IU6b uncertain: out of the queue in memory, no wake, while the queue file holds both",
                  manager._testQueue.map(\.id) == [earlier.message.id] && manager.midTurnGeneration[item.message.id] == nil
                    && inboundStoredQueueIds() == [earlier.message.id, item.message.id])
            // Same process, storage works again: the next queue write drops
            // the uncertain copy; sent again, the item is queued once.
            inboundClearFaults()
            let other = InboundItem(content: "IU6 another message", origin: origin, requireSavedCarrier: true)
            let otherOutcome = await manager.acceptInbound(other, via: InboundTransportLog().transport())
            check("IU6c the next queue write drops the uncertain copy from the file",
                  otherOutcome == .queuedForRunningTurn(saved: true)
                    && inboundStoredQueueIds() == [earlier.message.id, other.message.id])
            let again = await manager.acceptInbound(item, via: InboundTransportLog().transport())
            check("IU6d looked up absent and sent again: queued once, in memory and in the file",
                  again == .queuedForRunningTurn(saved: true)
                    && manager._testQueue.filter { $0.id == item.message.id }.count == 1
                    && queuedIds(manager).filter { $0 == item.message.id }.count == 1)
            manager._testSetActiveRunPlaceholder(false)
        }
        // IU7: the same uncertain state, then a restart before any rewrite:
        // recovery takes the stored copy like any queued message, once.
        do {
            let manager = await freshManager(history: [user("IU7 earlier exchange")])
            manager._testSetActiveRunPlaceholder(true)
            let earlier = InboundItem(content: "IU7 earlier, safely queued", origin: origin, requireSavedCarrier: true)
            _ = await manager.acceptInbound(earlier, via: InboundTransportLog().transport())
            let fault = InboundOneShot()
            fault.also = { ConversationManager.heldQueueWriteFaultForTesting = true }
            ConversationManager.heldQueuePostWriteFaultForTesting = { try fault.fire() }
            let item = InboundItem(content: "IU7 in the queue file, then a restart", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: InboundTransportLog().transport())
            inboundClearFaults()
            manager._testSetActiveRunPlaceholder(false)
            server.clear()
            server.script([Self.chatText("IU7 recovered answer")])
            let next = await restart()
            next._testStartupPasses()
            _ = await next._testAwaitIdle()
            check("IU7a uncertain, then a restart: the caller was told saveUncertain, and recovery finds the stored copy",
                  outcome == .saveUncertain && requestBodies().joined().contains("IU7 in the queue file, then a restart"))
            check("IU7b the recovered item is in history exactly once, under its own id (the lookup finds it), in one turn",
                  next._testMessages.filter { $0.id == item.message.id }.count == 1
                    && inboundSavedHistory().filter { $0.id == item.message.id }.count == 1
                    && server.completeRequests.count == 1 && next._testQueue.isEmpty,
                  "requests \(server.completeRequests.count)")
            let again = await next.acceptInbound(item, via: InboundTransportLog().transport())
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IU7c sent again blind after the restart: alreadyStored — not answered a second time",
                  again == .alreadyStored && next._testMessages.filter { $0.id == item.message.id }.count == 1
                    && server.completeRequests.count == 1 && next._testQueue.isEmpty, "\(again)")
        }
    }

    // MARK: uncertain — an empty queue whose file cannot be removed

    /// IU10: the only queued item is rejected after its write replaced the
    /// file. The rollback of an empty queue removes the file and reports
    /// success without checking; here the removal fails. The read-back must
    /// decide: the file still holds the item → saveUncertain. Skipped as
    /// root, where a read-only directory does not stop the removal.
    func inboundUncertainEmptyQueueSection() async throws {
        defer { inboundClearFaults() }
        guard geteuid() != 0 else {
            print("– IU10 skipped as root (a read-only directory does not stop a removal)")
            return
        }
        let manager = await freshManager(history: [user("IU10 earlier exchange")])
        manager._testSetActiveRunPlaceholder(true)
        let directory = StoragePaths.dataRoot.path
        let fault = InboundOneShot()
        fault.also = { chmod(directory, 0o500) }
        ConversationManager.heldQueuePostWriteFaultForTesting = { try fault.fire() }
        let log = InboundTransportLog()
        let item = InboundItem(content: "IU10 the only queued item, rejected", origin: Self.inboundOrigin, requireSavedCarrier: true)
        let outcome = await manager.acceptInbound(item, via: log.transport())
        chmod(directory, 0o700)
        inboundClearFaults()
        check("IU10 the queue file could not be removed although the rollback reported success: saveUncertain, read from the file",
              outcome == .saveUncertain && log.events == ["notDurablyAccepted"] && manager._testQueue.isEmpty
                && inboundStoredQueueIds() == [item.message.id], "\(outcome) \(String(describing: inboundStoredQueueIds()))")
        manager._testSetActiveRunPlaceholder(false)
        try? FileManager.default.removeItem(at: inboundQueueURL)
    }

    // MARK: uncertain — the hold path (history unreadable, the queue file)

    func inboundUncertainHeldSection() async throws {
        let origin = Self.inboundOrigin
        defer { inboundClearFaults() }
        // IU8: rule on, the hold write fails after replacing the file and the
        // hold's own rollback write fails before touching it.
        do {
            let (manager, _, _, _) = try await unreadableWithInterruptedTurn()
            server.clear()
            server.script([Self.chatText("must not run")])
            let first = InboundItem(content: "IU8 first, safely held", origin: origin, requireSavedCarrier: true)
            let held = await manager.acceptInbound(first, via: InboundTransportLog().transport())
            let fault = InboundOneShot()
            fault.also = { ConversationManager.heldQueueWriteFaultForTesting = true }
            ConversationManager.heldQueuePostWriteFaultForTesting = { try fault.fire() }
            let log = InboundTransportLog()
            let item = InboundItem(content: "IU8 in the held file although reported failed", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: log.transport())
            inboundClearFaults()
            check("IU8a hold write failed after the file was replaced, rollback failed: saveUncertain, never notSaved",
                  held == .heldUntilHistoryLoads && outcome == .saveUncertain && log.events == ["notDurablyAccepted"],
                  "\(outcome) \(log.events)")
            check("IU8b uncertain: not held in memory, no request, while the held file has both",
                  manager._testQueue.map(\.id) == [first.message.id] && server.completeRequests.isEmpty
                    && inboundStoredQueueIds() == [first.message.id, item.message.id])
            // The third thing that can happen to an uncertain copy: while
            // history is unreadable the next hold reads the queue file
            // first, so the copy comes back into the held queue (it is not
            // dropped by that write). The caller was told saveUncertain; a
            // resend then finds it stored.
            let later = InboundItem(content: "IU8 a later message, held", origin: origin, requireSavedCarrier: true)
            let laterOutcome = await manager.acceptInbound(later, via: InboundTransportLog().transport())
            check("IU8c the next hold reads the file first: the uncertain copy is back in the held queue, once, in file order",
                  laterOutcome == .heldUntilHistoryLoads
                    && manager._testQueue.map(\.id) == [first.message.id, item.message.id, later.message.id]
                    && queuedIds(manager) == [first.message.id, item.message.id, later.message.id])
            let again = await manager.acceptInbound(item, via: InboundTransportLog().transport())
            check("IU8d sent again after that: alreadyStored, still one copy, no request",
                  again == .alreadyStored && manager._testQueue.filter { $0.id == item.message.id }.count == 1
                    && server.completeRequests.isEmpty, "\(again)")
        }
        // IU9: rule on, the hold write fails after replacing the file and the
        // hold's own rollback works: read back absent → notSaved.
        do {
            let (manager, _, _, _) = try await unreadableWithInterruptedTurn()
            server.clear()
            let first = InboundItem(content: "IU9 first, safely held", origin: origin, requireSavedCarrier: true)
            _ = await manager.acceptInbound(first, via: InboundTransportLog().transport())
            let fault = InboundOneShot()
            ConversationManager.heldQueuePostWriteFaultForTesting = { try fault.fire() }
            let item = InboundItem(content: "IU9 rolled back by the hold", origin: origin, requireSavedCarrier: true)
            let outcome = await manager.acceptInbound(item, via: InboundTransportLog().transport())
            inboundClearFaults()
            check("IU9 hold write failed after the file was replaced, the hold rolled it back: notSaved, the file has only the first",
                  outcome == .notSaved && inboundStoredQueueIds() == [first.message.id]
                    && manager._testQueue.map(\.id) == [first.message.id], "\(outcome)")
        }
    }
}
