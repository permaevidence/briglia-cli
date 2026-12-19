import ArgumentParser
import Foundation

/// Synthetic records, a scripted model and a fresh private root per scenario.
/// No provider, profile selection, credentials or delivery store required.
struct RoomHistorySelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__room-history-selftest",
        abstract: "Internal: verify private peer archives and summary publication.",
        shouldDisplay: false
    )

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    func check(_ ok: Bool, _ why: String, line: Int = #line) throws {
        if !ok { throw Failure(description: "Room history check at line \(line) failed — \(why)") }
    }

    actor Fake {
        var requests: [RoomHistoryRequest] = []
        private var replies: [RoomHistoryReply?]
        private var next: (@Sendable () async throws -> Void)?

        init(_ replies: [RoomHistoryReply?] = []) { self.replies = replies }

        func onNext(_ body: @escaping @Sendable () async throws -> Void) { next = body }

        func reply(_ request: RoomHistoryRequest) async throws -> RoomHistoryReply {
            requests.append(request)
            if let action = next {
                next = nil
                try await action()
            }
            if !replies.isEmpty {
                guard let reply = replies.removeFirst() else { throw Failure(description: "synthetic outage") }
                return reply
            }
            let artifact: String
            switch request.kind {
            case .chunk: artifact = "exchange \(requests.count)"
            case .meta: artifact = "older exchanges \(requests.count)"
            case .colleagues: artifact = "peer roles \(requests.count)"
            }
            return RoomHistoryReply(text: artifact, promptTokens: 11, completionTokens: 7)
        }
    }

    func engine(_ root: URL, _ fake: Fake, environment: [String: String] = [:]) -> RoomHistory {
        RoomHistory(testRoot: root, environment: environment) { try await fake.reply($0) }
    }

    func row(_ number: Int, _ body: String, _ source: RoomHistoryRecord.Source = .received,
             log: String = "A", from: String = "Blue", to: String = "Green") -> RoomHistoryRecord {
        RoomHistoryRecord(id: .init(log: log, seq: UInt64(number)),
                          at: Date(timeIntervalSince1970: 1_700_000_000 + Double(number)),
                          source: source, from: from, to: [to], text: body)
    }

    func departure(_ records: [RoomHistoryRecord]) -> RoomHistoryChange {
        RoomHistoryChange(before: Set(records.map(\.id)), after: [], records: records)
    }

    func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("room-history-" + UUID().uuidString)
        try PrivateStorage.ensureDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        try await bursts(root)
        try await visibility(root.appendingPathComponent("visible"))
        try await retries(root.appendingPathComponent("pending"))
        try await transitions(root.appendingPathComponent("groups"))
        try await hostile(root.appendingPathComponent("hostile"))
        try await lifecycle(root.appendingPathComponent("lifecycle"))
        try await transferOrder(root.appendingPathComponent("transfer-order"))
        try await archiveDates(root.appendingPathComponent("archive-dates"))
        print("Room history checks passed")
    }

    func archiveDates(_ root: URL) async throws {
        let store = RoomHistoryStore(root: root)
        let history = engine(root, Fake())
        let session = try await history.session()
        let midnight = Date(timeIntervalSince1970: 1_704_067_200)
        let long = String(repeating: "m", count: 44_000)
        func message(_ seq: UInt64, _ seconds: TimeInterval, _ body: String) -> RoomHistoryRecord {
            RoomHistoryRecord(id: .init(log: "dates", seq: seq), at: midnight.addingTimeInterval(seconds),
                              source: .received, from: "Blue", to: ["Green"], text: body)
        }
        try await history.commitPrune(departure([message(10, 0, long)]), in: session)
        // Both extrema are interior rows, received late. The split message
        // spans chunks 2 and 3, with its original timestamp on both sides.
        let late = [message(1, 10, "inside"), message(2, 86_400, "latest"),
                    message(3, -1, "earliest"), message(11, 30, long)]
        try await history.commitPrune(departure(late), in: session)
        try await history.commitPrune(departure([message(12, 86_399, long)]), in: session)
        let cut = try store.load()
        try check(cut.chunks.map(\.dates) == [
            midnight...midnight,
            midnight.addingTimeInterval(-1)...midnight.addingTimeInterval(86_400),
            midnight.addingTimeInterval(30)...midnight.addingTimeInterval(86_399)
        ], "chunk dates use actual extrema including split continuations")
        let early = try await history.capturePrompt().section ?? ""
        try check(early.contains("Peer chunk 2 [summary pending] (2023-12-31–2024-01-02)") &&
                  early.contains("Peer chunk 3 [summary pending] (2024-01-01)") &&
                  early.contains("2024-01-01T23:59:59Z"), "UTC ranges, single days and verbatim timestamps")

        for n in 13...18 {
            try await history.commitPrune(departure([message(UInt64(n), 100, long)]), in: session)
        }
        let pending = try await history.capturePrompt()
        try check(pending.section?.contains("Peer history, chunks 1–3 [summary pending] (2023-12-31–2024-01-02)") == true,
                  "pending meta dates include interior chunks")
        let report = try await history.finishPending(in: session)
        let restarted = engine(root, Fake())
        let fresh = try await restarted.session()
        let staged = try await restarted.capturePrompt()
        try check(!report.pending && staged == pending, "unpublished summaries preserve dated prompt bytes across restart")
        try check(try await restarted.prompt(enabled: false, in: fresh) == nil, "solo hides populated date guide")
        try await restarted.commitPrune(.empty, in: fresh)
        let published = try await restarted.capturePrompt().section ?? ""
        try check(published.contains(#"Peer history, chunks 1–3 (2023-12-31–2024-01-02) "older exchanges"#) &&
                  published.contains(#"Peer chunk 9 (2024-01-01) "exchange"#) &&
                  !published.contains("[summary pending]"), "published headings retain the same date coverage")
    }

    func transferOrder(_ root: URL) async throws {
        let store = RoomHistoryStore(root: root)
        let model = Fake()
        let history = engine(root, model)
        let session = try await history.session()
        let sent = row(90, "earlier send", .sent)
        let receipt = row(8, "delayed receipt")
        try await history.commitPrune(departure([sent]), in: session)
        try await history.commitPrune(departure([receipt]), in: session)
        try check(try store.load().tail.map(\.id) == [receipt.id, sent.id], "late receipt precedes send")

        // The second wake arrives after the overrun but sorts ahead of it.
        let body = (0..<20_000).map { "wake-\($0)🍃" }.joined()
        let overrun = row(70, body, .topLevel)
        let queued = row(4, "later wake", .topLevel)
        try await history.commitConversationChunk(departure([overrun]), in: session)
        try await history.commitConversationChunk(departure([queued]), in: session)
        let waiting = try store.load()
        try check(waiting.chunks.isEmpty && waiting.tail.map(\.id) == [queued.id, receipt.id, overrun.id, sent.id],
                  "archive keeps both wakes in sequence without cutting")
        try check(await model.requests.isEmpty, "no model work for queued wakes")

        let restart = engine(root, model)
        let fresh = try await restart.session()
        let late = row(2, "last receipt")
        let epoch = row(4, "restarted numbering", log: "B")
        let change = departure([late, queued, epoch, overrun, late])
        try check(try await restart.commitPrune(change, in: fresh) == 2, "only new identities transfer")
        let saved = try store.load()
        let text = RoomHistoryText(redactor: BashTools.SecretRedactor(environment: [:]))
        let kept = text.render(saved.tail).utf8.count
        try check(saved.tail.map(\.id) == [late.id, queued.id, epoch.id, overrun.id] &&
                  saved.tail.last?.continuation == true && (20_000..<40_000).contains(kept),
                  "retain by transfer, display by sequence with stable ties")
        let older = try saved.chunks.flatMap { try store.read($0) }
        try check(saved.chunks.count == 2 && saved.chunks.allSatisfy { (20_000...160_000).contains($0.bytes) } &&
                  older.map(\.id) == [receipt.id, overrun.id, overrun.id, sent.id],
                  "older records in sequence across bounded chunks")
        let originals = [sent, receipt, overrun, queued, late, epoch]
        let pieces = Dictionary(grouping: older + saved.tail, by: \.id)
        try check(saved.seen == Set(originals.map(\.id)) && Set(pieces.keys) == saved.seen, "exact identity coverage")
        for record in originals {
            let lines = pieces[record.id] ?? []
            try check(lines.first?.continuation == false && lines.dropFirst().allSatisfy(\.continuation) &&
                      lines.map(\.body).joined().utf8.elementsEqual(record.text.utf8),
                      "reconstruct each transferred body exactly once")
        }
        let replay = engine(root, model)
        let resumed = try await replay.session()
        try check(try await replay.commitPrune(change, in: resumed) == 0, "restart skips replayed break")
        let again = try store.load()
        try check(again.chunks.map(\.id) == saved.chunks.map(\.id) && again.tail.map(\.id) == saved.tail.map(\.id),
                  "replay preserves sealed chunks and stable tail")
    }

    func bursts(_ root: URL) async throws {
        for (tokens, count) in [(4_000, 0), (6_000, 0), (10_000, 1), (30_000, 1), (90_000, 3), (170_000, 5)] {
            let folder = root.appendingPathComponent("burst-\(tokens)")
            let model = Fake()
            let history = engine(folder, model)
            let session = try await history.session()
            let body = "opening" + String(repeating: "abcd", count: tokens) + "closing"
            let report = try await history.pruneInline(departure([row(1, body)]), in: session)
            let chunks = try await history.chunks(in: session)
            try check(chunks.count == count && chunks.allSatisfy {
                !$0.pending && $0.bytes >= 19_999 && $0.bytes <= 160_000
            }, "bounded split at \(tokens)")
            try check(report.requests == count * 2 && report.promptTokens == count * 22 &&
                      report.completionTokens == count * 14 && !report.pending, "usage and jobs at \(tokens)")
            let store = RoomHistoryStore(root: folder)
            let saved = try store.load()
            let archived = try saved.chunks.flatMap { try store.read($0) }
            try check((archived + saved.tail).map(\.body).joined() == body, "no gap or overlap at \(tokens)")
            let text = RoomHistoryText(redactor: BashTools.SecretRedactor(environment: [:]))
            let kept = text.render(saved.tail).utf8.count
            try check(kept < 40_000 && (count == 0 || kept >= 19_999), "verbatim budget")
            let calls = await model.requests
            try check(calls.filter { $0.kind == .chunk }.allSatisfy { $0.input.utf8.count <= 160_000 },
                      "model receives a bounded full source")
            let view = try await history.prompt(enabled: true, in: session) ?? ""
            try check(view.contains("closing") && !view.contains("[summary pending]"), "inline publication")
            if count > 0 {
                try check(calls.first?.input.contains("opening") == true && !view.contains("opening"),
                          "older text lives in the chunk")
            }
        }

        let codec = RoomHistoryText(redactor: BashTools.SecretRedactor(environment: [:]))
        let text = String(repeating: "a\n\\\"🍃e\u{301}", count: 32_000)
        let result = try codec.partition([codec.line(row(2, text))])
        let combined = (result.chunks.flatMap { $0 } + result.tail).map(\.body).joined()
        try check(combined.utf8.elementsEqual(text.utf8) &&
                  result.chunks.allSatisfy { codec.render($0).utf8.count <= 160_000 }, "scalar-safe quoting and cuts")
    }

    func visibility(_ root: URL) async throws {
        let model = Fake()
        let history = engine(root, model)
        let session = try await history.session()
        try check(try await history.prompt(enabled: true, in: session) == nil, "empty section omitted")
        let sent = row(1, "own exchange", .sent)
        let received = row(2, "still on screen")
        let wake = row(3, String(repeating: "w", count: 60_000), .topLevel)
        let outside = row(4, "never visible")
        let change = RoomHistoryChange(before: [sent.id, received.id], after: [received.id],
                                       records: [sent, received, outside, sent])
        try check(try await history.commitPrune(change, in: session) == 1, "only departed, once")
        let view = try await history.prompt(enabled: true, in: session) ?? ""
        try check(view.contains("Peer sent") && view.contains("own exchange") &&
                  !view.contains(received.text) && !view.contains(outside.text), "no preview or duplication")
        try check(try await history.prompt(enabled: false, in: session) == nil, "single assistant omitted")
        try check(try await history.commitConversationChunk(departure([received, wake]), in: session) == 1,
                  "only the top-level exception")
        let long = try await history.prompt(enabled: true, in: session) ?? ""
        try check(long.contains(wake.text) && !long.contains(received.text), "overrun retained verbatim")
        try check(await model.requests.isEmpty, "no model call at conversation chunk")
        let restart = engine(root, model)
        let fresh = try await restart.session()
        try check(try await restart.commitConversationChunk(departure([wake]), in: fresh) == 0, "restart dedup")
        let otherLog = row(1, "other epoch", log: "B")
        try check(try await restart.commitPrune(departure([sent, received, wake, otherLog]), in: fresh) == 2,
                  "log identity and holes")
        let updated = try await restart.prompt(enabled: true, in: fresh) ?? ""
        try check(updated.contains("other epoch") && updated.contains(received.text) &&
                  updated.contains("[summary pending]") && !updated.contains(wake.text), "next prune cuts excess")
        do {
            try await restart.commitPrune(.init(before: [outside.id], after: [], records: []), in: fresh)
            throw Failure(description: "missing snapshot silently accepted")
        } catch RoomHistoryError.missingRecord {}
    }

    func retries(_ root: URL) async throws {
        let fake = Fake([nil, RoomHistoryReply(text: " "), RoomHistoryReply(text: "partial", cutOff: true),
                         RoomHistoryReply(text: "notes survive")])
        let first = engine(root, fake)
        let session = try await first.session()
        let delta = departure([row(1, String(repeating: "a", count: 55_000))])
        try await first.commitPrune(delta, in: session)
        let pending = try await first.prompt(enabled: true, in: session)
        let failure = try await first.finishPending(in: session)
        try check(failure.failed == 2 && failure.pending, "exception and empty result remain pending")
        let restarted = engine(root, fake)
        let fresh = try await restarted.session()
        let retry = try await restarted.finishPending(in: fresh)
        try check(retry.failed == 1 && retry.pending, "cut-off result stays pending")
        let done = try await restarted.finishPending(in: fresh)
        try check(done.requests == 1 && !done.pending, "completed notes never repeated")
        try check(try await restarted.prompt(enabled: true, in: fresh) == pending, "no publication on completion")
        let third = engine(root, fake)
        let thirdSession = try await third.session()
        try check(try await third.prompt(enabled: true, in: thirdSession) == pending, "restart preserves committed view")
        try check(try await third.commitPrune(delta, in: thirdSession) == 0, "lost acknowledgement replay")
        try check(try await third.prompt(enabled: true, in: thirdSession) == pending, "replay cannot publish late work")
        try await third.commitConversationChunk(departure([row(2, "wake exception", .topLevel)]), in: thirdSession)
        let appended = try await third.prompt(enabled: true, in: thirdSession) ?? ""
        try check(appended.hasPrefix((pending ?? "") + "\n") && !appended.contains("notes survive"),
                  "exception appends without exposing results")
        try await third.commitPrune(.empty, in: thirdSession)
        let published = try await third.prompt(enabled: true, in: thirdSession) ?? ""
        try check(published.contains("notes survive") && published.contains("exchange") &&
                  !published.contains("partial") && !published.contains("[summary pending]"), "break publishes")
        try check(try await third.finishPending(in: thirdSession).requests == 0, "recovery idempotent")
    }
}
