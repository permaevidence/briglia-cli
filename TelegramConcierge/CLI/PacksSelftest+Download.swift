import Foundation

// MARK: - M1b: downloads, size-first, hash rules, refusal, address hints (§4.6, §5.3, §7.3)

extension PacksHarness {
    func runDownloads() {
        run("download behaviour") {
            try withServer { s in
                use([try toolPin("rg", server: s)])
                let r = try install("rg")
                check("TB33", "download: a served pack installs and publishes g1", r.outcome == .installed && r.generation == 1, outcome(r))
                check("TB34", "download: nothing of the attempt is left (record, reservation, scratch, lock)", attemptLeftovers("rg").isEmpty, "\(attemptLeftovers("rg"))")
                if case .ready = PackStore.isReady("rg", table: table) { check("TB35", "download: the pack is ready afterwards", true) }
                else { check("TB35", "download: the pack is ready afterwards", false, "\(PackStore.isReady("rg", table: table))") }
                let again = try install("rg")
                check("TB36", "download: a second install answers already_complete without fetching", again.outcome == .alreadyComplete && s.hits("/rg.tar.gz") == 1, outcome(again))
            }
        }
        run("download size first") {
            try withServer { s in
                let pin = try toolPin("rg", server: s)
                use([pin])
                // Exactly the pinned size: only the content type can refuse it.
                let size0 = Int(pin.platform(PacksFixture.platform)!.artifacts[0].size)
                s.set("/rg.tar.gz", .init(body: Data(count: size0), contentType: "text/html; charset=utf-8"))
                let html = try install("rg")
                check("TB37", "size first: a text/html answer is network_blocked, not tampering",
                      html.report?.cause == .network_blocked && !PackStore.isRefused(ref("rg")), outcome(html))
                let size = Int(pin.platform(PacksFixture.platform)!.artifacts[0].size)
                s.set("/rg.tar.gz", .init(body: Data(count: size + 7)))
                let long = try install("rg")
                check("TB38", "size first: a declared length other than the pinned size is network_blocked", long.report?.cause == .network_blocked, outcome(long))
                s.set("/rg.tar.gz", .init(body: Data(count: size + 4096), declaredLength: -1))
                let extra = try install("rg")
                check("TB39", "size first: bytes beyond the pinned size abort the download", extra.report?.cause == .network_blocked
                      && extra.report?.details["network_error"]?.contains("more bytes") == true, outcome(extra))
                check("TB40", "size first: no refusal recorded and nothing left behind", !PackStore.isRefused(ref("rg")) && attemptLeftovers("rg").isEmpty,
                      "\(attemptLeftovers("rg"))")
            }
        }
        run("download retries") {
            try withServer { s in
                var pin = try toolPin("rg", server: s)
                let good = try PacksTar.tgz([.dir("rg-1.0"), .dir("rg-1.0/bin"), .file("rg-1.0/bin/rg", "#!/bin/sh\necho ok \"$@\"\n", mode: 0o755)])
                s.set("/rg.tar.gz", .init(body: good, failFirst: 2))
                use([pin])
                let r = try install("rg")
                check("TB41", "retries: two 503s then success, three requests to one address", r.outcome == .installed && s.hits("/rg.tar.gz") == 3, "\(outcome(r)) hits \(s.hits("/rg.tar.gz"))")
                // 404 on the first address: the second is used, no retry of the 404.
                var pp = pin.platform(PacksFixture.platform)!
                s.set("/mirror.tar.gz", .init(body: good))
                pp.artifacts[0].urls = [s.url("/gone.tar.gz"), s.url("/mirror.tar.gz")]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "1.1"
                use([pin])
                let r2 = try install("rg")
                check("TB42", "addresses: a 404 moves to the next address at once", r2.outcome == .installed && s.hits("/gone.tar.gz") == 1, "\(outcome(r2)) hits \(s.hits("/gone.tar.gz"))")
                pp.artifacts[0].urls = [s.url("/hop"), s.url("/mirror.tar.gz")]
                s.set("/hop", .init(redirect: "http://example.invalid/rg.tar.gz"))
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "1.2"
                use([pin])
                let r3 = try install("rg")
                check("TB43", "redirects: a hop to a non-https address is refused and the next address used", r3.outcome == .installed && s.hits("/hop") == 1, outcome(r3))
                s.set("/hop2", .init(redirect: s.url("/mirror.tar.gz")))
                pp.artifacts[0].urls = [s.url("/hop2")]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "1.3"
                use([pin])
                let r4 = try install("rg")
                check("TB44", "redirects: an allowed hop is followed by hand", r4.outcome == .installed && s.hits("/hop2") == 1, outcome(r4))
                pp.artifacts[0].urls = ["http://127.0.0.1:1/rg.tar.gz"]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "1.4"
                use([pin])
                let off = try install("rg")
                check("TB45", "offline: a refused connection is reported as offline after its retries", off.report?.cause == .offline && off.report?.step == .download, outcome(off))
                pp.artifacts[0].urls = ["http://example.invalid/rg.tar.gz", "ftp://127.0.0.1/x"]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "1.5"
                use([pin])
                let none = try install("rg")
                check("TB46", "addresses: non-https addresses are never fetched", none.report?.cause == .upstream_gone, outcome(none))
            }
        }
    }

