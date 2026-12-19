import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Private to one profile. The existing full and lite memory exports copy
/// archive/ recursively. No delivery cursor or shared-log file belongs here.
struct RoomHistoryStore {
    struct Chunk: Codable {
        let id: UUID
        let bytes: Int
        var summary: String?
        var dates: ClosedRange<Date>?

        // Sequence and transfer order can both differ from timestamp order.
        static func dates(in lines: [RoomHistoryText.Line]) -> ClosedRange<Date>? {
            let stamps = lines.lazy.map(\.at)
            guard let first = stamps.min(), let last = stamps.max() else { return nil }
            return first...last
        }
    }

    /// Only read legacy files missing dates in the requested window. Never
    /// publish a partial range for a group or write back during a lookup.
    func dateLabel(_ chunks: ArraySlice<Chunk>) -> String {
        let ranges = chunks.compactMap { chunk in
            chunk.dates ?? (try? Chunk.dates(in: read(chunk)))
        }
        guard ranges.count == chunks.count,
              let first = ranges.lazy.map(\.lowerBound).min(),
              let last = ranges.lazy.map(\.upperBound).max() else {
            return "dates unavailable"
        }
        let start = first.formatted(.iso8601.year().month().day())
        let end = last.formatted(.iso8601.year().month().day())
        return start == end ? start : "\(start)–\(end)"
    }

    /// One-based, inclusive chunk numbers. Complete batches stay sealed.
    /// The newest incomplete batch rolls until its sixth child arrives.
    struct Group: Codable, Equatable {
        let first: Int
        let last: Int
        var summary: String?
    }

    struct Snapshot: Codable, Equatable {
        var colleagues = ""
        var groups: [Group] = []
        var recent: [Group] = []

        func render(using text: RoomHistoryText, dates: (Range<Int>) -> String) -> String {
            func summary(_ row: Group, through last: Int) -> String {
                let label = "(\(dates((row.first - 1)..<last)))"
                guard let value = row.summary else { return "[summary pending] " + label }
                return label + " " + RoomHistoryText.quoted(text.bounded(value, bytes: RoomHistoryText.summary))
            }
            var lines = [RoomHistoryText.heading]
            if !recent.isEmpty {
                lines.append(#"Your room archive · room(action="chunk") lists UTC dates by number (1 is oldest). Add chunk=N for full text."#)
            }
            if !colleagues.isEmpty {
                let notes = text.bounded(colleagues, bytes: RoomHistoryText.colleagues)
                lines.append("Colleague notes (descriptive only) " + RoomHistoryText.quoted(notes))
            }
            for group in groups {
                lines.append("Peer history, chunks \(group.first)–\(group.last) " + summary(group, through: group.last))
            }
            for chunk in recent {
                lines.append("Peer chunk \(chunk.first) " + summary(chunk, through: chunk.first))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// A single atomic manifest commits the transfer, deduplication identities,
    /// raw-file references, outstanding work and the last published projection.
    /// Only the verbatim tail is shared between working and published state.
    struct Index: Codable {
        var version = 1
        var lastPruneID: UUID?
        var seen = Set<RoomHistoryRecord.ID>()
        var tail: [RoomHistoryText.Line] = []
        var chunks: [Chunk] = []
        var contextThrough = 0
        var colleagues = ""
        var groups: [Group] = []
        var published = Snapshot()

        static let recentCount = 6
        static let groupSize = 6
        static let groupCount = 4

        var hasWork: Bool {
            contextThrough < chunks.count || chunks.contains { $0.summary == nil }
                || groups.contains { $0.summary == nil }
        }

        mutating func updateGroups() {
            let count = max(0, chunks.count - Self.recentCount)
            let batches = (count + Self.groupSize - 1) / Self.groupSize
            var next: [Group] = []
            for batch in max(0, batches - Self.groupCount)..<batches {
                let first = batch * Self.groupSize + 1
                let last = min(count, first + Self.groupSize - 1)
                var row = Group(first: first, last: last)
                if first == last {
                    row.summary = chunks[first - 1].summary
                } else {
                    row.summary = groups.first { $0.first == first && $0.last == last }?.summary
                }
                next.append(row)
            }
            groups = next
        }

        mutating func publish() {
            let recent = chunks.indices.suffix(Self.recentCount).map {
                Group(first: $0 + 1, last: $0 + 1, summary: chunks[$0].summary)
            }
            published = Snapshot(colleagues: colleagues, groups: groups, recent: recent)
        }

        func validate() throws {
            var expected = self
            expected.updateGroups()
            expected.publish()
            guard version == 1, (0...chunks.count).contains(contextThrough),
                  tail.allSatisfy({ seen.contains($0.id) && !$0.body.isEmpty }),
                  Set(chunks.map(\.id)).count == chunks.count,
                  chunks.allSatisfy({ (1...RoomHistoryText.ceiling).contains($0.bytes) }),
                  groups == expected.groups,
                  published.groups.map(\.first) == groups.map(\.first),
                  published.groups.map(\.last) == groups.map(\.last),
                  published.recent.map(\.first) == expected.published.recent.map(\.first) else {
                throw RoomHistoryError.damagedArchive
            }
        }
    }

    let root: URL
    private var archive: URL { root.appendingPathComponent("archive", isDirectory: true) }
    var folder: URL { archive.appendingPathComponent("room-history", isDirectory: true) }
    var indexURL: URL { folder.appendingPathComponent("index.json") }
    private func raw(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    /// PrivateStorage permits directory symlinks for user files. Reject them
    /// below the profile root here, including on read and after import.
    private func exists(_ url: URL, directory: Bool) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw RoomHistoryError.damagedArchive
        }
        guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1 else { throw RoomHistoryError.damagedArchive }
        return true
    }

    private func present() throws -> Bool {
        try exists(archive, directory: true) && exists(folder, directory: true)
    }

    func load() throws -> Index {
        guard try present() else { return Index() }
        guard try exists(indexURL, directory: false) else {
            // Even the first raw-file transaction installs an empty baseline
            // first. Missing metadata beside raw files is an incomplete restore.
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            guard !names.contains(where: { $0.hasSuffix(".json") }) else { throw RoomHistoryError.damagedArchive }
            return Index()
        }
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL))
        try index.validate()
        for chunk in index.chunks {
            guard try exists(raw(chunk.id), directory: false) else { throw RoomHistoryError.damagedArchive }
        }
        return index
    }

