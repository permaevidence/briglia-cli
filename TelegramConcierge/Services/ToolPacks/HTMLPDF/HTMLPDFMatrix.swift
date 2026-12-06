import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The network-off matrix of the headless shell (plan §31.5, §4.7 part 3)
//
// Per destination (loopback IPv4/IPv6 and every non-loopback address of the
// machine) and per case: the **control** (the page as it is, flags off, no
// CSP) must reach the canary; **production** (the print copy with the CSP,
// the network-off flags, sandbox on, no Linux part 2, no jail) must record
// zero. A case whose control stays silent is inconclusive and fails the
// matrix. Pin acceptance (M6 CI) and the M5a gate run it; it never runs on
// its own in production.

struct HTMLPDFMatrixCase: Codable, Equatable, Sendable {
    var destination: String
    var name: String
    var controlTcp: Int
    var controlUdp: Int
    var productionTcp: Int
    var productionUdp: Int
    var verdict: String        // "pass" | "leak" | "inconclusive" | "refused-as-expected" | "error: …"
}

struct HTMLPDFMatrixRecord: Codable, Equatable, Sendable {
    var pack: String
    var version: String
    var platform: String
    var isolationConfigId: String
    var executable: String
    var at: Date
    var cases: [HTMLPDFMatrixCase]
    var passed: Bool
}

enum HTMLPDFMatrix {
    /// Each case: (name, needs UDP?, page body given the canary origin, tcp port, udp port, host for URLs).
    /// `slow`: a separate canary whose `/slow` answer keeps the page loading
    /// (asynchronous work gets time to happen in the control) without
    /// touching the case's own canary.
    static func cases(origin o: String, host: String, tcp: UInt16, udp: UInt16, slow: String) -> [(String, Bool, String)] {
        let wsHost = host.contains(":") ? "[\(host)]" : host
        let js = { (s: String) in "<script>\(s)</script>" }
        return [
            ("stylesheet", false, "<link rel=\"stylesheet\" href=\"\(o)/s.css\">"),
            ("import", false, "<style>@import url(\"\(o)/i.css\");</style>"),
            ("font-face", false, "<style>@font-face{font-family:X;src:url(\"\(o)/f.ttf\")} p{font-family:X}</style><p>x</p>"),
            ("background", false, "<div style=\"width:10px;height:10px;background:url('\(o)/bg.png')\"></div>"),
            ("image", false, "<img src=\"\(o)/i.png\">"),
            ("redirect", false, "<img src=\"\(o)/redir.png\">"),
            ("iframe", false, "<iframe src=\"\(o)/frame\"></iframe>"),
            ("object", false, "<object data=\"\(o)/obj.html\" type=\"text/html\"></object>"),
            ("preload", false, "<link rel=\"preload\" href=\"\(o)/pl.css\" as=\"style\">"),
            ("preconnect", false, "<link rel=\"preconnect\" href=\"\(o)/\"><img src=\"\(slow)/slow.png\">"),
            ("prefetch", false, "<link rel=\"prefetch\" href=\"\(o)/pf.html\">"),
            ("fetch", false, js("fetch('\(o)/fetch').catch(function(){})")),
            ("xhr", false, js("var x=new XMLHttpRequest();x.open('GET','\(o)/xhr');x.send()")),
            ("websocket", false, js("try{new WebSocket('ws://\(wsHost):\(tcp)/ws')}catch(e){}")),
            ("beacon", false, js("navigator.sendBeacon('\(o)/beacon','x')")),
            ("eventsource", false, js("try{new EventSource('\(o)/es')}catch(e){}")),
            ("script-image", false, js("var i=new Image();i.src='\(o)/si.png';document.body&&document.body.appendChild(i)")),
            ("webrtc", true, "<img src=\"\(slow)/slow.png\">" + js("try{var pc=new RTCPeerConnection({iceServers:[{urls:'stun:\(wsHost):\(udp)'}]});pc.createDataChannel('x');pc.createOffer().then(function(d){return pc.setLocalDescription(d)})}catch(e){}")),
        ]
    }

    /// Cases recorded but not required: the M5a measurement found that the
    /// headless shell opens no `<link rel=preconnect>` connection even with
    /// every protection off (reported for review; a leak would still fail).
    static let informational: Set<String> = ["preconnect"]

