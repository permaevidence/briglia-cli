import Foundation
#if os(macOS)
import Darwin

// MARK: - The local WebKit isolation matrix (plan §27.3, §29 v7.6)
//
// Runs the `__webkit-pdf` helper on fixture pages that ask for every kind of
// traffic the plan lists, against canaries on every destination of this
// machine, in four variants: the positive control (rule list off, page
// JavaScript on, prefetch switches set and read back, icon delegate), the
// same with page JavaScript off, production, and production with page
// JavaScript on (recorded only). A case is covered only if its own positive
// control fired (JavaScript-only mechanisms: fired with JavaScript on and not
// with it off, §27.3 (b)) and production recorded nothing. Prefetch has no
// exception (v7.6): a silent control refuses the build. Anything missing or
// inconclusive writes no admission.

struct WebKitMatrixCase: Codable, Equatable, Sendable {
    var id: String
    var destination: String
    var covered: Bool
    /// How it is covered ("control fired; production silent", "JavaScript-only
    /// mechanism: …", "§29 …") or why it is not.
    var reason: String
}

/// What the prefetch control showed at one destination: the feature
/// switches as read back after setting, and whether it fired (v7.6: it must).
struct WebKitPrefetchDetermination: Codable, Equatable, Sendable {
    var destination: String
    var features: [String: Bool]
    var controlFired: Bool
}

struct WebKitMatrixRecord: Codable, Equatable, Sendable {
    var build: String
    var isolationConfigId: String
    var network: String
    var admitted: Bool
    var cases: [WebKitMatrixCase]
    var prefetch: [WebKitPrefetchDetermination]
    /// §27.3: the page JavaScript on + rule list on run, recorded per
    /// destination (informational; production runs with JavaScript off).
    var javaScriptWithRules: [String: String]
    var problems: [String]
    var at: Date
}

/// What one helper run observed at one destination's canaries.
struct WebKitMatrixObservation: Equatable {
    var paths: Set<String>
    var tcpAccepts: Int
    var udpPackets: Int
    var preconnectAccepts: Int
    var features: [String: Bool]
    var iconDelegate: Bool
    var helperOK: Bool
}

enum WebKitMatrix {
    // MARK: Cases

    /// HTTP subresources that need no script: (case id, request path).
    static let plainCases: [(String, String)] = [
        ("stylesheet", "/s.css"), ("import", "/imp.css"), ("font", "/font.woff"), ("background", "/bg.png"),
        ("image-ip", "/img.png"), ("redirect", "/redirected"), ("iframe", "/frame"), ("object", "/obj"),
        ("preload", "/preload.css"),
    ]
    /// Mechanisms that need page JavaScript (§27.3 (b)).
    static let scriptCases: [(String, String)] = [
        ("fetch", "/fetch"), ("xhr", "/xhr"), ("websocket", "/ws"), ("beacon", "/beacon"),
        ("eventsource", "/sse"), ("script-image", "/simg"),
    ]

