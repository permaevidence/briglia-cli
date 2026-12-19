import Foundation

/// A handle is pinned to one registry generation, across changes of display
/// name and process lease. All text here is raw peer data. Only the eventual
/// renderer may quote/escape it. Nothing here creates a user annotation.
struct AssistantRoom {
    static let maxTextBytes = 16 * 1024
    static let maxPage = 100
    static let logByteLimit = 8 * 1024 * 1024
    static let logRecordLimit = 4096

    struct ID: Hashable, Codable {
        let profile: String
        let generation: String

        init(_ record: AssistantRegistry.Record) {
            profile = record.name
            generation = record.generation
        }

        var valid: Bool {
            AssistantProfile.isValidName(profile) &&
                UUID(uuidString: generation)?.uuidString.lowercased() == generation
        }

        var key: String { "\(profile)-\(generation)" }
    }

    struct Member: Codable, Equatable {
        let id: ID
        let displayName: String

        init(_ record: AssistantRegistry.Record) {
            id = ID(record)
            displayName = record.displayName
        }
    }

    struct Message: Codable, Equatable, Identifiable {
        let seq: Int64
        let id: UUID
        let at: Date
        let from: Member
        let to: [Member]
        let wake: Bool
        var text: String     // empty only for a wiped shared row

        func involves(_ id: AssistantRoom.ID) -> Bool {
            from.id == id || to.contains { $0.id == id }
        }
    }

    enum Presence { case working, idle, offline }
    enum Status: String, Codable { case working, wakeRequested, nextTurn, notRunning }

    struct Delivery: Codable, Equatable {
        let recipient: Member
        let status: Status
    }

    /// The original decision, including for a retry after rename or deletion.
    /// No message body in the retry index. A requested wake is not a wake receipt.
    struct Receipt: Codable, Equatable {
        let seq: Int64
        let id: UUID
        let at: Date
        let from: Member
        let deliveries: [Delivery]
        let wake: Bool
    }

    struct Drop: Codable, Equatable {
        enum Reason: String, Codable { case deleted, wiped }
        let seq: Int64
        let id: UUID
        let recipient: Member
        let reason: Reason

        var filename: String { "d-\(seq)-\(recipient.id.key)" }
    }

    struct Filter {
        var from: ID? = nil
        var to: ID? = nil
        var containing: String? = nil

        func matches(_ row: Message) -> Bool {
            if let from, row.from.id != from { return false }
            if let to, !row.to.contains(where: { $0.id == to }) { return false }
            if let containing, !containing.isEmpty, row.text.range(of: containing, options: .caseInsensitive) == nil { return false }
            return true
        }
    }

    struct Page {
        let messages: [Message]
        let oldestRetained: Int64
        let latest: Int64
        let more: Bool
    }

    struct Batch {
        let messages: [Message]
        let more: Bool
        let hasWake: Bool    // across the entire queue, including later pages
    }

    struct Others: Equatable {
        let total: Int64
        let unseen: Int64
    }

    enum Failure: Error, Equatable {
        case unavailable, busy, damaged, invalidRequest, staleBatch, conflictingRetry
        case unknownNames([String], valid: [String])
    }

    let owner: ID
    let disk: Disk
    let dataRoot: URL
    private let lease: MemberLease?
    private let presence: (Member) -> Presence

    /// The normal tool/polling entry point. No files are created on lookup.
    static func current(requirePeers: Bool = true) throws -> Self? {
        guard let lease = MemberEntry.current, lease.held, lease.sidecar.role == "assistant",
              lease.sidecar.profile == AssistantProfile.selectedName,
              let doc = try AssistantRegistry.read(.live),
              !requirePeers || doc.records.filter({ $0.state == "active" }).count > 1,
              let mine = doc.record(lease.sidecar.profile), mine.state == "active",
              AssistantProfile.isDefault || mine.generation == MemberEntry.generation else { return nil }
        return try Self(record: mine, registry: .live, dataRoot: StoragePaths.dataRoot, lease: lease)
    }

    /// For local memory operations, including after the last peer left.
    static func local() throws -> Self? {
        guard let record = try AssistantRegistry.read(.live)?.record(AssistantProfile.selectedName),
              record.state == "active" else { return nil }
        return try Self(record: record, registry: .live, dataRoot: StoragePaths.dataRoot, lease: nil)
    }

