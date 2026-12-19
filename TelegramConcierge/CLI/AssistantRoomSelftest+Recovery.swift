import Foundation
import Dispatch

extension AssistantRoomSelftest {
    func badgeRecovery(_ f: Fixture) throws {
        let a = try f.open(0), c = try f.open(2)
        _ = try a.send(to: ["Birch"], text: "evict", wake: false, key: "first")
        _ = try a.send(to: ["Cedar"], text: "addressed", wake: false, key: "second")
        try interrupted({ $0.hasSuffix("/log/3.json") }) {
            _ = try a.send(to: ["Birch"], text: "retry", wake: false, key: "third")
        }
        let reopened = try f.open(2)
        try check("append redo commits retention and the new badge together",
                  try reopened.unreadOthersCount() == 1 && reopened.read().messages.map(\.seq) == [2, 3])
        _ = try a.send(to: ["Birch"], text: "retry", wake: false, key: "third")
        try interrupted({ $0.hasSuffix("/head.json") }) {
            try reopened.acknowledgeOthers([3], checkCancellation: {})
        }
        try check("failed badge publication leaves the row unread once", try f.open(2).unreadOthersCount() == 1)
        try interrupted(afterRename: true, { $0.hasSuffix("/head.json") }) {
            try c.acknowledgeOthers([3], checkCancellation: {})
        }
        _ = try a.send(to: ["Birch"], text: "later", wake: false, key: "fourth")
        try reopened.acknowledgeOthers([3], checkCancellation: {})
        try check("retry after uncertain publication leaves the later row unread", try c.unreadOthersCount() == 1)
        f.doc.records[2] = Fixture.member("c", "Cedar", 33)
        try f.publish()
        let replacement = try f.open(2)
        try check("replacement starts with an empty badge", try replacement.unreadOthersCount() == 0)
        _ = try a.send(to: ["Birch"], text: "new generation", wake: false, key: "fifth")
        try check("stale handle cannot acknowledge a replacement's badge",
                  try refuses(.unavailable) { try c.acknowledgeOthers([4], checkCancellation: {}) } &&
                  replacement.unreadOthersCount() == 1)
    }

    func lifecycle(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1), c = try f.open(2)
        let first = try a.send(to: ["Birch", "Cedar"], text: "original", wake: true, key: "one")
        let oldPeek = try b.pending()
        f.doc.records[0].displayName = "Ash"
        f.doc.records[1].displayName = "Bee"
        try f.publish()
        let second = try b.send(to: ["Ash"], text: "keep me", wake: false, key: "two")
        let replay = try a.send(to: ["Birch", "Cedar"], text: "original", wake: true, key: "one")
        try check("name snapshots on both sides and retry before resolution",
                  replay == first && first.from.displayName == "Aster" && first.deliveries.first?.recipient.displayName == "Birch" &&
                  second.from.id == b.owner && second.from.displayName == "Bee" && second.deliveries.first?.recipient.displayName == "Ash")
        try c.deliver(c.pending()) { _ in }
        f.doc.records[1].state = "removing"
        try f.publish()
        try Room.reconcile(registry: f.paths)
        try check("provisional removal cannot drop mail", try a.drops().isEmpty)
        f.doc.records[1].state = "active"
        try f.publish()
        try check("aborted removal retains pending", try b.pending().messages == oldPeek.messages)

