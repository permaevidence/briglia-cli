import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension AssistantRoom {
    enum NameError: Error, Equatable {
        case sender, recipient, suppliedAddress
    }

    struct Counter: Codable {
        var total: Int64 = 0
        var seen: Int64 = 0

        // One byte per log row since the first counted message, ending at
        // head.last and trimmed with head.first. Zero skips participation
        // and absence. Both other states occupy a historical ordinal.
        static let unread: UInt8 = 1
        static let dismissed: UInt8 = 2
        var window: Data? = Data() // absent on older heads

        // The historical prefix can also advance via markOthersRead(through:).
        // Reading newest first leaves holes above that prefix.
        func badge() -> (count: Int, through: Int64) {
            var ordinal = total
            var through = total
            var count = 0
            for state in (window ?? Data()).reversed() where state != 0 {
                if ordinal <= seen { break }
                ordinal -= 1
                if state == Self.unread {
                    count += 1
                    through = ordinal
                }
            }
            return (count, through)
        }

        mutating func append(other: Bool, retained: Int) {
            if other { total += 1 }
            window?.append(other ? Self.unread : 0)
            if let count = window?.count, count > retained { window?.removeFirst(count - retained) }
        }

        mutating func dismiss(_ seq: Int64, last: Int64) -> Bool {
            guard seq > 0, seq <= last, let end = window?.endIndex else { return false }
            let index = end - 1 - Int(last - seq)
            guard let start = window?.startIndex, index >= start, window?[index] == Self.unread else { return false }
            window?[index] = Self.dismissed
            return true
        }
    }

    func unreadOthersCount() throws -> Int {
        try access { head, _, _ in
            if try disk.migrateCounters(&head) { try disk.store(head) }
            return head.counters[owner.key]?.badge().count ?? 0
        }
    }

    func acknowledgeOthers(_ sequences: [Int64], checkCancellation: () throws -> Void) throws {
        try access(asAssistant: true) { head, _, _ in
            guard head.counters[owner.key] != nil else { return }
            let migrated = try disk.migrateCounters(&head)
            var changed = false
            for seq in sequences {
                if head.counters[owner.key]?.dismiss(seq, last: head.last) == true { changed = true }
            }
            guard changed || migrated else { return }
            if changed, let counter = head.counters[owner.key] {
                head.counters[owner.key]?.seen = counter.badge().through
            }
            try checkCancellation()
            try disk.store(head)
        }
    }

    struct Retry: Codable {
        let token: String
        let digest: String
        let receipt: Receipt

        func row(_ text: String) -> Message {
            Message(seq: receipt.seq, id: receipt.id, at: receipt.at, from: receipt.from,
                    to: receipt.deliveries.map(\.recipient), wake: receipt.wake, text: text)
        }
    }

    /// The small head is also the redo journal. Publishing a change commits
    /// its sequence and exact destinations. No observer passes the lock until
    /// the change has been applied and cleared. All replay targets are shared.
    struct Head: Codable {
        enum Change: Codable {
            case append(Retry, text: String, previousFirst: Int64)
            case retire(ID, Drop.Reason)
        }

        var version = 1
        var first: Int64 = 1
        var last: Int64 = 0
        var bytes = 0
        var known: [ID] = []
        var counters: [String: Counter] = [:]
        var reset: Set<ID> = []
        var change: Change?
    }

    struct Disk {
        nonisolated(unsafe) static var sendContentionForTesting: (@Sendable (UUID) -> Void)?

        let registry: AssistantRegistry.Paths
        var byteLimit = AssistantRoom.logByteLimit
        var recordLimit = AssistantRoom.logRecordLimit
        var root: URL { registry.root.appendingPathComponent("room", isDirectory: true) }
        var headFile: URL { root.appendingPathComponent("head.json") }
        var log: URL { root.appendingPathComponent("log", isDirectory: true) }
        func segment(_ seq: Int64) -> URL { log.appendingPathComponent("\(seq).json") }
        func mail(_ id: ID) -> URL { root.appendingPathComponent("mail-\(id.key)", isDirectory: true) }
        func keys(_ id: ID) -> URL { root.appendingPathComponent("keys-\(id.key)", isDirectory: true) }

        // Every managed path component below either root must be a real
        // directory or regular file. Only ENOENT means an empty slot.
        static func exists(_ url: URL, directory: Bool = false) throws -> Bool {
            var st = stat()
            guard lstat(url.path, &st) == 0 else {
                if errno == ENOENT { return false }
                throw Failure.damaged
            }
            guard (st.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
                  directory || st.st_nlink == 1 else { throw Failure.damaged }
            return true
        }

        static func ensure(_ dir: URL) throws {
            if try exists(dir, directory: true) { return }
            try PrivateStorage.ensureDirectory(dir)
            try PrivateStorage.fsyncDirectory(dir.deletingLastPathComponent().path)
        }

        static func names(_ dir: URL) throws -> [String] {
            guard try exists(dir, directory: true) else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: dir.path)
        }

        static func load<T: Decodable>(_ type: T.Type, _ file: URL) throws -> T {
            guard try exists(file) else { throw Failure.damaged }
            return try MultiAssistant.decoder.decode(type, from: Data(contentsOf: file))
        }

        static func write<T: Encodable>(_ value: T, _ file: URL) throws {
            _ = try exists(file)
            try PrivateStorage.writeAtomicallyPhased(try MultiAssistant.encoder.encode(value), to: file, mode: 0o600)
        }

        static func remove(_ file: URL) throws {
            if unlink(file.path) != 0 && errno != ENOENT { throw Failure.damaged }
        }

        static func eraseDirectory(_ dir: URL) throws {
            if try exists(dir, directory: true) {
                try FileManager.default.removeItem(at: dir)
            }
            let parent = dir.deletingLastPathComponent().path
            // An offline recipient may never have opened its private root.
            var st = stat()
            if stat(parent, &st) != 0 && errno == ENOENT { return }
            try PrivateStorage.fsyncDirectory(parent)
        }

        // PrivateStorage's exclusive temporaries can survive a killed writer.
        static func cleanTemps(_ dir: URL) throws {
            for name in try names(dir) where name.hasPrefix(".") && name.contains(".tmp-") {
                try remove(dir.appendingPathComponent(name))
            }
        }

        func store(_ head: Head) throws { try Self.write(head, headFile) }

        func readHead() throws -> Head {
            var head: Head
            if try Self.exists(headFile) {
                head = try Self.load(Head.self, headFile)
            } else {
                guard try Self.names(root).allSatisfy({ $0 == "room.lock" }) else { throw Failure.damaged }
                head = Head()
            }
            guard head.version == 1, head.first >= 1, head.last >= 0, head.last < Int64.max,
                  head.first <= head.last + 1, head.bytes >= 0, head.known.allSatisfy(\.valid),
                  head.reset.isSubset(of: head.known),
                  head.counters.values.allSatisfy({
                      $0.seen >= 0 && $0.seen <= $0.total && $0.total <= head.last &&
                      Int64($0.window?.count ?? 0) <= head.last - head.first + 1
                  })
            else { throw Failure.damaged }
            return head
        }

        func locked<T>(waitSeconds: Double = 10, _ body: (inout Head, [Member]) throws -> T) throws -> T {
            guard try Self.exists(registry.root, directory: true) else { throw Failure.unavailable }
            try Self.ensure(root)
            let url = root.appendingPathComponent("room.lock")
            _ = try Self.exists(url)
            // Observe an actual failed acquisition without substituting a
            // test lock or shortening the normal bounded wait below.
            if let observe = Self.sendContentionForTesting, let sender = RoomTool.batch?.sender,
               case .busy = ProfileFileLock.take(url) { observe(sender.run) }
            let lock: ProfileFileLock
            switch ProfileFileLock.take(url, waitSeconds: waitSeconds) {
            case .acquired(let acquired): lock = acquired
            case .busy: throw Failure.busy
            case .failed: throw Failure.damaged
            }
            defer { lock.release() }

            try Self.cleanTemps(root)
            var head = try readHead()
            if head.change != nil {
                try PrivateStorage.fsyncDirectory(root.path)
                try Self.cleanTemps(log)
                for id in head.known { try Self.cleanTemps(mail(id)) }
                try finish(&head)
            }

            // Registry publication is atomic. Never wait for registry.lock
            // under the room lock. "removing" can still roll back, so drop
            // only after disappearance or replacement of the generation.
            guard let doc = try AssistantRegistry.read(registry) else { throw Failure.unavailable }
            let members = doc.records.filter { $0.state == "active" }.map(Member.init)
            guard members.allSatisfy({ $0.id.valid }), Set(doc.records.map(\.name)).count == doc.records.count else {
                throw Failure.damaged
            }
            for id in head.known where doc.record(id.profile)?.generation != id.generation {
                try retire(id, reason: .deleted, head: &head)
            }
            return try body(&head, members)
        }

        // Old heads know only the number of unacknowledged messages.
        // Recover that suffix once after redo, stopping at retention or
        // the generation's watermark. Wiped rows still used an ordinal.
        func migrateCounters(_ head: inout Head) throws -> Bool {
            var remaining: [ID: Int64] = [:]
            for id in head.known {
                guard let counter = head.counters[id.key], counter.window == nil else { continue }
                guard head.last - head.first < Int64(AssistantRoom.logRecordLimit) else { throw Failure.damaged }
                remaining[id] = counter.total - counter.seen
                head.counters[id.key]?.window = Data(count: Int(head.last - head.first + 1))
            }
            guard !remaining.isEmpty else { return false }
            for seq in (head.first..<(head.last + 1)).reversed() {
                if remaining.values.allSatisfy({ $0 == 0 }) { break }
                let row = try logRow(seq)
                for id in head.known where (remaining[id] ?? 0) > 0 && !row.involves(id) {
                    remaining[id, default: 0] -= 1
                    head.counters[id.key]?.window?[Int(seq - head.first)] = row.text.isEmpty ? Counter.dismissed : Counter.unread
                }
            }
            return true
        }

        func retry(_ id: ID, _ token: String) throws -> Retry? {
            let dir = keys(id)
            let file = dir.appendingPathComponent(token)
            guard try Self.exists(dir, directory: true), try Self.exists(file) else { return nil }
            let retry = try Self.load(Retry.self, file)
            guard retry.token == token, retry.receipt.from.id == id else { throw Failure.damaged }
            return retry
        }

        func logRow(_ seq: Int64) throws -> Message {
            guard try Self.exists(log, directory: true) else { throw Failure.damaged }
            let row = try Self.load(Message.self, segment(seq))
            guard row.seq == seq else { throw Failure.damaged }
            return row
        }

        // One immutable record per segment. The only replacement of a
        // published record is a wipe. Retention never touches mailboxes.
        func append(_ retry: Retry, text: String, members: [Member], head: inout Head,
                    checkCancellation: () throws -> Void) throws {
            // Under room.lock, after committed retries have returned. Check
            // the exact registry snapshots before any new append work. An
            // equivalent spelling in "to" can be shorter than the stored one.
            let validBytes = 1...AssistantName.maxUTF8Bytes
            guard validBytes.contains(retry.receipt.from.displayName.utf8.count) else { throw NameError.sender }
            guard retry.receipt.deliveries.allSatisfy({ validBytes.contains($0.recipient.displayName.utf8.count) })
            else { throw NameError.recipient }
            let row = retry.row(text)
            let size = try MultiAssistant.encoder.encode(row).count
            guard size <= byteLimit else { throw Failure.invalidRequest }
            _ = try migrateCounters(&head)
            let previous = head.first
            while head.bytes > byteLimit - size || row.seq - head.first >= Int64(recordLimit) {
                guard head.first <= head.last, try Self.exists(log, directory: true),
                      try Self.exists(segment(head.first)) else { throw Failure.damaged }
                let bytes = try Data(contentsOf: segment(head.first)).count
                guard head.bytes >= bytes else { throw Failure.damaged }
                head.bytes -= bytes
                head.first += 1
            }
            head.bytes += size
            head.last = row.seq
            for member in members {
                if !head.known.contains(member.id) { head.known.append(member.id) }
            }
            // Advance even temporarily inactive generations to keep sequence
            // offsets aligned. Publish the entire window in the append redo.
            for id in head.known {
                let other = members.contains { $0.id == id } && !row.involves(id)
                guard other || head.counters[id.key] != nil else { continue }
                head.counters[id.key, default: Counter()].append(other: other, retained: Int(row.seq - head.first + 1))
            }
            head.change = .append(retry, text: text, previousFirst: previous)
            // Still under room.lock. Everything above is local to this
            // attempt. Once the redo record publishes, finish even on stop.
            _ = try Self.exists(headFile)
            let data = try MultiAssistant.encoder.encode(head)
            if let sender = RoomTool.batch?.sender {
                try checkCancellation()
                try sender.gate.publish(run: sender.run, data: data, to: headFile)
            } else {
                try PrivateStorage.writeAtomicallyPhased(data, to: headFile, mode: 0o600, validate: checkCancellation)
            }
            try finish(&head)
        }

        func retire(_ id: ID, reason: Drop.Reason, head: inout Head) throws {
            if !head.known.contains(id) { head.known.append(id) }
            head.change = .retire(id, reason)
            try store(head)
            try finish(&head)
        }

        private func finish(_ head: inout Head) throws {
            switch head.change {
            case nil: return
            case .append(let retry, let text, let previous):
                let row = retry.row(text)
                guard row.seq == head.last, previous > 0, previous <= head.first,
                      head.known.contains(row.from.id), row.to.allSatisfy({ head.known.contains($0.id) }),
                      retry.token.count == 64, retry.token.allSatisfy(\.isHexDigit) else { throw Failure.damaged }
                try Self.ensure(log)
                try Self.write(row, segment(row.seq))
                for seq in previous..<head.first { try Self.remove(segment(seq)) }
                if previous < head.first { try PrivateStorage.fsyncDirectory(log.path) }

                // Even if a peer completes this send after a crash, only
                // the sender will move the sent copy to its private history.
                for member in [row.from] + row.to {
                    let dir = mail(member.id)
                    try Self.ensure(dir)
                    try Self.write(row, dir.appendingPathComponent(filename(row, sent: member.id == row.from.id)))
                }
                let dir = keys(row.from.id)
                try Self.ensure(dir)
                try Self.write(retry, dir.appendingPathComponent(retry.token))
            case .retire(let id, let reason):
                guard id.valid else { throw Failure.damaged }
                try dropInbox(id, reason: reason, known: head.known)
                head.counters[id.key] = nil
                switch reason {
                case .deleted:
                    try Self.eraseDirectory(keys(id))
                    head.known.removeAll { $0 == id }
                    head.reset.remove(id)
                case .wiped:
                    try scrub(id, head: &head)
                    head.reset.insert(id)
                }
            }
            head.change = nil
            try store(head)
        }

        private func filename(_ row: Message, sent: Bool) -> String {
            // send() drains this slot under the same lock before every new
            // append. History access needn't enumerate a large offline inbox.
            if sent { return "sent" }
            let kind = row.wake ? "w" : "n"
            return "\(kind)-\(row.seq)"
        }

        private func entries(_ id: ID, kinds: Set<Character>) throws -> [(seq: Int64, name: String)] {
            var result: [(seq: Int64, name: String)] = []
            for name in try Self.names(mail(id)) {
                if name == "sent" { continue }
                if name.hasPrefix(".") && name.contains(".tmp-") { continue }
                let parts = name.split(separator: "-", maxSplits: 2)
                guard parts.count >= 2, parts[0].count == 1, let kind = name.first, "nwd".contains(kind),
                      let seq = Int64(parts[1]), seq > 0 else { throw Failure.damaged }
                if kinds.contains(kind) { result.append((seq, name)) }
            }
            return result.sorted { ($0.seq, $0.name) < ($1.seq, $1.name) }
        }

        private func copy(_ id: ID, _ name: String) throws -> Message {
            let row = try Self.load(Message.self, mail(id).appendingPathComponent(name))
            guard row.involves(id), filename(row, sent: row.from.id == id) == name else { throw Failure.damaged }
            return row
        }

        func pending(_ id: ID, limit: Int) throws -> Batch {
            let queue = try entries(id, kinds: ["w", "n"])
            return Batch(messages: try queue.prefix(limit).map { try copy(id, $0.name) },
                         more: queue.count > limit, hasWake: queue.contains { $0.name.hasPrefix("w-") })
        }

        /// A wake must still get through behind a full page of FYIs. Select
        /// by queue metadata before reading bodies. A turn opening naturally
        /// can take either kind. A working turn takes only immediate requests.
        func deliveryRows(_ id: ID, at point: DeliveryPoint, heldThrough: Int64) throws -> [Message] {
            let queue = try entries(id, kinds: ["w", "n"])
            let wakes = queue.filter { $0.seq > heldThrough && $0.name.hasPrefix("w-") }
            guard point == .turn || !wakes.isEmpty else { return [] }
            var rows: [Message] = []
            var bytes = 0
            for entry in (point == .round ? wakes : queue).prefix(RoomDelivery.limit) {
                let row = try copy(id, entry.name)
                bytes += row.text.utf8.count
                if bytes > RoomDelivery.byteLimit { break }
                rows.append(row)
            }
            if point == .idle, let wake = wakes.first, !rows.contains(where: { $0.seq == wake.seq }) {
                let row = try copy(id, wake.name)
                bytes = rows.reduce(row.text.utf8.count) { $0 + $1.text.utf8.count }
                while rows.count == RoomDelivery.limit || bytes > RoomDelivery.byteLimit {
                    guard let dropped = rows.popLast() else { throw Failure.damaged }
                    bytes -= dropped.text.utf8.count
                }
                rows.append(row)
            }
            return rows
        }

        // A crash between saving history and ack can leave the very same
        // message on both sides. A conflicting row would wedge future ack.
        func checkRestore(_ id: ID, rows: [Message]) throws {
            let queue = try entries(id, kinds: ["w", "n"])
            var i = 0
            for entry in queue {
                while i < rows.count && rows[i].seq < entry.seq { i += 1 }
                if i == rows.count { break }
                if rows[i].seq == entry.seq {
                    guard try copy(id, entry.name) == rows[i] else { throw Failure.invalidRequest }
                }
            }
        }

        func sent(_ id: ID) throws -> Message? {
            guard try Self.exists(mail(id), directory: true),
                  try Self.exists(mail(id).appendingPathComponent("sent")) else { return nil }
            return try copy(id, "sent")
        }

        func ack(_ id: ID, rows: [Message], sent: Bool) throws {
            for row in rows { try Self.remove(mail(id).appendingPathComponent(filename(row, sent: sent))) }
            try PrivateStorage.fsyncDirectory(mail(id).path)
        }

        func drops(_ id: ID, limit: Int) throws -> [Drop] {
            try entries(id, kinds: ["d"]).prefix(limit).map { entry in
                let drop = try Self.load(Drop.self, mail(id).appendingPathComponent(entry.name))
                guard drop.filename == entry.name, drop.recipient.id.valid else { throw Failure.damaged }
                return drop
            }
        }

        func ackDrops(_ id: ID, _ drops: [Drop]) throws {
            let dir = mail(id)
            guard try Self.exists(dir, directory: true) else { return }
            for drop in drops {
                guard drop.recipient.id.valid else { throw Failure.invalidRequest }
                let file = dir.appendingPathComponent(drop.filename)
                guard try Self.exists(file) else { continue }
                guard try Self.load(Drop.self, file) == drop else { throw Failure.staleBatch }
                try Self.remove(file)
            }
            try PrivateStorage.fsyncDirectory(dir.path)
        }

        private func dropInbox(_ id: ID, reason: Drop.Reason, known: [ID]) throws {
            for entry in try entries(id, kinds: ["n", "w"]) {
                let row = try copy(id, entry.name)
                guard known.contains(row.from.id), let target = row.to.first(where: { $0.id == id }) else { continue }
                let drop = Drop(seq: row.seq, id: row.id, recipient: target, reason: reason)
                let dir = mail(row.from.id)
                try Self.ensure(dir)
                try Self.write(drop, dir.appendingPathComponent(drop.filename))
            }
            // Notices have deterministic paths and are durable before any
            // source disappears, including across a partial recursive removal.
            try Self.eraseDirectory(mail(id))
        }

        private func scrub(_ id: ID, head: inout Head) throws {
            for peer in head.known where peer != id {
                let dir = mail(peer)
                guard try Self.exists(dir, directory: true) else { continue }
                try Self.cleanTemps(dir)
                for entry in try entries(peer, kinds: ["n", "w"]) {
                    if try copy(peer, entry.name).from.id == id {
                        try Self.remove(dir.appendingPathComponent(entry.name))
                    }
                }
                try PrivateStorage.fsyncDirectory(dir.path)
            }
            if try Self.exists(log, directory: true) {
                try Self.cleanTemps(log)
                try PrivateStorage.fsyncDirectory(log.path)
            }
            head.bytes = 0
            for seq in head.first..<(head.last + 1) {
                var row = try logRow(seq)
                if row.from.id == id {
                    // Also repeat on redo after the body was already blanked.
                    for peer in head.known where peer != id {
                        _ = head.counters[peer.key]?.dismiss(seq, last: head.last)
                    }
                    if !row.text.isEmpty {
                        row.text = ""
                        try Self.write(row, segment(seq))
                    }
                }
                head.bytes += try Data(contentsOf: segment(seq)).count
            }
        }
    }
}