    /// After the registry has committed a removal (and released its lock).
    /// Also performed automatically on room access, including after a crash.
    static func reconcile(registry: AssistantRegistry.Paths = .live) throws {
        let disk = Disk(registry: registry)
        guard try Disk.exists(disk.root, directory: true) else { return }
        try disk.locked { _, _ in }
    }

    init(record: AssistantRegistry.Record, registry: AssistantRegistry.Paths, dataRoot: URL,
         lease: MemberLease?, byteLimit: Int = logByteLimit, recordLimit: Int = logRecordLimit,
         presence: @escaping (Member) -> Presence = AssistantRoom.boardPresence) throws {
        owner = ID(record)
        guard owner.valid, byteLimit > 0, recordLimit > 0 else { throw Failure.invalidRequest }
        disk = Disk(registry: registry, byteLimit: byteLimit, recordLimit: recordLimit)
        self.dataRoot = dataRoot
        self.lease = lease
        self.presence = presence
    }

    // The board's activity window is an estimate. Polling owns the actual wake.
    static func boardPresence(_ member: Member) -> Presence {
        let id = member.id
        guard let dir = MemberLeases.directory(profile: id.profile, generation: id.generation) else { return .offline }
        let users = MemberLeases.users(dir, assistantsOnly: true)
        guard !users.isEmpty else { return .offline }
        if let entry = AssistantBoard.read(MultiAssistant.Paths.live.boardFile(id.profile)),
           entry.profile == id.profile,
           users.contains(where: { $0.uuid == entry.lease && $0.sidecar?.incarnation == entry.incarnation }),
           (-300...BoardEntry.activeWindow).contains(MultiAssistant.now.timeIntervalSince(entry.lastActiveAt)) {
            return .working
        }
        return .idle
    }

    var hasAssistantLease: Bool {
        guard let lease, lease.held, lease.sidecar.role == "assistant",
              lease.sidecar.profile == owner.profile else { return false }
        return owner.profile == AssistantProfile.defaultName || lease.directory.lastPathComponent == owner.generation
    }

    func access<T>(asAssistant: Bool = false, waitSeconds: Double = 10,
                   _ body: (inout Head, [Member], Member) throws -> T) throws -> T {
        try disk.locked(waitSeconds: waitSeconds) { head, members in
            guard let me = members.first(where: { $0.id == owner }) else { throw Failure.unavailable }
            if asAssistant {
                guard members.count > 1, hasAssistantLease else { throw Failure.unavailable }
            }
            try finishLocalWipe(&head)
            return try body(&head, members, me)
        }
    }

