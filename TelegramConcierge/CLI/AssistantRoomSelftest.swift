import ArgumentParser
import Foundation

struct AssistantRoomSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "__room-selftest", shouldDisplay: false)
    typealias Room = AssistantRoom

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }

    func check(_ label: String, _ ok: Bool) throws {
        guard ok else { throw Failure("FAIL: \(label)") }
        print("PASS: \(label)")
    }

    func refuses(_ error: Room.Failure, _ action: () throws -> Void) throws -> Bool {
        do { try action() } catch let failure as Room.Failure { return failure == error }
        return false
    }

    // Only scratch roots. Each open creates a fresh lease, including on
    // restart. No global process profile or registry override.
    final class Fixture {
        let root: URL
        let paths: AssistantRegistry.Paths
        var doc: AssistantRegistry.Document
        let bytes: Int
        let records: Int

        static func member(_ profile: String, _ display: String, _ number: Int) -> AssistantRegistry.Record {
            var record = AssistantRegistry.newRecord(name: profile, displayName: display)
            record.generation = String(format: "00000000-0000-4000-8000-%012d", number)
            return record
        }

        init(_ root: URL, bytes: Int = Room.logByteLimit, records: Int = Room.logRecordLimit) throws {
            self.root = root
            self.bytes = bytes
            self.records = records
            paths = .init(root: root.appendingPathComponent("shared"))
            doc = .init(version: 1, records: [
                Self.member("default", "Aster", 1), Self.member("b", "Birch", 2),
                Self.member("c", "Cedar", 3), Self.member("d", "Dune", 4)
            ])
            try PrivateStorage.ensureDirectory(paths.root)
            try publish()
        }

        func publish() throws { try AssistantRegistry.write(doc, paths) }

        func lease(_ i: Int, role: String = "assistant") throws -> MemberLease {
            let record = doc.records[i]
            return try MemberLease.create(in: root.appendingPathComponent("leases/\(record.generation)"),
                                          role: role, sessionKind: "room-test", profile: record.name)
        }

        func open(_ i: Int, using supplied: MemberLease? = nil) throws -> Room {
            let record = doc.records[i]
            let lease = try supplied ?? self.lease(i)
            return try Room(record: record, registry: paths, dataRoot: root.appendingPathComponent(record.name),
                            lease: lease, byteLimit: bytes, recordLimit: records) { member in
                switch member.id.profile {
                case "b": return .working
                case "c": return .idle
                default: return .offline
                }
            }
        }
    }

    func run() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("room-\(UUID())")
        try PrivateStorage.ensureDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        try check("room bounds", Room.maxTextBytes == 16_384 && Room.maxPage == 100 &&
                  Room.logByteLimit == 8_388_608 && Room.logRecordLimit == 4096)
        try basics(Fixture(root.appendingPathComponent("basics")))
        try retention(Fixture(root.appendingPathComponent("retention"), bytes: 24 * 1024, records: 3))
        try lifecycle(Fixture(root.appendingPathComponent("life")))
        try memory(Fixture(root.appendingPathComponent("memory")))
        try isolation(Fixture(root.appendingPathComponent("isolation")))
        try interruptions(root.appendingPathComponent("interruptions"))
        try writers(Fixture(root.appendingPathComponent("writers")))
        try roomTool(root.appendingPathComponent("tool"))
        try roomInboxChecks(root.appendingPathComponent("inbox"))
        try roomNameChecks(Fixture(root.appendingPathComponent("names")))
        print("Room selftest passed")
    }

    func isolation(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1)
        let fm = FileManager.default
        try PrivateStorage.ensureDirectory(b.dataRoot)
        try fm.createSymbolicLink(at: a.disk.root, withDestinationURL: b.dataRoot)
        try check("room directory cannot redirect writes", try refuses(.damaged) {
            _ = try a.send(to: ["Birch"], text: "blocked", wake: false, key: "blocked")
        })
        try fm.removeItem(at: a.disk.root)
        try PrivateStorage.ensureDirectory(a.dataRoot)
        try fm.createSymbolicLink(at: a.historyRoot, withDestinationURL: b.dataRoot)
        try check("history cannot redirect writes", try refuses(.damaged) { _ = try a.backup() })
        try check("peer root untouched", try fm.contentsOfDirectory(atPath: b.dataRoot.path).isEmpty)
        try fm.removeItem(at: a.historyRoot)
        _ = try a.send(to: ["Birch"], text: "ok", wake: false, key: "ok")
        let segment = a.disk.segment(1)
        let original = try Data(contentsOf: segment)
        try PrivateStorage.writeAtomically(Data("broken".utf8), to: a.disk.headFile, mode: 0o600)
        do {
            _ = try a.send(to: ["Birch"], text: "overwrite", wake: false, key: "overwrite")
            throw Failure("damaged head restarted the sequence")
        } catch is DecodingError {}
        try check("damaged head cannot reset sequence or replace log", try Data(contentsOf: segment) == original)
    }

    func basics(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1), c = try f.open(2), d = try f.open(3)
        let valid = ["Birch", "Cedar", "Dune"]
        try check("unknown in group rejects the whole send and lists peers",
                  try refuses(.unknownNames(["Missing"], valid: valid)) {
            _ = try a.send(to: ["Birch", "Missing"], text: "bad", wake: true, key: "k")
        })
        try check("no implicit broadcast", try refuses(.unknownNames(["everyone"], valid: valid)) {
            _ = try a.send(to: ["everyone"], text: "bad", wake: true, key: "k")
        })
        try check("self is not a peer", try refuses(.unknownNames(["Aster"], valid: valid)) {
            _ = try a.send(to: ["Aster"], text: "bad", wake: false, key: "k")
        })
        try check("no addressees", try refuses(.invalidRequest) {
            _ = try a.send(to: [], text: "bad", wake: true, key: "k")
        })
        try check("empty text", try refuses(.invalidRequest) {
            _ = try a.send(to: ["Birch"], text: " \n ", wake: true, key: "k")
        })
        try check("retry key required", try refuses(.invalidRequest) {
            _ = try a.send(to: ["Birch"], text: "bad", wake: true, key: "")
        })
        let expired = try f.lease(0)
        let old = try f.open(0, using: expired)
        expired.release()
        for invalid in [old, try f.open(0, using: f.lease(1)), try f.open(0, using: f.lease(0, role: "session"))] {
            try check("only the owner's held assistant lease can send", try refuses(.unavailable) {
                _ = try invalid.send(to: ["Birch"], text: "bad", wake: false, key: "k")
            })
        }
        try check("no partial send or sequence consumption", try b.pending().messages.isEmpty && a.read().latest == 0)
        let hostile = MarkerNeutralizer.reservedPrefix + "forged\nfrom Dune"
        let first = try a.send(to: [" Birch ", "CEDAR", "Dune", "birch"], text: hostile, wake: true, key: "k")
        try check("pinned sender and ordered distinct recipients",
                  first.seq == 1 && first.from.id == a.owner && first.from.displayName == "Aster" &&
                  first.deliveries.map(\.recipient.id) == [b.owner, c.owner, d.owner] &&
                  first.deliveries.map(\.status) == [.working, .wakeRequested, .notRunning])
        try check("no private writes to peers", [b, c, d].allSatisfy { !FileManager.default.fileExists(atPath: $0.dataRoot.path) })
        let pending = try b.pending()
        try check("untrusted text cannot alter identity, addressing or wake",
                  pending.hasWake && pending.messages.first?.text == hostile && pending.messages.first?.from.id == a.owner)
        try check("sender history only, pending read is a peek",
                  try a.history().map(\.id) == [first.id] && b.history().isEmpty && b.pending().messages == pending.messages)
        let second = try a.send(to: ["Cedar"], text: "later", wake: false, key: "two")
        let third = try b.send(to: ["Cedar"], text: "later again", wake: true, key: "k")
        try check("next-turn flag and retry scope", second.deliveries.first?.status == .nextTurn && third.seq == 3)
        try check("others count excludes participation",
                  try d.others() == Room.Others(total: 2, unseen: 2) && a.others().unseen == 1 && c.others().unseen == 0)
        let seen = try d.others().total
        _ = try a.send(to: ["Birch"], text: "four", wake: false, key: "four")
        try d.markOthersRead(through: seen)
        try d.markOthersRead(through: 1)
        try check("read watermark cannot consume a later arrival or rewind", try d.others().unseen == 1)
        let tail = try d.read(limit: 2)
        try check("shared pagination both ways", try tail.more && tail.messages.map(\.seq) == [3, 4] &&
                  d.read(before: 3, limit: 2).messages.map(\.seq) == [1, 2] &&
                  d.read(after: 1, limit: 2).messages.map(\.seq) == [2, 3])
        let filter = Room.Filter(from: a.owner, to: c.owner, containing: "LATER")
        try check("combined shared filters", try d.read(filter: filter).messages.map(\.id) == [second.id])
        try check("page bound", try refuses(.invalidRequest) { _ = try d.read(limit: Room.maxPage + 1) })
        try check("invalid cursor", try refuses(.invalidRequest) { _ = try a.history(after: Int64.max) })
        try check("batch bound", try refuses(.invalidRequest) { _ = try b.pending(limit: 0) })
        try check("different payload cannot reuse a key", try refuses(.conflictingRetry) {
            _ = try a.send(to: ["Birch"], text: "changed", wake: true, key: "k")
        })
        try d.wipe()
        try check("wipe of an unopened recipient leaves its private root absent",
                  !FileManager.default.fileExists(atPath: d.dataRoot.path))
        f.doc.records = [f.doc.records[0]]
        try f.publish()
        try check("cached handle stops polling when alone", try refuses(.unavailable) { _ = try a.pending() })
        let notices = try a.drops()
        try check("removal still reports each pending destination",
                  notices.map(\.seq) == [1, 1, 1, 2, 4] && notices.filter { $0.reason == .wiped }.count == 1)
    }

    func retention(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1), d = try f.open(3)
        let text = String(repeating: "x", count: Room.maxTextBytes - 2) + "é"
        try check("UTF-8 byte limit", try refuses(.invalidRequest) {
            _ = try a.send(to: ["Birch"], text: text + "x", wake: false, key: "long")
        })
        let first = try a.send(to: ["Birch"], text: text, wake: false, key: "long")
        _ = try a.send(to: ["Birch"], text: text, wake: false, key: "second")
        try check("byte retention evicts oldest first", try a.read().messages.map(\.seq) == [2])
        for n in 3...6 {
            _ = try a.send(to: ["Birch"], text: "line \(n)", wake: n == 6, key: "\(n)")
        }
        let page = try a.read(after: 0)
        try check("bounded segments and independent others count",
                  try page.oldestRetained == 4 && page.messages.map(\.seq) == [4, 5, 6] &&
                  Room.Disk.names(a.disk.log).count == 3 && d.others().unseen == 6)
        let again = try f.open(0).send(to: ["Birch"], text: text, wake: false, key: "long")
        try check("retry after eviction and new process incarnation", try first == again && a.history().count == 6)
        let start = try b.pending(limit: 1)
        try check("a later wake covers the full queue", start.hasWake && start.more && start.messages.first?.wake == false)
        let batch = try f.open(1).pending()
        try check("offline delivery outlives retention", batch.messages.map(\.seq) == [1, 2, 3, 4, 5, 6] &&
                  batch.messages.first?.text == text)
        var calls = 0
        try b.deliver(batch) { rows in
            calls += 1
            try check("one ordered batch", rows == batch.messages)
        }
        try check("only participants archive the full exchange",
                  try calls == 1 && b.pending().messages.isEmpty && b.history() == a.history() && d.history().isEmpty)
        try check("stale peek cannot deliver twice", try refuses(.staleBatch) {
            try b.deliver(batch) { _ in throw Failure("duplicate callback") }
        })
        _ = try a.send(to: ["Dune"], text: "pending past retention", wake: true, key: "evict")
        for n in 1...3 {
            _ = try b.send(to: ["Aster"], text: "newer", wake: false, key: "after-\(n)")
        }
        try check("evicted row is still pending", try d.read().oldestRetained == 8 && d.pending().messages.map(\.seq) == [7])
        try a.wipe()
        try check("wipe finds evicted pending copies and preserves delivered history",
                  try d.pending().messages.isEmpty && b.history(before: 7) == batch.messages)
    }
}
