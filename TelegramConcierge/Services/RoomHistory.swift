import Foundation

/// One owner per profile, under the same lifecycle gate as the conversation.
/// The caller chooses when pruning occurs and owns the job. No timer, wake,
/// independent background work or prompt invalidation originates here.
actor RoomHistory {
    struct Session: Equatable, Sendable {
        fileprivate let id = UUID()
    }

    struct Report: Sendable {
        var requests = 0
        var promptTokens = 0
        var completionTokens = 0
        var failed = 0
        var pending = false
        var busy = false
    }

    struct ChunkInfo: Sendable {
        let number: Int
        let bytes: Int
        let pending: Bool
    }

    private typealias Index = RoomHistoryStore.Index
    private let store: RoomHistoryStore
    private let summarize: RoomHistorySummarizer
    private let makeText: @Sendable () -> RoomHistoryText
    private var state: Index?
    private var generation: Session? = Session()
    private var worker: UUID?
    private var inlinePublication: UUID?
    private var rendered: RoomPrompt?

    init(archive: ConversationArchiveService) {
        store = RoomHistoryStore(root: StoragePaths.dataRoot)
        makeText = { RoomHistoryText(redactor: BashTools.SecretRedactor()) }
        summarize = { try await archive.roomHistoryReply($0) }
    }

    init(testRoot: URL, environment: [String: String] = [:], summarize: @escaping RoomHistorySummarizer) {
        store = RoomHistoryStore(root: testRoot)
        makeText = { RoomHistoryText(redactor: BashTools.SecretRedactor(environment: environment)) }
        self.summarize = summarize
    }

    /// Capture before obtaining a delivery snapshot or starting a prune job.
    func session() throws -> Session {
        guard let generation else { throw RoomHistoryError.replacementInProgress }
        return generation
    }

    private func current(_ session: Session) throws -> Index {
        guard generation == session else { throw RoomHistoryError.staleSession }
        if let state { return state }
        let loaded = try store.load()
        state = loaded
        return loaded
    }

    /// Invalidate outstanding snapshots and suspended model calls BEFORE
    /// replacing archive/. Resume after the final apply or rollback.
    func suspendForReplacement() {
        generation = nil
        state = nil
        rendered = nil
        worker = nil
        inlinePublication = nil
    }

    func resumeAfterReplacement() throws {
        suspendForReplacement()
        state = try store.load()
        generation = Session()
    }

    func wipe() throws {
        suspendForReplacement()
        try store.wipe()
        generation = Session()
    }

    private func save(_ index: Index, adding files: [(UUID, [RoomHistoryText.Line])] = []) throws {
        do {
            try store.save(index, adding: files)
            state = index
        } catch {
            // Even the directory durability barrier after rename can fail.
            // Never overwrite an uncertain commit from a cached older index.
            state = nil
            rendered = nil
            inlinePublication = nil
            throw error
        }
    }

    /// Return nil to omit even the section separator. Reading a pending view
    /// seals it, including during an inline call suspended at the provider.
    func prompt(enabled: Bool, in session: Session) throws -> String? {
        guard enabled else { return nil }
        let index = try current(session)
        inlinePublication = nil
        guard !index.tail.isEmpty || !index.chunks.isEmpty else { return nil }
        if let rendered { return rendered.section }
        let text = makeText()
        let value = index.published.render(using: text) + "\n" + text.render(index.tail)
        let section = MarkerNeutralizer.escape(value)
        rendered = RoomPrompt(section: section)
        return section
    }

    /// Seal only the published text. Pending work, raw chunk files and
    /// the seen set are not additional prompt content.
    func capturePrompt() throws -> RoomPrompt {
        guard try prompt(enabled: true, in: session()) != nil, let rendered else {
            return RoomPrompt(section: nil)
        }
        return rendered
    }

    func chunks(in session: Session) throws -> [ChunkInfo] {
        try current(session).chunks.enumerated().map {
            ChunkInfo(number: $0.offset + 1, bytes: $0.element.bytes, pending: $0.element.summary == nil)
        }
    }

    /// One-based, chronological. Returns tool content, never a user annotation.
    func readChunk(_ number: Int, in session: Session) throws -> String? {
        let index = try current(session)
        guard number > 0, number <= index.chunks.count else { return nil }
        let lines = try store.read(index.chunks[number - 1])
        return MarkerNeutralizer.escape(RoomHistoryText.heading + "\nPeer chunk \(number)\n" + makeText().render(lines))
    }

    /// The sole non-prune exception. Append only departed top-level wakes,
    /// without cutting a chunk or publishing completed background work.
    @discardableResult
    func commitConversationChunk(_ change: RoomHistoryChange, in session: Session) throws -> Int {
        try transfer(change, prune: false, in: session) ?? 0
    }

    /// Commit only after the actual prune (including manual and compaction).
    /// Call finishPending in that job. Results become visible next prune.
    @discardableResult
    func commitPrune(_ change: RoomHistoryChange, in session: Session) throws -> Int {
        try transfer(change, prune: true, in: session) ?? 0
    }

    /// nil means no break to publish. A replay after a lost acknowledgement
    /// must not expose work that completed since the original break.
    private func transfer(_ change: RoomHistoryChange, prune: Bool, in session: Session) throws -> Int? {
        var index = try current(session)
        if prune && change.breakID == index.lastPruneID { return nil }
        var needed = change.before.subtracting(change.after).subtracting(index.seen)
        let text = makeText()
        var accepted = 0
        for record in change.records where needed.remove(record.id) != nil {
            guard prune || record.source == .topLevel else { continue }
            index.tail.append(try text.line(record))
            index.seen.insert(record.id)
            accepted += 1
        }
        guard needed.isEmpty else { throw RoomHistoryError.missingRecord }
        guard accepted > 0 || (prune && !index.seen.isEmpty) else { return nil }

        var files: [(UUID, [RoomHistoryText.Line])] = []
        if prune {
            index.lastPruneID = change.breakID
            let cut = try text.partition(index.tail)
            index.tail = cut.tail
            for lines in cut.chunks {
                let id = UUID()
                let bytes = text.render(lines).utf8.count
                guard bytes <= RoomHistoryText.ceiling else { throw RoomHistoryError.invalidRecord }
                files.append((id, lines))
                index.chunks.append(.init(id: id, bytes: bytes))
            }
            index.updateGroups()
            index.publish()
        }
        try save(index, adding: files)
        inlinePublication = nil
        rendered = nil
        return accepted
    }

    /// Inline mode may publish within this same break, provided no request
    /// has already observed its pending view and no other break intervened.
    func pruneInline(_ change: RoomHistoryChange, in session: Session) async throws -> Report {
        guard try transfer(change, prune: true, in: session) != nil else {
            return try await finishPending(in: session)
        }
        let ticket = UUID()
        inlinePublication = ticket
        defer { if inlinePublication == ticket { inlinePublication = nil } }
        let report = try await finishPending(in: session)
        if inlinePublication == ticket, report.requests > 0 {
            var index = try current(session)
            index.publish()
            try save(index)
            rendered = nil
        }
        return report
    }

    private func generate(_ request: RoomHistoryRequest, in session: Session,
                          report: inout Report) async throws -> String? {
        guard generation == session else { throw RoomHistoryError.staleSession }
        try Task.checkCancellation()
        report.requests += 1
        let reply: RoomHistoryReply
        do {
            reply = try await summarize(request)
        } catch {
            guard generation == session else { throw RoomHistoryError.staleSession }
            try Task.checkCancellation()
            if error is CancellationError { throw CancellationError() }
            report.failed += 1
            return nil
        }
        guard generation == session else { throw RoomHistoryError.staleSession }
        try Task.checkCancellation()
        report.promptTokens += min(1_000_000_000, max(0, reply.promptTokens ?? 0))
        report.completionTokens += min(1_000_000_000, max(0, reply.completionTokens ?? 0))
        let limit = request.kind == .colleagues ? RoomHistoryText.colleagues : RoomHistoryText.summary
        let value = makeText().bounded(reply.text, bytes: limit)
        guard !reply.cutOff, !value.isEmpty else {
            report.failed += 1
            return nil
        }
        return value
    }

    /// Retry after restart or at a prune. Each missing artifact gets at most
    /// one attempt per pass. A failed notes update blocks later notes only.
    /// No provider error text escapes into the prompt, diagnostics or store.
    func finishPending(in session: Session) async throws -> Report {
        let start = try current(session)
        guard start.hasWork else { return Report() }
        guard worker == nil else { return Report(pending: true, busy: true) }
        let ticket = UUID()
        worker = ticket
        defer { if worker == ticket { worker = nil } }
        let text = makeText()
        var report = Report()

        for i in start.chunks.indices {
            var index = try current(session)
            let chunk = index.chunks[i]
            guard chunk.summary == nil || index.contextThrough == i else { continue }
            let source = text.render(try store.read(chunk))
            if chunk.summary == nil,
               let summary = try await generate(.summary(source, meta: false), in: session, report: &report) {
                index = try current(session)
                index.chunks[i].summary = summary
                index.updateGroups()
                try save(index)
            }
            guard index.contextThrough == i else { continue }
            let request = UserContextStructurer.colleagueRequest(
                existing: text.bounded(index.colleagues, bytes: RoomHistoryText.colleagues), source: source)
            if let notes = try await generate(request, in: session, report: &report) {
                index = try current(session)
                if notes != "UNCHANGED" { index.colleagues = notes }
                index.contextThrough = i + 1
                try save(index)
            }
        }

        for group in start.groups where group.summary == nil && group.first < group.last {
            var index = try current(session)
            guard index.groups.contains(group) else { continue }
            var children: [String] = []
            for number in group.first...group.last {
                guard let summary = index.chunks[number - 1].summary else { break }
                let value = text.bounded(summary, bytes: RoomHistoryText.summary)
                children.append("Peer chunk \(number) " + RoomHistoryText.quoted(value))
            }
            guard children.count == group.last - group.first + 1 else { continue }
            let request = RoomHistoryRequest.summary(children.joined(separator: "\n"), meta: true)
            if let summary = try await generate(request, in: session, report: &report) {
                index = try current(session)
                guard let offset = index.groups.firstIndex(of: group) else { continue }
                index.groups[offset].summary = summary
                try save(index)
            }
        }
        report.pending = try current(session).hasWork
        return report
    }
}
