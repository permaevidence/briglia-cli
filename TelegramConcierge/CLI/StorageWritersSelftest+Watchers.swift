import Foundation

extension StorageWritersSelftest {
    /// Pure rules of the native watcher modes: which IDs are remembered, and
    /// the first line that stops a version without them.
    static func nativeWatcherRules(check: (String, Bool, String) -> Void) throws {
        let digest: (String) -> String = { $0 }
        func feed(_ ids: some Sequence<Int>) -> String { "[" + ids.map { "{\"id\":\"n\($0)\"}" }.joined(separator: ",") + "]" }
        let limit = WatcherDetector.maximumIDs
        // A long-lived feed goes past the limit and keeps working. Samples
        // stay small, as a real feed's do.
        var detector = try WatcherDetector(mode: .new_items).observe(feed(0..<100), truncated: false, digest: digest).next
        var fired = 0
        for start in stride(from: 100, to: limit + 1000, by: 100) {
            let step = try detector.observe(feed(start - 100..<start + 100), truncated: false, digest: digest)
            if step.event != nil { fired += 1 }
            detector = step.next
        }
        let last = limit + 1000 - (limit + 1000) % 100 + 99
        check("a feed past the ID limit keeps firing", fired == (limit + 999) / 100, "\(fired)")
        check("the store keeps at most the limit", detector.seen?.count == limit, "\(detector.seen?.count ?? 0)")
        let recent = try detector.observe(feed(last - 150...last), truncated: false, digest: digest)
        check("recent IDs are still known", recent.event == nil, recent.event ?? "")
        let forgotten = try detector.observe(feed(0..<1), truncated: false, digest: digest)
        check("only the oldest IDs are forgotten", forgotten.event == "n0", forgotten.event ?? "")
        // An old ID that never left the feed is not forgotten.
        var pinned = try WatcherDetector(mode: .new_items).observe(feed(0..<1), truncated: false, digest: digest).next
        // It leads every sample: once forgotten it would lead the event too,
        // and be remembered again by the end.
        var repeated = 0
        for start in stride(from: 1, to: limit + 1000, by: 500) {
            let step = try pinned.observe(feed([0] + Array(start..<start + 500)), truncated: false, digest: digest)
            if step.event?.contains("sample: n0\n") == true { repeated += 1 }
            pinned = step.next
        }
        let kept = try pinned.observe(feed(0..<1), truncated: false, digest: digest)
        check("an ID still in the feed is never forgotten", repeated == 0 && kept.event == nil, "\(repeated) \(kept.event ?? "")")
        check("IDs are stored short", try WatcherDetector(mode: .new_items)
            .observe(feed(0..<1), truncated: false, digest: { _ in String(repeating: "a", count: 64) }).next.seen?.first?.count == 16, "")

        let full = String(repeating: "a", count: 64)
        let early = try JSONDecoder().decode(WatcherDetector.self, from: Data(#"{"mode":"new_items","seen":["\#(full)"]}"#.utf8))
        check("IDs saved in full by an early build are still known",
              try early.observe(feed(0..<1), truncated: false, digest: { _ in full }).event == nil, "")

        let plain = "echo A\necho B"
        let shebang = "#!/bin/sh\necho A"
        check("the version line goes first, after a #! line, and only once",
              WatcherDetector.stored(plain).hasSuffix("\n" + plain) && WatcherDetector.stored(shebang).hasPrefix("#!/bin/sh\n[ ")
                && WatcherDetector.stored(WatcherDetector.stored(plain)) == WatcherDetector.stored(plain), "")
        check("the script is shown as it was written",
              WatcherDetector.written(WatcherDetector.stored(plain)) == plain && WatcherDetector.written(WatcherDetector.stored(shebang)) == shebang, "")
    }
}
