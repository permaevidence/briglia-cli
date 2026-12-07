import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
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
    /// "127.0.0.1", "::1", "-" (a global row), or `<class>:<id>` for every
    /// other address (`AddressLabeler`): records and logs never carry one.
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
    /// The pinned artifact this evidence is for (§31.5; round-1 review,
    /// P2): its SHA-256 and the platform pin digest.
    var artifactSha256: String
    var pinDigest: String
    var isolationConfigId: String
    /// Inside the pack store (`chrome-headless-shell/<generation>/chs/…`),
    /// never the absolute path (it names the user's home).
    var executable: String
    /// Where it ran: OS, version, kernel/machine, Briglia version.
    var runner: [String: String]
    /// Own addresses not tested (link-local), recorded as a limitation, as
    /// labels like the destinations.
    var excludedDestinations: [String]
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

    /// Cases recorded but not required, each an explicitly unexercised
    /// control (round-1 review: acceptable per pin when production traffic
    /// still fails and every later pin repeats the determination): the M5a
    /// measurement found that the headless shell opens no `<link
    /// rel=preconnect>` connection even with every protection off.
    static let informational: Set<String> = ["preconnect"]

    /// The case specification committed beside the isolation records
    /// (`packs/isolation/chrome-headless-shell.json` "cases", plan v7.11
    /// §34.3 C3): every case a destination must carry, the informational
    /// ones with their verdict prefix, the UDP cases and the global rows.
    static var caseSpec: [String: Any] {
        let all = cases(origin: "http://x", host: "x", tcp: 1, udp: 1, slow: "http://x")
        return [
            "required": all.map(\.0).filter { !informational.contains($0) },
            "informational": Dictionary(uniqueKeysWithValues: (Array(informational) + ["proxy-variables"]).map { ($0, "informational") }),
            "udp": all.filter(\.1).map(\.0),
            "global": ["meta-refresh": "refused-as-expected", "dns-prefetch": "informational"],
        ]
    }

    /// The matrix proves only the exact current pin (C3): a lease of an
    /// `acceptsPrevious` fallback (another version or pin digest) is refused.
    static func leaseIsCurrentPin(generation: String, version: String, digest: String) -> Bool {
        guard digest.count >= 32 else { return false }
        let name = URL(fileURLWithPath: generation).lastPathComponent
        return name.hasPrefix("\(version)-\(digest.prefix(32))-g")
    }

    /// What a verdict means for the aggregate.
    static func accepted(_ verdict: String) -> Bool {
        verdict == "pass" || verdict == "refused-as-expected" || verdict.hasPrefix("informational")
    }

    /// The machine's own addresses (loopback first), from getifaddrs.
    static func destinations() -> [String] { addresses().tested }

    /// What a record or a log line may say about an address (plan v7.11
    /// §34.3; records ship in the public repository and CI logs are public):
    /// loopback as is, every other address as its class and an id keyed by a
    /// random per-run key that is never stored. Ids tell destinations apart
    /// within one record and say nothing else; a public IPv4 cannot be found
    /// again by trying every address.
    struct AddressLabeler: Sendable {
        let key: [UInt8]
        init(key: [UInt8]? = nil) {
            self.key = key ?? (0..<32).map { _ in UInt8.random(in: 0...255) }
        }
        func label(_ host: String) -> String {
            if host == "-" || host == "127.0.0.1" || host == "::1" { return host }
            let id = SHA256.hash(data: Data(key + Array(host.utf8))).prefix(8).map { String(format: "%02x", $0) }.joined()
            return "\(HTMLPDFMatrix.addressClass(host)):\(id)"
        }
    }

    /// public-ipv4 | private-ipv4 (RFC 1918, 100.64/10) | link-local-ipv4 |
    /// public-ipv6 | private-ipv6 (fc00::/7) | link-local-ipv6 | unknown.
    static func addressClass(_ host: String) -> String {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let b = withUnsafeBytes(of: &v4) { Array($0) }          // network byte order
            if b[0] == 127 { return "loopback-ipv4" }                // the whole 127.0.0.0/8 (round-2 review 2)
            if b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 100 && (64...127).contains(b[1])) { return "private-ipv4" }
            if b[0] == 169 && b[1] == 254 { return "link-local-ipv4" }
            return "public-ipv4"
        }
        var v6 = in6_addr()
        let bare = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return "link-local-ipv6" }
            if (b[0] & 0xfe) == 0xfc { return "private-ipv6" }
            return "public-ipv6"
        }
        return "unknown"
    }

    /// An own non-loopback address the matrix tests: a loopback alias
    /// (127.0.0.0/8 beyond 127.0.0.1, ::ffff:127.x) never stands in for the
    /// required non-loopback destination (round-2 review 2).
    static func isTestedDestination(_ s: String) -> Bool {
        if s == "127.0.0.1" || s == "::1" { return false }               // added once, up front
        if addressClass(s) == "loopback-ipv4" { return false }
        if s.lowercased().hasPrefix("::ffff:127.") { return false }
        return addressClass(s) != "unknown"
    }

    /// A verdict or log reason safe to publish (round-2 review 3): the kind
    /// of failure, never a path or the engine's own words.
    static func publicReason(_ p: HeadlessShellPDF.Print) -> String {
        switch p {
        case .done(.pdf): return "pdf"
        case .done(.timedOut): return "timed out"
        case .done(.cancelled): return "cancelled"
        case .done(.sandboxUnavailable): return "sandbox unavailable"
        case .done(.missingLibraries): return "missing libraries"
        case .done(.failed): return "engine failed"
        case .refused(let r): return "refused (\(r.rawValue))"
        case .folderNotWritable: return "folder not writable"
        case .inputUnreadable: return "input unreadable"
        }
    }

    /// The executable as a record states it: inside the pack store.
    static func storeRelative(_ path: String) -> String {
        if let r = path.range(of: "/briglia-packs/", options: .backwards) { return String(path[r.upperBound...]) }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    static func addresses() -> (tested: [String], excluded: [String]) {
        var out = ["127.0.0.1"]
        var excluded: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return (out, excluded) }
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
            if s.hasPrefix("fe80:") || s.hasPrefix("169.254.") { if !excluded.contains(s) { excluded.append(s) }; continue }
            if !isTestedDestination(s) || out.contains(s) { continue }
            out.append(s)
        }
        if v6loop { out.insert("::1", at: 1) }
        return (out, excluded)
    }

    static func runner() -> [String: String] {
        var u = utsname()
        uname(&u)
        func field<T>(_ v: T) -> String { withUnsafeBytes(of: v) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) } }
        var r = ["os": field(u.sysname), "release": field(u.release), "machine": field(u.machine),
                 "osVersion": ProcessInfo.processInfo.operatingSystemVersionString, "briglia": adaCLIVersion]
        #if os(Linux)
        // The kernel setting the sandbox ran under (plan v7.11 §34.3, C3): a
        // record made with Ubuntu's user-namespace restriction relaxed does
        // not show what users run, and the gate refuses it.
        let sysctl = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
        r["usernsRestriction"] = (try? String(contentsOfFile: sysctl, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "absent"
        r["apparmorProfile"] = RuntimeFS.kind(LinuxChromiumSystem.profilePath(uid: getuid())) == .regular ? "present" : "absent"
        #endif
        return r
    }

    /// `hosts`: selftests limit the destinations; production takes them all.
    static func run(_ e: HTMLPDFEngine, platform: String, settle: TimeInterval = 1.5, hosts only: [String]? = nil,
                    labeler: AddressLabeler = AddressLabeler(), log: (String) -> Void = { _ in }) -> HTMLPDFMatrixRecord {
        var rows: [HTMLPDFMatrixCase] = []
        let L = labeler.label
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-chs-matrix-\(UUID().uuidString)", isDirectory: true)
        try? PrivateStorage.ensureDirectory(dir)
        defer { HeadlessShellPDF.removeRunFolder(dir) }
        guard let delay = try? LoopbackCanary() else {
            return HTMLPDFMatrixRecord(pack: HeadlessShellPDF.pack, version: e.version, platform: platform, artifactSha256: "", pinDigest: e.digest,
                                       isolationConfigId: HeadlessShellPDF.isolationConfigId, executable: storeRelative(e.executable),
                                       runner: runner(), excludedDestinations: [], at: Date(),
                                       cases: [HTMLPDFMatrixCase(destination: "-", name: "*", controlTcp: 0, controlUdp: 0, productionTcp: 0,
                                                                 productionUdp: 0, verdict: "error: no delay canary")], passed: false)
        }
        defer { delay.stop() }
        var (hosts, excluded) = addresses()
        if let only { hosts = only }
        for host in hosts {
            guard let canary = try? LoopbackCanary(host: host) else {
                rows.append(HTMLPDFMatrixCase(destination: L(host), name: "*", controlTcp: 0, controlUdp: 0, productionTcp: 0, productionUdp: 0,
                                              verdict: "error: canary cannot listen on \(L(host))"))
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
                    verdict = "error: control \(publicReason(cr)), production \(publicReason(pr))"
                }
                rows.append(HTMLPDFMatrixCase(destination: L(host), name: name, controlTcp: ct, controlUdp: cu, productionTcp: pt, productionUdp: pu, verdict: verdict))
                log("\(L(host)) \(name): control \(ct)/\(cu) production \(pt)/\(pu) → \(verdict)")
            }
            // Proxy variables in the child's environment must not matter
            // (§4.7 part 3): production with HTTP(S)_PROXY/ALL_PROXY at the canary.
            rows.append(proxyCase(e, canary: canary, dir: dir, settle: settle, label: L, log: log))
        }
        // A page that would navigate itself without script is refused before any spawn.
        let refresh = dir.appendingPathComponent("refresh.html")
        try? PrivateStorage.writeAtomically(Data("<!doctype html><meta http-equiv=\"refresh\" content=\"0;url=x.html\"><p>r</p>".utf8), to: refresh, mode: 0o600)
        let rr = HeadlessShellPDF.printPage(executable: e.executable, input: refresh, output: dir.appendingPathComponent("r.pdf"), paper: "a4",
                                            fontsDir: e.fontsDir, fontsConf: e.fontsConf)
        rows.append(HTMLPDFMatrixCase(destination: "-", name: "meta-refresh", controlTcp: 0, controlUdp: 0, productionTcp: 0, productionUdp: 0,
                                      verdict: rr == .refused(.metaRefresh) ? "refused-as-expected" : "error: \(publicReason(rr))"))
        // DNS prefetch: a lookup is not observable by this runner (it has no
        // resolver of its own); production maps every host name to NOTFOUND
        // (--host-resolver-rules). Recorded as a documented exception.
        rows.append(HTMLPDFMatrixCase(destination: "-", name: "dns-prefetch", controlTcp: 0, controlUdp: 0, productionTcp: 0, productionUdp: 0,
                                      verdict: "informational: DNS lookups are not observable by this runner; production maps every host to NOTFOUND"))
        let passed = !rows.isEmpty && rows.allSatisfy { accepted($0.verdict) }
        let tablePin = PackPinTable.compiled.pin(HeadlessShellPDF.pack)
        let pp = PackPinTable.compiled.platform.flatMap { tablePin?.platform($0) }
        return HTMLPDFMatrixRecord(pack: HeadlessShellPDF.pack, version: e.version, platform: platform,
                                   artifactSha256: pp?.artifacts.first?.sha256 ?? "", pinDigest: e.digest,
                                   isolationConfigId: HeadlessShellPDF.isolationConfigId, executable: storeRelative(e.executable),
                                   runner: runner(), excludedDestinations: excluded.map(L), at: Date(), cases: rows, passed: passed)
    }

    /// Production with proxy variables pointing at the canary; the control
    /// is the same page with the variables and without the flags.
    static func proxyCase(_ e: HTMLPDFEngine, canary: LoopbackCanary, dir: URL, settle: TimeInterval,
                          label: (String) -> String = AddressLabeler().label, log: (String) -> Void) -> HTMLPDFMatrixCase {
        let target = "http://192.0.2.1:9/x.png"        // TEST-NET-1: only a proxy can answer
        let page = dir.appendingPathComponent("proxy.html")
        try? PrivateStorage.writeAtomically(Data("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><img src=\"\(target)\"></body></html>".utf8), to: page, mode: 0o600)
        let proxy = canary.origin
        let saved = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"]
        HeadlessShellPDF.extraEnvironmentForTesting = Dictionary(uniqueKeysWithValues: saved.map { ($0, proxy) })
        defer { HeadlessShellPDF.extraEnvironmentForTesting = [:] }
        func once(_ isolated: Bool) -> (Int, Int, HeadlessShellPDF.Print) {
            canary.reset()
            let out = dir.appendingPathComponent("proxy-\(UUID().uuidString).pdf")
            let r = HeadlessShellPDF.printPage(executable: e.executable, input: page, output: out, paper: "a4",
                                               fontsDir: e.fontsDir, fontsConf: e.fontsConf, isolated: isolated, part2: false)
            Thread.sleep(forTimeInterval: settle)
            unlink(out.path)
            return (canary.counts.tcpAccepts, canary.counts.udpPackets, r)
        }
        let (ct, cu, cr) = once(false)
        let (pt, pu, pr) = once(true)
        var verdict: String
        if case .done(.pdf) = cr, case .done(.pdf) = pr {
            verdict = (pt > 0 || pu > 0) ? "leak" : (ct > 0 ? "pass" : "inconclusive")
            // An unexercised control (round-1 review, P2): the engine did not
            // use these variables even with every protection off, and
            // production builds its environment without them (§31.3 item 8,
            // HP33). Recorded as such; production traffic would still fail.
            if verdict == "inconclusive" { verdict = "informational: unexercised control: the engine did not use the proxy variables; production passes none" }
        } else {
            verdict = "error: control \(publicReason(cr)), production \(publicReason(pr))"
        }
        log("\(label(canary.host)) proxy-variables: control \(ct)/\(cu) production \(pt)/\(pu) → \(verdict)")
        return HTMLPDFMatrixCase(destination: label(canary.host), name: "proxy-variables", controlTcp: ct, controlUdp: cu, productionTcp: pt, productionUdp: pu, verdict: verdict)
    }
}