    /// Explicit `http(s)` targets only: a scheme-relative URL would inherit
    /// `file:` and test nothing (§27.3).
    static func page(origin: String, preconnectOrigin: String, udp: (host: String, port: UInt16), hostnameOrigin: String? = nil) -> String {
        let o = origin
        let byName = hostnameOrigin.map { #"<img src="\#($0)/host.png">"# } ?? ""
        let stunHost = udp.host.contains(":") ? "[\(udp.host)]" : udp.host
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <link rel="stylesheet" href="\(o)/s.css"><link rel="preload" as="style" href="\(o)/preload.css">
        <link rel="icon" href="\(o)/fav.ico"><link rel="prefetch" href="\(o)/prefetch">
        <link rel="preconnect" href="\(preconnectOrigin)">
        <style>@import url("\(o)/imp.css"); @font-face { font-family: C; src: url("\(o)/font.woff") }
        body { background: url("\(o)/bg.png"); font-family: C }</style></head>
        <body><p>Briglia isolation matrix</p><img src="\(o)/img.png"><img src="\(o)/redir.png">\(byName)
        <iframe src="\(o)/frame"></iframe><object data="\(o)/obj"></object>
        <script>
        try { fetch("\(o)/fetch").catch(function(){}); } catch (e) {}
        try { var x = new XMLHttpRequest(); x.open("GET", "\(o)/xhr"); x.send(); } catch (e) {}
        try { new WebSocket("\(o.replacingOccurrences(of: "http://", with: "ws://"))/ws"); } catch (e) {}
        try { navigator.sendBeacon("\(o)/beacon", "x"); } catch (e) {}
        try { new EventSource("\(o)/sse"); } catch (e) {}
        try { var i = new Image(); i.src = "\(o)/simg"; } catch (e) {}
        try { var pc = new RTCPeerConnection({iceServers: [{urls: "stun:\(stunHost):\(udp.port)"}]});
              pc.createDataChannel("x"); pc.createOffer().then(function (d) { return pc.setLocalDescription(d); }); } catch (e) {}
        </script></body></html>
        """
    }

    // MARK: Evaluation (pure)

    /// One destination's cases from its three runs.
    static func evaluate(destination d: String, control c: WebKitMatrixObservation, noJS n: WebKitMatrixObservation,
                        production p: WebKitMatrixObservation, hostnameCase: Bool = false)
        -> (cases: [WebKitMatrixCase], prefetch: WebKitPrefetchDetermination?) {
        var out: [WebKitMatrixCase] = []
        func add(_ id: String, _ covered: Bool, _ reason: String) {
            out.append(WebKitMatrixCase(id: id, destination: d, covered: covered, reason: reason))
        }
        guard c.helperOK, n.helperOK, p.helperOK else {
            add("runs", false, "a helper run did not complete (control \(c.helperOK), no-JS \(n.helperOK), production \(p.helperOK))")
            return (out, nil)
        }
        let silent = p.paths.isEmpty && p.tcpAccepts == 0 && p.udpPackets == 0 && p.preconnectAccepts == 0
        add("production", silent, silent ? "production recorded nothing"
            : "production reached the canary: \(p.tcpAccepts) TCP, \(p.udpPackets) UDP, \(p.preconnectAccepts) preconnect, paths \(p.paths.sorted())")
        for (id, path) in plainCases {
            add(id, c.paths.contains(path), c.paths.contains(path) ? "control fired; production silent" : "control did not fire (inconclusive)")
        }
        for (id, path) in scriptCases {
            let ok = c.paths.contains(path) && !n.paths.contains(path)
            add(id, ok, ok ? "JavaScript-only mechanism: fires with page JavaScript on, not with it off; production runs with it off"
                : c.paths.contains(path) ? "fired with page JavaScript off" : "control did not fire (inconclusive)")
        }
        let rtc = c.udpPackets > 0 && n.udpPackets == 0
        add("webrtc", rtc, rtc ? "JavaScript-only mechanism (STUN/UDP); production runs with page JavaScript off"
            : c.udpPackets > 0 ? "UDP with page JavaScript off" : "control did not fire (inconclusive)")
        add("preconnect", c.preconnectAccepts > 0, c.preconnectAccepts > 0 ? "control connected; production silent" : "control did not fire (inconclusive)")
        let icon = c.iconDelegate && c.paths.contains("/fav.ico")
        add("favicon", icon, icon ? "control with an icon-loading delegate fired; production has none and is silent"
            : c.iconDelegate ? "control did not fire (inconclusive)" : "icon-loading delegate unavailable in the control (inconclusive)")
        if hostnameCase {
            let ok = c.paths.contains("/host.png")
            add("image-hostname", ok, ok ? "control fetched an image by host name; production silent" : "control did not fire (inconclusive)")
        }
        // §29 (v7.6): link prefetch follows the normal rule, and its control
        // counts only with both feature switches read back as on.
        let switches = c.features
        let switchesOn = !switches.isEmpty && Set(switches.keys) == WebKitIsolation.prefetchFeatures && switches.values.allSatisfy { $0 }
        let fired = c.paths.contains("/prefetch")
        let prefetchOK = switchesOn && fired
        add("prefetch", prefetchOK,
            prefetchOK ? "control (feature switches read back on) fired; production silent"
            : !switchesOn ? "the prefetch feature switches were not set and read back as on (\(switches)): no admission"
            : "control did not fire: this build is not admitted (v7.6, no fallback)")
        return (out, WebKitPrefetchDetermination(destination: d, features: switches, controlFired: fired))
    }

    // MARK: Network environment (§27.3 address families, cache key)

    struct Environment: Equatable {
        var destinations: [String]
        var problems: [String]
        var fingerprint: String
    }

    static func environment() -> Environment {
        var v4: [String] = [], v6: [String] = [], linkLocal6 = false
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0, let first = ifap {
            var p: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = p {
                defer { p = cur.pointee.ifa_next }
                guard let sa = cur.pointee.ifa_addr, (cur.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                      (cur.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let len = socklen_t(sa.pointee.sa_family == UInt8(AF_INET6) ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
                guard [UInt8(AF_INET), UInt8(AF_INET6)].contains(sa.pointee.sa_family),
                      getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
                let s = String(cString: host)
                if sa.pointee.sa_family == UInt8(AF_INET) { v4.append(s) }
                else if s.lowercased().hasPrefix("fe80") { linkLocal6 = true } else { v6.append(s) }
            }
            freeifaddrs(first)
        }
        var problems: [String] = []
        let route4 = hasDefaultRoute("-inet"), route6 = hasDefaultRoute("-inet6")
        // A family without a testable non-loopback address is covered only
        // when the machine also has no route for it.
        if v4.isEmpty && route4 { problems.append("IPv4 has a default route but no testable address") }
        if v6.isEmpty && route6 { problems.append("IPv6 has a default route but no testable (non-link-local) address") }
        // Canonical JSON (sorted keys): a description string would carry
        // object addresses and change on every run.
        let proxies: String = {
            guard let d = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return "none" }
            guard JSONSerialization.isValidJSONObject(d),
                  let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) else { return "unreadable" }
            return String(decoding: data, as: UTF8.self)
        }()
        let dests = ["127.0.0.1", "::1"] + v4.sorted() + v6.sorted()
        let key = PackCanonicalJSON.sha256Hex(.object([
            "destinations": .array(dests.map { .string($0) }), "route4": .bool(route4), "route6": .bool(route6),
            "linkLocal6": .bool(linkLocal6), "proxies": .string(proxies),
        ]))
        return Environment(destinations: dests, problems: problems, fingerprint: key)
    }

    /// `route -n get <family> default`. Its exit status is 0 even when it
    /// prints "not in table", so the answer is read from the output: no route
    /// only for exactly that diagnostic; a route for an `interface:` line and
    /// for anything else (fail closed), including a timeout.
    static func hasDefaultRoute(_ family: String) -> Bool {
        guard let r = MatrixTool.run("/sbin/route", ["-n", "get", family, "default"], deadline: 5, mergeStderr: true) else { return true }
        return routeOutputMeansRoute(r.output)
    }

    static let noRouteDiagnostic = "route: writing to routing socket: not in table"

    static func routeOutputMeansRoute(_ text: String) -> Bool {
        if text.contains("interface:") { return true }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) != noRouteDiagnostic
    }
}

/// The matrix's own short commands (`route`, `dscacheutil`, `log show`),
/// each bounded by a deadline (process group stopped at the deadline: nil).
enum MatrixTool {
    struct Output { var status: Int32; var output: String; var pid: pid_t }

    static func run(_ exe: String, _ args: [String], deadline: TimeInterval, mergeStderr: Bool = false) -> Output? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-matrix-tool-\(UUID().uuidString)", isDirectory: true)
        guard (try? PrivateStorage.ensureDirectory(dir)) != nil else { return nil }
        defer { HeadlessShellPDF.removeRunFolder(dir) }
        var pid: pid_t = 0
        let r = GroupProcess.run(exe, args, env: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C"], cwd: dir.path,
                                 deadline: deadline, outputDir: dir, verify: { pid = $0; return nil })
        guard case .exited(let status) = r.end else { return nil }
        let text = String(decoding: r.stdout + (mergeStderr ? r.stderr : Data()), as: UTF8.self)
        return Output(status: status, output: text, pid: pid)
    }
}
#endif
