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
        print("Room history checks passed")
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