    func runDownloadRefusal() {
        run("download hash refusal") {
            try withServer { s in
                var pin = try toolPin("rg", server: s)
                var pp = pin.platform(PacksFixture.platform)!
                let size = Int(pp.artifacts[0].size)
                var wrong = Data(count: size); wrong[0] = 1
                let good = try PacksTar.tgz([.dir("rg-1.0"), .dir("rg-1.0/bin"), .file("rg-1.0/bin/rg", "#!/bin/sh\necho ok \"$@\"\n", mode: 0o755)])
                s.set("/bad.tar.gz", .init(body: wrong))
                s.set("/good.tar.gz", .init(body: good))
                pp.artifacts[0].urls = [s.url("/bad.tar.gz"), s.url("/good.tar.gz")]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                use([pin])
                let once = try install("rg")
                check("TB47", "hash: one mismatch is discarded and one clean re-download succeeds", once.outcome == .installed && !PackStore.isRefused(ref("rg")), outcome(once))
                pp.artifacts[0].urls = [s.url("/bad.tar.gz"), s.url("/bad2.tar.gz")]
                s.set("/bad2.tar.gz", .init(body: wrong))
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "2.0"
                use([pin])
                let twice = try install("rg")
                check("TB48", "hash: a second mismatch refuses, writes .refused and carries the owner notice once",
                      twice.report?.step == .refused && twice.report?.cause == .hash_mismatch_repeated && PackStore.isRefused(ref("rg"))
                      && twice.refusalNotice?.contains("did not match its fingerprint twice") == true && twice.report?.userMustAct == true, outcome(twice))
                let hits = s.hits("/bad.tar.gz") + s.hits("/bad2.tar.gz")
                let blocked = try install("rg")
                check("TB49", "hash: a refused pin is not downloaded again (checked under the lock, in another process)",
                      blocked.report?.step == .refused && s.hits("/bad.tar.gz") + s.hits("/bad2.tar.gz") == hits && blocked.refusalNotice == nil, outcome(blocked))
                let retryBad = try install("rg", retry: true)
                check("TB50", "retry: exactly one verified attempt; a mismatch refuses again with a new notice",
                      retryBad.report?.step == .refused && s.hits("/bad.tar.gz") + s.hits("/bad2.tar.gz") == hits + 1 && retryBad.refusalNotice != nil,
                      "\(outcome(retryBad)) hits \(s.hits("/bad.tar.gz") + s.hits("/bad2.tar.gz") - hits)")
                s.set("/bad.tar.gz", .init(body: good))
                // A good body under the same size check needs the pinned hash: serve the real archive.
                pp.artifacts[0].urls = [s.url("/good.tar.gz")]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                use([pin])
                let fixed = try install("rg", retry: true)
                check("TB51", "retry: clears the refusal and installs when the bytes match", fixed.outcome == .installed && !PackStore.isRefused(ref("rg")), outcome(fixed))
            }
        }
    }

    func runHints() {
        run("address hints") {
            try withServer { s in
                var pin = try toolPin("rg", server: s)
                var pp = pin.platform(PacksFixture.platform)!
                let real = pp.artifacts[0]
                s.set("/hinted.tar.gz", .init(body: try PacksTar.tgz([.dir("rg-1.0"), .dir("rg-1.0/bin"), .file("rg-1.0/bin/rg", "#!/bin/sh\necho ok \"$@\"\n", mode: 0o755)])))
                pp.artifacts[0].urls = [s.url("/dead.tar.gz")]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                use([pin])
                let unknown = PackAddressHint(sha256: String(repeating: "a", count: 64), urls: [s.url("/hinted.tar.gz")])
                let r1 = try install("rg", hints: [unknown])
                check("TB52", "hints: a hint for an unknown fingerprint is ignored", r1.outcome == .failed && s.hits("/hinted.tar.gz") == 0, outcome(r1))
                let known = PackAddressHint(sha256: real.sha256.uppercased(), urls: [s.url("/hinted.tar.gz"), "http://example.invalid/x"])
                let r2 = try install("rg", hints: [known])
                check("TB53", "hints: a hint for the pinned fingerprint is tried after the compiled addresses", r2.outcome == .installed && s.hits("/dead.tar.gz") >= 2
                      && s.hits("/hinted.tar.gz") == 1, outcome(r2))
                let parsed = PackAddressHints.fromVerifiedAdvisory(Data("{\"packAddressHints\":[{\"sha256\":\"\(real.sha256)\",\"urls\":[\"https://a/b\"]},{\"sha256\":\"zz\",\"urls\":[]}]}".utf8))
                check("TB54", "hints: the advisory field is read leniently, malformed entries dropped", parsed.count == 1 && parsed[0].urls == ["https://a/b"])
                let extra = PackAddressHints.extra(for: real, hints: [PackAddressHint(sha256: real.sha256, urls: ["https://x/1", "http://example.invalid/2"])])
                check("TB55", "hints: only https (loopback http in development builds) is admitted", extra == ["https://x/1"], "\(extra)")
            }
        }
    }
}
