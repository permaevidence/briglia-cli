import Foundation

// MARK: - Fresh-Mac gate F1: silent-drop networks and the plain failure wording

extension PacksHarness {
    func runDownloadStall() {
        run("download stall") {
            try withServer { s in
                let limitMS = 1000
                setenv("BRIGLIA_PACK_TEST_STALL_MS", "\(limitMS)", 1)
                setenv("BRIGLIA_PACK_TEST_BACKOFF_MS", "20", 1)
                defer { unsetenv("BRIGLIA_PACK_TEST_STALL_MS"); unsetenv("BRIGLIA_PACK_TEST_BACKOFF_MS") }
                let body = Data((0..<48_000).map { UInt8($0 % 251) })
                let sha = RuntimeFS.sha256(body)
                let file = group.appendingPathComponent("stall.bin")
                func fetch(_ paths: [String]) -> (PackFetchOutcome, TimeInterval) {
                    let a = PackArtifact(name: "stall.bin", urls: paths.map { s.url($0) }, sha256: sha, size: Int64(body.count), kind: "tar.gz", extract: [])
                    let t0 = Date()
                    let r = PackFetch.run(a, hints: [], to: file, strict: false, shouldCancel: { false }, progress: { _ in })
                    return (r, Date().timeIntervalSince(t0))
                }
                func failure(_ o: PackFetchOutcome) -> PackDownloadFailure? { if case .failed(let f) = o { return f }; return nil }

                s.set("/silent-a", .init(silent: true))
                s.set("/silent-b", .init(silent: true))
                let (both, t1) = fetch(["/silent-a", "/silent-b"])
                let f1 = failure(both)
                check("TF1", "stall: two addresses that never answer end as timeout after one no-data budget each (not 3 idle timeouts each)",
                      f1?.cause == .timeout && f1?.details["stalled"] == "1" && s.hits("/silent-a") == 1 && s.hits("/silent-b") == 1
                        && t1 < Double(limitMS) / 1000 * 2 + 4,
                      "\(String(describing: f1)) hits \(s.hits("/silent-a"))/\(s.hits("/silent-b")) \(t1) s")

                // The good mirror's first byte arrives after a watch poll (200 ms) and
                // well inside its own budget: only a fresh budget per address lets it finish.
                s.set("/good", .init(body: body, delayMicros: 500_000))
                let (fallback, _) = fetch(["/silent-a", "/good"])
                var ok2 = false
                if case .verified(_, let used) = fallback { ok2 = used == s.url("/good") }
                check("TF2", "stall: a silent mirror is left after its budget and the next address installs",
                      ok2 && s.hits("/silent-a") == 2 && s.hits("/good") == 1, "\(fallback) hits \(s.hits("/silent-a"))")

                s.set("/headers-only", .init(body: body, silentAfterHeaders: true))
                let (headers, _) = fetch(["/headers-only"])
                let f3 = failure(headers)
                check("TF3", "stall: headers and then no body byte is the same silent stall (one request)",
                      f3?.cause == .timeout && f3?.details["bytes_received"] == "0" && s.hits("/headers-only") == 1,
                      "\(String(describing: f3)) hits \(s.hits("/headers-only"))")

                // 48 kB in 2 kB pieces, 120 ms apart: about 2.9 s, longer than the budget.
                s.set("/slow", .init(body: body, chunk: 2000, pauseMicros: 120_000))
                let (slow, t4) = fetch(["/slow"])
                var ok4 = false
                if case .verified = slow { ok4 = true }
                check("TF4", "stall: a slow download that keeps delivering is never cut by the budget",
                      ok4 && s.hits("/slow") == 1 && t4 > Double(limitMS) / 1000, "\(slow) \(t4) s")

                // Through the supervisor (the report the reader sees).
                var pin = try toolPin("rg", server: s)
                var pp = pin.platform(PacksFixture.platform)!
                pp.artifacts[0].urls = [s.url("/silent-c")]
                s.set("/silent-c", .init(silent: true))
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "2.0"
                use([pin])
                let r5 = try install("rg", env: ["BRIGLIA_PACK_TEST_STALL_MS": "\(limitMS)"])
                check("TF5", "stall: the install report says in plain words that no data arrived, and what to do",
                      r5.report?.cause == .timeout && r5.report?.details["reason"]?.contains("no data arrived") == true
                        && r5.report?.userAction == "Check the internet connection." && r5.report?.userMustAct == true
                        && s.hits("/silent-c") == 1, outcome(r5))

                pp.artifacts[0].urls = ["http://127.0.0.1:1/rg.tar.gz"]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "2.1"
                use([pin])
                let r6 = try install("rg")
                check("TF6", "offline: the report says there is no internet connection and to check it (code and message kept)",
                      r6.report?.cause == .offline && r6.report?.details["reason"]?.hasPrefix("no internet connection") == true
                        && r6.report?.userAction == "Check the internet connection." && r6.report?.details["error_code"] != nil, outcome(r6))

                // A mirror that answers 503 just before its budget ends: the backoff
                // crosses the deadline, so no second request goes to it.
                setenv("BRIGLIA_PACK_TEST_BACKOFF_MS", "300", 1)
                s.set("/late-503", .init(failFirst: 100, delayMicros: 850_000))
                s.set("/good2", .init(body: body))
                let (late, _) = fetch(["/late-503", "/good2"])
                // A cancel during that backoff stays a cancel (not the saved 503).
                setenv("BRIGLIA_PACK_TEST_BACKOFF_MS", "600", 1)
                s.set("/late-503b", .init(failFirst: 100, delayMicros: 700_000))
                // The final (only) address: no later loop pass can observe the cancel instead.
                let cancelAt = DispatchTime.now().uptimeNanoseconds + 950_000_000
                let a9 = PackArtifact(name: "stall.bin", urls: [s.url("/late-503b")], sha256: sha, size: Int64(body.count), kind: "tar.gz", extract: [])
                let cancelled9 = PackFetch.run(a9, hints: [], to: file, strict: false,
                                               shouldCancel: { DispatchTime.now().uptimeNanoseconds >= cancelAt }, progress: { _ in })
                setenv("BRIGLIA_PACK_TEST_BACKOFF_MS", "20", 1)
                let f9 = failure(cancelled9)
                check("TF9", "stall: a cancel during the backoff ends as cancelled even when the budget has run out (one request, no fallback)",
                      f9?.cause == .cancelled && s.hits("/late-503b") == 1, "\(cancelled9) hits \(s.hits("/late-503b"))")
                var ok8 = false
                if case .verified(_, let used) = late { ok8 = used == s.url("/good2") }
                check("TF8", "stall: an address whose no-data budget ran out during the backoff gets no further request; the next address installs",
                      ok8 && s.hits("/late-503") == 1 && s.hits("/good2") == 1, "\(late) hits \(s.hits("/late-503"))/\(s.hits("/good2"))")

                let blocked = PackDownloadFailure(cause: .network_blocked, transient: false, details: ["url": "u"])
                let hash = PackDownloadFailure(cause: .hash_mismatch, transient: false, details: ["url": "u"])
                let slowTimeout = PackDownloadFailure(cause: .timeout, transient: true, details: ["bytes_received": "4096"])
                check("TF7", "wording: other causes keep their text; a timeout after data is not called 'no data'",
                      blocked.userAction == "This network is blocking downloads; try another Wi-Fi." && blocked.reportDetails["reason"] == nil
                        && hash.userAction == nil && hash.reportDetails == hash.details
                        && slowTimeout.reportDetails["reason"] == "the download timed out")
            }
        }
    }
}
