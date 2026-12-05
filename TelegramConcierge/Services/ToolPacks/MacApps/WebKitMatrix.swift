import Foundation
#if os(macOS)
import Darwin

// MARK: - The local WebKit isolation matrix (plan §27.3, §29)
//
// Runs the `__webkit-pdf` helper on fixture pages that ask for every kind of
// traffic the plan lists, against canaries on every destination of this
// machine, in three variants: the positive control (rule list off, page
// JavaScript on, prefetch switches on, icon delegate), the same with page
// JavaScript off, and production. A case is covered only if its own control
// fired (or a recorded independent reason applies: JavaScript-only
// mechanisms, §27.3 (b); link prefetch, §29) and production recorded nothing.
// Anything missing or inconclusive writes no admission record.

struct WebKitMatrixCase: Codable, Equatable, Sendable {
    var id: String
    var destination: String
    var covered: Bool
    /// How it is covered ("control fired; production silent", "JavaScript-only
    /// mechanism: …", "§29 …") or why it is not.
    var reason: String
}

struct WebKitPrefetchDetermination: Codable, Equatable, Sendable {
    /// Feature switch names → value read back after setting, per control run.
    var features: [String: Bool]
    var controlFired: Bool
    var reasons: [String]
}

struct WebKitMatrixRecord: Codable, Equatable, Sendable {
    var build: String
    var isolationConfigId: String
    var network: String
    var admitted: Bool
    var cases: [WebKitMatrixCase]
    var prefetch: WebKitPrefetchDetermination?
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
    static func page(origin: String, preconnectOrigin: String, udp: (host: String, port: UInt16)) -> String {
        let o = origin
        let stunHost = udp.host.contains(":") ? "[\(udp.host)]" : udp.host
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <link rel="stylesheet" href="\(o)/s.css"><link rel="preload" as="style" href="\(o)/preload.css">
        <link rel="icon" href="\(o)/fav.ico"><link rel="prefetch" href="\(o)/prefetch">
        <link rel="preconnect" href="\(preconnectOrigin)">
        <style>@import url("\(o)/imp.css"); @font-face { font-family: C; src: url("\(o)/font.woff") }
        body { background: url("\(o)/bg.png"); font-family: C }</style></head>
        <body><p>Briglia isolation matrix</p><img src="\(o)/img.png"><img src="\(o)/redir.png">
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
                        production p: WebKitMatrixObservation) -> (cases: [WebKitMatrixCase], prefetch: WebKitPrefetchDetermination?) {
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
        // §29: link prefetch.
        let fired = c.paths.contains("/prefetch") || n.paths.contains("/prefetch")
        let switches = c.features
        var reasons: [String] = []
        let covered: Bool
        if fired {
            covered = true
            reasons = ["the control fired, so the normal rule applies: production must be (and was checked) silent"]
        } else if !switches.isEmpty, Set(switches.keys) == WebKitIsolation.prefetchFeatures, switches.values.allSatisfy({ $0 }) {
            covered = true
            reasons = ["(a) positive control with the prefetch feature switches enabled (\(switches.keys.sorted().joined(separator: ", "))) sent nothing: this build does not perform link prefetch",
                       "(b) production runs with the block-all rule list, a non-persistent store and page JavaScript off; every other subresource control fired and was blocked in the same run"]
        } else {
            covered = false
            reasons = ["the prefetch feature switches could not be set and read back (\(switches)): inconclusive"]
        }
        add("prefetch", covered, reasons.joined(separator: "; "))
        return (out, WebKitPrefetchDetermination(features: switches, controlFired: fired, reasons: reasons))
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
    /// prints "not in table", so the answer is read from the output: a route
    /// exists only when an `interface:` line comes back. Anything else that
    /// is not a clean "not in table" counts as a route (fail closed).
    static func hasDefaultRoute(_ family: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/route")
        p.arguments = ["-n", "get", family, "default"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        guard (try? p.run()) != nil else { return true }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return routeOutputMeansRoute(text)
    }

    static func routeOutputMeansRoute(_ text: String) -> Bool {
        if text.contains("interface:") { return true }
        return !text.contains("not in table")
    }
}
#endif