        let previousLease = try f.lease(1)
        f.doc.records[1] = Fixture.member("b", "Birch", 22)
        try f.publish()
        let replacement = try f.open(1)
        try check("name reuse never inherits pending, history or counts",
                  try replacement.owner != b.owner && replacement.pending().messages.isEmpty &&
                  replacement.history().isEmpty && replacement.others().total == 0)
        try check("old instance rejected", try refuses(.unavailable) { _ = try b.pending() })
        let stale = try f.open(1, using: previousLease)
        try check("a previous generation's lease cannot adopt the new identity",
                  try refuses(.unavailable) { _ = try stale.pending() })
        try check("retry cannot target a replacement",
                  try a.send(to: ["Birch", "Cedar"], text: "original", wake: true, key: "one") == first &&
                  replacement.pending().messages.isEmpty)
        let drops = try a.drops()
        try check("only undelivered recipient reported once across recovery",
                  try drops.count == 1 && drops.first?.recipient.id == b.owner && drops.first?.id == first.id &&
                  drops.first?.reason == .deleted && f.open(0).drops() == drops)
        try a.acknowledgeDrops(drops)
        try Room.reconcile(registry: f.paths)
        try check("deletion keeps past log and outgoing mail", try a.drops().isEmpty &&
                  a.pending().messages.first?.from.id == b.owner && a.read().messages.last?.text == "keep me")