    /// Persist the key with the tool invocation before calling. Retry the
    /// identical request on any ambiguous error, even after a process restart.
    func send(to names: [String], text: String, wake: Bool, key: String,
              checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> Receipt {
        guard !names.isEmpty, names.count < AssistantProfile.maxProfiles,
              names.allSatisfy({ $0.utf8.count <= 1024 }),
              !key.isEmpty, key.utf8.count <= 256, text.utf8.count <= Self.maxTextBytes,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalidRequest }

        func normalize(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let targets = names.map(normalize)
        let token = RuntimeFS.sha256(Data(key.utf8))
        let digest = RuntimeFS.sha256(try MultiAssistant.encoder.encode([wake ? "1" : "0", text] + targets))
        return try access(asAssistant: true) { head, members, me in
            try saveSent()
            if let retry = try disk.retry(owner, token) {
                guard retry.digest == digest else { throw Failure.conflictingRetry }
                return retry.receipt
            }
            let peers = members.filter { $0.id != owner }
            let bad = names.filter { name in peers.filter { normalize($0.displayName) == normalize(name) }.count != 1 }
            guard bad.isEmpty else { throw Failure.unknownNames(bad, valid: peers.map(\.displayName).sorted()) }
            var deliveries: [Delivery] = []
            for target in targets {
                guard let peer = peers.first(where: { normalize($0.displayName) == target }),
                      !deliveries.contains(where: { $0.recipient.id == peer.id }) else { continue }
                let status: Status
                switch presence(peer) {
                case .working: status = .working
                case .idle: status = wake ? .wakeRequested : .nextTurn
                case .offline: status = .notRunning
                }
                deliveries.append(Delivery(recipient: peer, status: status))
            }
            guard head.last < Int64.max - 1 else { throw Failure.damaged }
            let now = Date(timeIntervalSince1970: floor(MultiAssistant.now.timeIntervalSince1970))
            let receipt = Receipt(seq: head.last + 1, id: UUID(), at: now,
                                  from: me, deliveries: deliveries, wake: wake)
            let retry = Retry(token: token, digest: digest, receipt: receipt)
            try disk.append(retry, text: text, members: members, head: &head, checkCancellation: checkCancellation)
            try saveSent()
            return receipt
        }
    }

    /// Exclusive cursors. Newest page by default, always returned in log
    /// order. Pass after: 0 to start at the oldest retained row and go forward.
    func read(after: Int64? = nil, before: Int64? = nil, limit: Int = 30,
              filter: Filter = Filter()) throws -> Page {
        try access { head, _, _ in
            try Self.validate(limit: limit, after: after, before: before)
            let lower = max(head.first, (after ?? 0) + 1)
            let upper = min(head.last, (before ?? Int64.max) - 1)
            var rows: [Message] = []
            let forward = after != nil
            var seq = forward ? lower : upper
            while seq >= lower && seq <= upper && rows.count <= limit {
                let row = try disk.logRow(seq)
                if filter.matches(row) { rows.append(row) }
                seq += forward ? 1 : -1
            }
            let more = rows.count > limit
            if more { rows.removeLast() }
            if !forward { rows.reverse() }
            return Page(messages: rows, oldestRetained: head.first, latest: head.last, more: more)
        }
    }

    static func validate(limit: Int, after: Int64? = nil, before: Int64? = nil) throws {
        guard (1...maxPage).contains(limit), (after ?? 0) >= 0, after != Int64.max,
              (before ?? 1) > 0 else { throw Failure.invalidRequest }
    }

    /// No bodies, no scan and no side effects on the read cursor.
    func others() throws -> Others {
        try access { head, _, _ in
            let counter = head.counters[owner.key] ?? Counter()
            return Others(total: counter.total, unseen: counter.total - counter.seen)
        }
    }

    func markOthersRead(through total: Int64) throws {
        try access { head, _, _ in
            var counter = head.counters[owner.key] ?? Counter()
            guard total >= 0, total <= counter.total else { throw Failure.invalidRequest }
            counter.seen = max(counter.seen, total)
            head.counters[owner.key] = counter
            try disk.store(head)
        }
    }

    func pending(limit: Int = 30) throws -> Batch {
        try Self.validate(limit: limit)
        return try access(asAssistant: true) { _, _, _ in
            try disk.pending(owner, limit: limit)
        }
    }

    /// The callback must synchronously save the conversation with these IDs,
    /// deduplicating any IDs already saved. Throw to leave the batch pending.
    /// No reentry, network or model work under this lock. Wipe cannot race
    /// the recheck and save. An interrupted ack can repeat the callback.
    func deliver(_ batch: Batch, persist: ([Message]) throws -> Void) throws {
        guard !batch.messages.isEmpty else { return }
        try Self.validate(limit: batch.messages.count)
        try access(asAssistant: true) { _, _, _ in
            let rows = try disk.pending(owner, limit: batch.messages.count).messages
            guard rows == batch.messages else { throw Failure.staleBatch }
            try commitDelivery(rows, persist: persist)
        }
    }

    /// Caller holds the room lock and has selected the rows under it.
    func commitDelivery(_ rows: [Message], persist: ([Message]) throws -> Void) throws {
        try persist(rows)
        try saveHistory(rows)
        try disk.ack(owner, rows: rows, sent: false)
    }

    func drops(limit: Int = 30) throws -> [Drop] {
        try Self.validate(limit: limit)
        return try access { _, _, _ in try disk.drops(owner, limit: limit) }
    }

    func acknowledgeDrops(_ drops: [Drop]) throws {
        try access { _, _, _ in try disk.ackDrops(owner, drops) }
    }

    /// Repeating a wipe is safe while the lifecycle gate is held.
    func wipe() throws {
        try access { head, _, _ in
            try disk.retire(owner, reason: .wiped, head: &head)
            try finishLocalWipe(&head)
        }
    }
}