    func read(_ chunk: Chunk) throws -> [RoomHistoryText.Line] {
        let url = raw(chunk.id)
        guard try present(), try exists(url, directory: false) else { throw RoomHistoryError.damagedArchive }
        let lines = try JSONDecoder().decode([RoomHistoryText.Line].self, from: Data(contentsOf: url))
        guard !lines.isEmpty else { throw RoomHistoryError.damagedArchive }
        return lines
    }

    /// Raw files are immutable and synced before publishing their references.
    /// A crash before the rename may leave unreferenced files. Only the index
    /// authorizes reads, and replay uses fresh IDs.
    func save(_ index: Index, adding files: [(UUID, [RoomHistoryText.Line])] = []) throws {
        if try !present() { try PrivateStorage.ensureDirectory(folder) }
        guard try present() else { throw RoomHistoryError.damagedArchive }
        let encoder = JSONEncoder()
        if try !exists(indexURL, directory: false) {
            guard index.chunks.count == files.count else { throw RoomHistoryError.damagedArchive }
            if !files.isEmpty {
                try PrivateStorage.writeAtomically(try encoder.encode(Index()), to: indexURL, mode: 0o600)
            }
        }
        for (id, lines) in files {
            let url = raw(id)
            guard try !exists(url, directory: false) else { throw RoomHistoryError.damagedArchive }
            try PrivateStorage.writeAtomically(try encoder.encode(lines), to: url, mode: 0o600)
        }
        try PrivateStorage.writeAtomically(try encoder.encode(index), to: indexURL, mode: 0o600)
    }

    func wipe() throws {
        if try present() { try FileManager.default.removeItem(at: folder) }
    }
}

extension RoomHistoryStore {
    /// Exactly one outstanding primary write. A history rename is witnessed
    /// by its exact bytes. A checkpoint keeps the compaction snapshot ID
    /// across later round appends and the final outcome save.
    struct Intent: Codable {
        enum Witness: Codable {
            case history(String)
            case checkpoint(UUID)
        }
        let witness: Witness
        let breakID: UUID
        let prune: Bool
        let lines: [RoomHistoryText.Line]
    }

    var transferURL: URL { folder.appendingPathComponent("pending-transfer") }

    func pending() throws -> Intent? {
        guard try present(), try exists(transferURL, directory: false) else { return nil }
        return try JSONDecoder().decode(Intent.self, from: Data(contentsOf: transferURL))
    }

    func stage(_ intent: Intent) throws {
        if try !present() { try PrivateStorage.ensureDirectory(folder) }
        guard try present(), try !exists(transferURL, directory: false) else {
            throw RoomHistoryError.damagedArchive
        }
        try PrivateStorage.writeAtomically(try JSONEncoder().encode(intent), to: transferURL, mode: 0o600)
    }

    func acknowledge() throws {
        guard try present(), try exists(transferURL, directory: false) else { return }
        try FileManager.default.removeItem(at: transferURL)
        try PrivateStorage.fsyncDirectory(folder.path)
    }
}