        let third = try a.send(to: ["Birch", "Cedar"], text: "erase me", wake: false, key: "three")
        let peek = try replacement.pending()
        try c.deliver(c.pending()) { _ in }
        _ = try c.send(to: ["Ash"], text: "waiting", wake: true, key: "four")
        let checkpoint = try a.checkpoint()
        try a.wipe()
        let log = try c.read().messages
        try check("wipe scrubs authored shared text only", log.map(\.text) == ["", "keep me", "", "waiting"])
        try check("wipe cancels pending, clears own data and reports incoming drops",
                  try replacement.pending().messages.isEmpty && a.pending().messages.isEmpty &&
                  a.history().isEmpty && a.others().total == 0 && c.drops().first?.reason == .wiped)
        try check("wipe invalidates earlier delivery and archive work",
                  try refuses(.staleBatch) { try replacement.deliver(peek) { _ in throw Failure("wiped delivery") } } &&
                  refuses(.staleBatch) { try a.saveCheckpoint(Data(), replacing: checkpoint.revision) })
        try check("delivered peer history survives", try c.history().map(\.text) == ["original", "erase me", "waiting"])
        try check("wiped send retry cannot resurrect text",
                  try a.send(to: ["Birch", "Cedar"], text: "erase me", wake: false, key: "three") == third &&
                  replacement.pending().messages.isEmpty && a.history().isEmpty)
        let next = try a.send(to: ["Birch"], text: "new", wake: false, key: "new")
        try check("new send resolves new generation without sequence reset",
                  next.seq == 5 && next.deliveries.first?.recipient.id == replacement.owner)
    }

    func memory(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1), c = try f.open(2)
        _ = try a.send(to: ["Birch"], text: "early", wake: false, key: "a")
        _ = try c.send(to: ["Aster"], text: "unrelated", wake: true, key: "c")
        let sent = try b.send(to: ["Cedar"], text: "late", wake: false, key: "b")
        let start = try b.checkpoint()
        let saved = try b.saveCheckpoint(Data("pending chunk".utf8), replacing: start.revision)
        try b.deliver(b.pending()) { _ in }
        try check("late arrival below the sender's last sequence is included",
                  try b.history(sequences: [1, 2, 3]).map(\.seq) == [1, 3] && b.history(before: 3).map(\.seq) == [1])
        let backup = try b.backup()
        let data = try JSONEncoder().encode(backup)
        let restored = try JSONDecoder().decode(Room.Backup.self, from: data)
        try check("backup contains only own rows and archive",
                  restored == backup && restored.messages.map(\.text) == ["early", "late"] && restored.archive == saved.data)
        try check("another generation's backup refused", try refuses(.invalidRequest) { try a.restore(backup) })
        let mixed = Room.Backup(version: 1, owner: b.owner, messages: try a.read().messages, archive: nil)
        try check("unrelated shared rows refused", try refuses(.invalidRequest) { try b.restore(mixed) })
        _ = try a.send(to: ["Birch"], text: "delivered", wake: false, key: "a2")
        try b.deliver(b.pending()) { _ in }
        _ = try a.send(to: ["Birch"], text: "pending", wake: true, key: "a3")
        let pending = try b.pending()
        let log = try b.read().messages
        guard var conflict = pending.messages.first else { throw Failure("missing pending row") }
        conflict.text = "changed"
        let invalid = Room.Backup(version: 1, owner: b.owner, messages: [conflict], archive: nil)
        try check("restore cannot obstruct a pending delivery", try refuses(.invalidRequest) { try b.restore(invalid) })
        let changed = try b.saveCheckpoint(Data("ready".utf8), replacing: saved.revision)
        try check("stale worker cannot undo a new checkpoint", try refuses(.staleBatch) {
            try b.saveCheckpoint(Data(), replacing: saved.revision)
        })
        try b.restore(restored)
        try check("restore replaces memory only",
                  try b.backup() == backup && b.pending().messages == pending.messages &&
                  b.read().messages == log && b.others().unseen == 1)
        try check("restore invalidates archive worker", try refuses(.staleBatch) {
            try b.saveCheckpoint(Data(), replacing: changed.revision)
        })
        try check("retry state is independent of restored history",
                  try b.send(to: ["Cedar"], text: "late", wake: false, key: "b") == sent && c.pending().messages.count == 1)
        try b.deliver(pending) { _ in }
        try check("delivery after restore", try b.history(after: 3).map(\.seq) == [5] && b.pending().messages.isEmpty)
    }

    /// Simulate loss of the writer at an atomic rename. Require the exact
    /// checkpoint to have been reached so unrelated errors cannot pass.
    private func interrupted(afterRename: Bool = false, _ match: @escaping (String) -> Bool,
                             _ work: () throws -> Void) throws {
        var hit = false
        let prior = PrivateStorage.failRenameForTesting
        let priorBarrier = PrivateStorage.failPostRenameBarrierForTesting
        defer {
            PrivateStorage.failRenameForTesting = prior
            PrivateStorage.failPostRenameBarrierForTesting = priorBarrier
        }
        let fault: (String) -> Bool = { path in
            if !hit && match(path) { hit = true; return true }
            return false
        }
        if afterRename { PrivateStorage.failPostRenameBarrierForTesting = fault }
        else { PrivateStorage.failRenameForTesting = fault }
        do { try work() } catch {
            if hit { return }
            throw error
        }
        throw Failure("missed interruption")
    }

    func interruptions(_ root: URL) throws {
        for phase in ["prepare", "log", "sender", "recipient", "index", "finish", "history"] {
            let f = try Fixture(root.appendingPathComponent(phase))
            let a = try f.open(0), b = try f.open(1)
            var heads = 0
            try interrupted({ path in
                if path.hasSuffix("/head.json") { heads += 1 }
                switch phase {
                case "prepare": return heads == 1
                case "log": return path.hasSuffix("/log/1.json")
                case "sender": return path.hasSuffix("/sent")
                case "recipient": return path.hasSuffix("/w-1")
                case "index": return path.contains("/keys-")
                case "finish": return heads == 2
                default: return path.hasSuffix("/0.json")
                }
            }) {
                _ = try a.send(to: ["Birch"], text: phase, wake: true, key: "publish")
            }
            let replay = try b.pending().messages
            try check("peer recovery at \(phase)", replay.count == (phase == "prepare" ? 0 : 1))
            let sender = try f.open(0)
            let result = try sender.send(to: ["Birch"], text: phase, wake: true, key: "publish")
            try check("single durable send at \(phase)",
                      try result.seq == 1 && sender.history().map(\.id) == [result.id] &&
                      b.pending().messages.map(\.id) == [result.id] && sender.read().messages.map(\.id) == [result.id])
        }

        let f = try Fixture(root.appendingPathComponent("delivery"))
        let a = try f.open(0), b = try f.open(1)
        let sent = try a.send(to: ["Birch"], text: "durable", wake: true, key: "k")
        let batch = try b.pending()
        enum Stop: Error { case beforeSave }
        do {
            try b.deliver(batch) { _ in throw Stop.beforeSave }
            throw Failure("failed save acknowledged")
        } catch Stop.beforeSave {}
        try check("failed conversation save retains batch", try b.pending().messages == batch.messages && b.history().isEmpty)

        // The conversation is already durable when the history write fails.
        // Reopening the queue must give the sink the very same deduplication ID.
        let sink = f.root.appendingPathComponent("sink.json")
        func persist(_ rows: [Room.Message]) throws {
            var ids: [UUID] = []
            if try Room.Disk.exists(sink) { ids = try Room.Disk.load([UUID].self, sink) }
            for row in rows where !ids.contains(row.id) { ids.append(row.id) }
            try Room.Disk.write(ids, sink)
        }
        try interrupted({ $0.hasSuffix("/0.json") }) { try b.deliver(batch, persist: persist) }
        let fresh = try f.open(1)
        try check("interrupted ack retains stable IDs", try fresh.pending().messages == batch.messages)
        try interrupted(afterRename: true, { $0.hasSuffix("/0.json") }) {
            try fresh.deliver(batch, persist: persist)
        }
        try check("visible history with uncertain durability cannot ack",
                  try fresh.history().map(\.id) == [sent.id] && fresh.pending().messages == batch.messages)
        try fresh.deliver(fresh.pending(), persist: persist)
        try check("one durable sink entry and history row after retry",
                  try Room.Disk.load([UUID].self, sink) == [sent.id] &&
                  b.history().map(\.id) == [sent.id] && b.pending().messages.isEmpty)

        let before = try b.backup()
        let empty = Room.Backup(version: 1, owner: b.owner, messages: [], archive: nil)
        try interrupted({ $0.hasSuffix("/index.json") }) { try b.restore(empty) }
        try check("interrupted restore leaves earlier snapshot", try b.backup() == before)

        _ = try a.send(to: ["Birch"], text: "undelivered", wake: false, key: "k2")
        try interrupted({ $0.hasSuffix("/log/1.json") }) { try a.wipe() }
        try check("peer finishes shared wipe without touching private history",
                  try b.pending().messages.isEmpty && b.read().messages.allSatisfy { $0.text.isEmpty } &&
                  Room.Disk.exists(a.historyRoot, directory: true) && b.backup() == before)
        try check("owner finishes private wipe after restart", try f.open(0).history().isEmpty)

        let lost = try a.send(to: ["Birch"], text: "drop", wake: false, key: "k3")
        f.doc.records.remove(at: 1)
        try f.publish()
        try interrupted({ $0.contains("/d-3-") }) { try Room.reconcile(registry: f.paths) }
        try Room.reconcile(registry: f.paths)
        try check("interrupted deletion retains drop feedback exactly once", try a.drops().map(\.id) == [lost.id])
    }

    func writers(_ f: Fixture) throws {
        final class Results: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var receipts: [Room.Receipt] = []
            func record(_ receipt: Room.Receipt) {
                lock.lock()
                defer { lock.unlock() }
                receipts.append(receipt)
            }
        }
        let senders = try [f.open(0), f.open(2)]
        let recipient = try f.open(1)
        let results = Results()
        // Two independent senders. Every request is submitted twice, with
        // no assumptions about scheduling or the order in which locks win.
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            let n = i % 8
            if let receipt = try? senders[n % 2].send(to: ["Birch"], text: "\(n)", wake: true, key: "\(n)") {
                results.record(receipt)
            }
        }
        let log = try recipient.read().messages
        try check("concurrent writers and duplicate requests",
                  results.receipts.count == 16 && Set(results.receipts.map(\.id)).count == 8 &&
                  log.map(\.seq) == (1...8).map { Int64($0) } && Set(log.map(\.text)).count == 8)
        try check("concurrent queue and isolated sender histories",
                  try recipient.pending().messages == log && senders[0].history() == log.filter { $0.from.id == senders[0].owner } &&
                  senders[1].history() == log.filter { $0.from.id == senders[1].owner })
    }
}