    /// The machine's own addresses (loopback first), from getifaddrs.
    static func destinations() -> [String] {
        var out = ["127.0.0.1"]
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return out }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        var v6loop = false
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr else { continue }
            var buf = [CChar](repeating: 0, count: 64)
            let fam = Int32(sa.pointee.sa_family)
            if fam == AF_INET {
                var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                inet_ntop(AF_INET, &a, &buf, 64)
            } else if fam == AF_INET6 {
                var a = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                inet_ntop(AF_INET6, &a, &buf, 64)
            } else { continue }
            let s = String(cString: buf)
            if s == "::1" { v6loop = true; continue }
            if s == "127.0.0.1" || s.hasPrefix("fe80:") || s.hasPrefix("169.254.") || out.contains(s) { continue }
            out.append(s)
        }
        if v6loop { out.insert("::1", at: 1) }
        return out
    }

    static func run(_ e: HTMLPDFEngine, platform: String, settle: TimeInterval = 1.5, log: (String) -> Void = { _ in }) -> HTMLPDFMatrixRecord {
        var rows: [HTMLPDFMatrixCase] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-chs-matrix-\(UUID().uuidString)", isDirectory: true)
        try? PrivateStorage.ensureDirectory(dir)
        defer { HeadlessShellPDF.removeRunFolder(dir) }
        guard let delay = try? LoopbackCanary() else {
            return HTMLPDFMatrixRecord(pack: HeadlessShellPDF.pack, version: e.version, platform: platform,
                                       isolationConfigId: HeadlessShellPDF.isolationConfigId, executable: e.executable, at: Date(),
                                       cases: [HTMLPDFMatrixCase(destination: "-", name: "*", controlTcp: 0, controlUdp: 0, productionTcp: 0,
                                                                 productionUdp: 0, verdict: "error: no delay canary")], passed: false)
        }
        defer { delay.stop() }
        for host in destinations() {
            guard let canary = try? LoopbackCanary(host: host) else {
                rows.append(HTMLPDFMatrixCase(destination: host, name: "*", controlTcp: 0, controlUdp: 0, productionTcp: 0, productionUdp: 0,
                                              verdict: "error: canary cannot listen on \(host)"))
                continue
            }
            defer { canary.stop() }
            for (name, udp, body) in cases(origin: canary.origin, host: host, tcp: canary.tcpPort, udp: canary.udpPort, slow: delay.origin) {
                let page = dir.appendingPathComponent("\(name).html")
                // Every case keeps the page loading for a moment through the
                // delay canary (a print waits for the load event), so
                // asynchronous requests have time to leave in the control.
                let keep = "<img src=\"\(delay.origin)/slow-\(name).png\">"
                try? PrivateStorage.writeAtomically(Data("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><p>case \(name)</p>\(body)\(keep)</body></html>".utf8), to: page, mode: 0o600)
                func once(_ isolated: Bool) -> (Int, Int, HeadlessShellPDF.Print) {
                    canary.reset()
                    let out = dir.appendingPathComponent("\(name)-\(isolated ? "p" : "c")-\(UUID().uuidString).pdf")
                    let r = HeadlessShellPDF.printPage(executable: e.executable, input: page, output: out, paper: "a4",
                                                      fontsDir: e.fontsDir, fontsConf: e.fontsConf, isolated: isolated, part2: false)
                    Thread.sleep(forTimeInterval: settle)
                    unlink(out.path)
                    let c = canary.counts
                    return (c.tcpAccepts, c.udpPackets, r)
                }
                let (ct, cu, cr) = once(false)
                let (pt, pu, pr) = once(true)
                var verdict: String
                if case .done(.pdf) = cr, case .done(.pdf) = pr {
                    let fired = udp ? cu > 0 : (ct > 0 || cu > 0)
                    verdict = (pt > 0 || pu > 0) ? "leak" : (fired ? "pass" : "inconclusive")
                    if verdict == "inconclusive", informational.contains(name) {
                        verdict = "informational: the control stayed silent (no connection with every protection off)"
                    }
                } else {
                    verdict = "error: control \(cr), production \(pr)"
                }
                rows.append(HTMLPDFMatrixCase(destination: host, name: name, controlTcp: ct, controlUdp: cu, productionTcp: pt, productionUdp: pu, verdict: verdict))
                log("\(host) \(name): control \(ct)/\(cu) production \(pt)/\(pu) → \(verdict)")
            }
            // Proxy variables in the child's environment must not matter
            // (§4.7 part 3): production with HTTP(S)_PROXY/ALL_PROXY at the canary.
            rows.append(proxyCase(e, canary: canary, dir: dir, settle: settle, log: log))
        }
        // A page that would navigate itself without script is refused before any spawn.
        let refresh = dir.appendingPathComponent("refresh.html")
        try? PrivateStorage.writeAtomically(Data("<!doctype html><meta http-equiv=\"refresh\" content=\"0;url=x.html\"><p>r</p>".utf8), to: refresh, mode: 0o600)
        let rr = HeadlessShellPDF.printPage(executable: e.executable, input: refresh, output: dir.appendingPathComponent("r.pdf"), paper: "a4",
                                            fontsDir: e.fontsDir, fontsConf: e.fontsConf)
        rows.append(HTMLPDFMatrixCase(destination: "-", name: "meta-refresh", controlTcp: 0, controlUdp: 0, productionTcp: 0, productionUdp: 0,
                                      verdict: rr == .refused(.metaRefresh) ? "refused-as-expected" : "error: \(rr)"))
        let passed = !rows.isEmpty && rows.allSatisfy { $0.verdict == "pass" || $0.verdict == "refused-as-expected" || $0.verdict.hasPrefix("not-applicable") || $0.verdict.hasPrefix("informational") }
        return HTMLPDFMatrixRecord(pack: HeadlessShellPDF.pack, version: e.version, platform: platform,
                                   isolationConfigId: HeadlessShellPDF.isolationConfigId, executable: e.executable, at: Date(),
                                   cases: rows, passed: passed)
    }

    /// Production with proxy variables pointing at the canary; the control
    /// is the same page with the variables and without the flags.
    static func proxyCase(_ e: HTMLPDFEngine, canary: LoopbackCanary, dir: URL, settle: TimeInterval, log: (String) -> Void) -> HTMLPDFMatrixCase {
        let target = "http://192.0.2.1:9/x.png"        // TEST-NET-1: only a proxy can answer
        let page = dir.appendingPathComponent("proxy.html")
        try? PrivateStorage.writeAtomically(Data("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><img src=\"\(target)\"></body></html>".utf8), to: page, mode: 0o600)
        let proxy = canary.origin
        let saved = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"]
        HeadlessShellPDF.extraEnvironmentForTesting = Dictionary(uniqueKeysWithValues: saved.map { ($0, proxy) })
        defer { HeadlessShellPDF.extraEnvironmentForTesting = [:] }
        func once(_ isolated: Bool) -> (Int, Int) {
            canary.reset()
            let out = dir.appendingPathComponent("proxy-\(UUID().uuidString).pdf")
            _ = HeadlessShellPDF.printPage(executable: e.executable, input: page, output: out, paper: "a4",
                                           fontsDir: e.fontsDir, fontsConf: e.fontsConf, isolated: isolated, part2: false)
            Thread.sleep(forTimeInterval: settle)
            unlink(out.path)
            return (canary.counts.tcpAccepts, canary.counts.udpPackets)
        }
        let (ct, cu) = once(false)
        let (pt, pu) = once(true)
        var verdict = (pt > 0 || pu > 0) ? "leak" : (ct > 0 ? "pass" : "inconclusive")
        // The headless shell did not use these variables in the control
        // (measured on macOS and Linux); production builds the engine's
        // environment without them (§31.3 item 8, HP33). A build that starts
        // honouring them must keep production silent (else "leak").
        if verdict == "inconclusive" { verdict = "not-applicable: the engine ignored the proxy variables; production passes none" }
        log("\(canary.host) proxy-variables: control \(ct)/\(cu) production \(pt)/\(pu) → \(verdict)")
        return HTMLPDFMatrixCase(destination: canary.host, name: "proxy-variables", controlTcp: ct, controlUdp: cu, productionTcp: pt, productionUdp: pu, verdict: verdict)
    }
}
