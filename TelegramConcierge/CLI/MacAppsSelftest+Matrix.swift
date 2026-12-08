import Foundation
#if os(macOS)
import CoreGraphics

// MARK: - The local WebKit matrix (§27.3, §29)

extension MacAppsHarness {
    func runMatrix() {
        runMatrixEvaluation()
        runMatrixPrefetch()
        runMatrixDNSParsing()
        runMatrixAdmissionCache()
        runMatrixVerdict()
        runMatrixReal()
    }

    /// A control that fired everything, a no-JS control that fired only the
    /// script-free cases, a silent production.
    func goodObservations() -> (WebKitMatrixObservation, WebKitMatrixObservation, WebKitMatrixObservation) {
        let plain = Set(WebKitMatrix.plainCases.map(\.1) + ["/fav.ico", "/prefetch", "/host.png"])
        let script = Set(WebKitMatrix.scriptCases.map(\.1))
        let on = Dictionary(uniqueKeysWithValues: WebKitIsolation.prefetchFeatures.map { ($0, true) })
        let c = WebKitMatrixObservation(paths: plain.union(script), tcpAccepts: 20, udpPackets: 1, preconnectAccepts: 1,
                                        features: on, iconDelegate: true, helperOK: true)
        let n = WebKitMatrixObservation(paths: plain, tcpAccepts: 12, udpPackets: 0, preconnectAccepts: 1,
                                        features: on, iconDelegate: true, helperOK: true)
        let p = WebKitMatrixObservation(paths: [], tcpAccepts: 0, udpPackets: 0, preconnectAccepts: 0,
                                        features: [:], iconDelegate: false, helperOK: true)
        return (c, n, p)
    }

    func covered(_ cases: [WebKitMatrixCase], _ id: String) -> Bool? { cases.first { $0.id == id }?.covered }

    func runMatrixEvaluation() {
        run("matrix evaluation") {
            let (c, n, p) = goodObservations()
            let all = WebKitMatrix.evaluate(destination: "127.0.0.1", control: c, noJS: n, production: p).cases
            check("MF1", "a complete control set and a silent production cover every case",
                  !all.isEmpty && all.allSatisfy(\.covered), "\(all.filter { !$0.covered })")
            var c2 = c; c2.paths.remove("/s.css")
            check("MF2", "a control that never fired leaves its case uncovered (silence is not enough)",
                  covered(WebKitMatrix.evaluate(destination: "d", control: c2, noJS: n, production: p).cases, "stylesheet") == false)
            var p2 = p; p2.udpPackets = 1
            var p3 = p; p3.preconnectAccepts = 1
            check("MF3", "any production traffic (UDP, a preconnect) fails the production case",
                  covered(WebKitMatrix.evaluate(destination: "d", control: c, noJS: n, production: p2).cases, "production") == false
                  && covered(WebKitMatrix.evaluate(destination: "d", control: c, noJS: n, production: p3).cases, "production") == false)
            var n2 = n; n2.paths.insert("/fetch"); n2.udpPackets = 1
            let r = WebKitMatrix.evaluate(destination: "d", control: c, noJS: n2, production: p).cases
            check("MF4", "a script mechanism that fires with page JavaScript off is not covered by the JavaScript-off reason",
                  covered(r, "fetch") == false && covered(r, "webrtc") == false)
            var c3 = c; c3.iconDelegate = false
            check("MF5", "favicon needs the icon-delegate control to fire",
                  covered(WebKitMatrix.evaluate(destination: "d", control: c3, noJS: n, production: p).cases, "favicon") == false)
            var c4 = c; c4.helperOK = false
            let broken = WebKitMatrix.evaluate(destination: "d", control: c4, noJS: n, production: p).cases
            check("MF6", "an incomplete helper run covers nothing", broken.count == 1 && broken[0].covered == false)
            let html = WebKitMatrix.page(origin: "http://127.0.0.1:1", preconnectOrigin: "http://127.0.0.1:2", udp: ("::1", 3))
            check("MF8", "route output is read, not the exit status: only the exact 'not in table' diagnostic is no route",
                  !WebKitMatrix.routeOutputMeansRoute("route: writing to routing socket: not in table\n")
                  && WebKitMatrix.routeOutputMeansRoute("   route to: default\ninterface: en1\n")
                  && WebKitMatrix.routeOutputMeansRoute("route: unexpected failure\n")
                  && WebKitMatrix.routeOutputMeansRoute("something else; not in table\n"))
            let t0 = Date()
            let slow = MatrixTool.run("/bin/sleep", ["30"], deadline: 1)
            check("MF9", "the matrix's own commands are bounded: a command past its deadline is stopped and gives no answer",
                  slow == nil && Date().timeIntervalSince(t0) < 10)
            check("MF7", "fixture pages use explicit targets only (no scheme-relative URL) and bracket IPv6 for STUN",
                  !html.contains("=\"//") && !html.contains("url(\"//") && html.contains("stun:[::1]:3"))
        }
    }

    func runMatrixPrefetch() {
        run("matrix prefetch") {
            let (c, n, p) = goodObservations()
            let r = WebKitMatrix.evaluate(destination: "d", control: c, noJS: n, production: p)
            check("MF10", "prefetch is covered when its control (switches read back on) fired and production is silent",
                  covered(r.cases, "prefetch") == true && r.prefetch?.controlFired == true && r.prefetch?.destination == "d")
            var off = c; off.features["LinkPrefetchEnabled"] = false
            var missing = c; missing.features = [:]
            check("MF11", "switches not read back as on refuse prefetch even when the control fired",
                  covered(WebKitMatrix.evaluate(destination: "d", control: off, noJS: n, production: p).cases, "prefetch") == false
                  && covered(WebKitMatrix.evaluate(destination: "d", control: missing, noJS: n, production: p).cases, "prefetch") == false)
            var silent = c; silent.paths.remove("/prefetch")
            let s = WebKitMatrix.evaluate(destination: "d", control: silent, noJS: n, production: p)
            check("MF12", "v7.6: a silent prefetch control means no admission (no fallback), and the record says the control did not fire",
                  covered(s.cases, "prefetch") == false && s.prefetch?.controlFired == false && !s.cases.allSatisfy(\.covered))
            var noHost = c; noHost.paths.remove("/host.png")
            check("MF13", "the image-by-host-name case needs its own HTTP control (checked where the page has it)",
                  covered(WebKitMatrix.evaluate(destination: "127.0.0.1", control: noHost, noJS: n, production: p, hostnameCase: true).cases, "image-hostname") == false
                  && covered(WebKitMatrix.evaluate(destination: "127.0.0.1", control: c, noJS: n, production: p, hostnameCase: true).cases, "image-hostname") == true
                  && WebKitMatrix.page(origin: "http://127.0.0.1:1", preconnectOrigin: "http://127.0.0.1:2", udp: ("127.0.0.1", 3),
                                       hostnameOrigin: "http://localhost:1").contains(#"src="http://localhost:1/host.png""#))
        }
    }

    func runMatrixDNSParsing() {
        run("matrix dns") {
            let text = """
            2026-12-04 18:29:00.219 Df mDNSResponder[238:1429da0] [com.apple.mdns:dnssd_server] [R1] getaddrinfo start -- flags: 0xC000D000, hostname: <private> <dn:AAAAAA>, client pid: 9 (com.apple.WebKi), d
            2026-12-04 18:29:00.300 Df mDNSResponder[238:1429da0] [R1b] getaddrinfo start -- hostname: <private> <dn:BBBBBB>, client pid: 9 (com.apple.WebKi), d
            2026-12-04 18:29:00.400 Df mDNSResponder[238:1429da0] [R1c] getaddrinfo start -- hostname: <private> <dn:CCCCCC>, client pid: 9 (com.apple.WebKi), d
            2026-12-04 18:29:03.000 Df mDNSResponder[238:1429da0] [R1d] getaddrinfo start -- hostname: <private> <dn:BBBBBB>, client pid: 9 (com.apple.WebKi), d
            2026-12-04 18:29:05.100 Df mDNSResponder[238:b9a] [R2] DNSServiceQueryRecord START -- qname: <private> <dn:AAAAAA>, client pid: 10 (dscacheutil), name hash: <dn:AAAAAA>
            2026-12-04 18:29:07.000 Df mDNSResponder[238:b9a] [R3] DNSServiceQueryRecord START -- qname: <private> <dn:CCCCCC>, client pid: 77 (dscacheutil), name hash: <dn:CCCCCC>
            2026-12-04 18:29:07.100 Df mDNSResponder[238:b9a] [R4] DNSServiceQueryRecord START -- qname: <private> <dn:BBB+/=>, client pid: 11 (dscacheutil), name hash: <dn:BBB+/=>
            garbage line
            """
            let lines = WebKitMatrix.parseLog(text)
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let t = { (s: String) -> Date in f.date(from: "2026-12-04 18:29:\(s)")! }
            check("MF20", "mDNSResponder lines parse to time, token, and the dscacheutil pid when present",
                  lines.count == 7 && lines[0].tag == "dn:AAAAAA" && !lines[0].fromCalibration && lines[4].calibrationPid == 10
                  && lines[5].calibrationPid == 77 && lines[6].tag == "dn:BBB+/=")
            check("MF21", "calibration takes only the lookup of the dscacheutil Briglia launched (a foreign one in the window is ignored)",
                  WebKitMatrix.calibrationTag(lines, pid: 11, from: t("06"), to: t("10")) == "dn:BBB+/="
                  && WebKitMatrix.calibrationTag(lines, pid: 10, from: t("05"), to: t("06")) == "dn:AAAAAA"
                  && WebKitMatrix.calibrationTag(lines, pid: 12, from: t("00"), to: t("10")) == nil
                  && WebKitMatrix.tags(lines, from: t("00"), to: t("02")) == ["dn:AAAAAA", "dn:BBBBBB", "dn:CCCCCC"]
                  && WebKitMatrix.tags(lines, from: t("02"), to: t("05")) == ["dn:BBBBBB"])
        }
    }

    func runMatrixAdmissionCache() {
        run("matrix admission") {
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil; unsetenv("BRIGLIA_PACK_TEST_NO_GUI") }
            setenv("BRIGLIA_PACK_TEST_NO_GUI", "1", 1)
            let env = WebKitMatrix.environment()
            func record(build: String = "B1", config: String = WebKitIsolation.isolationConfigId, network: String? = nil,
                        admitted: Bool, age: TimeInterval = 0) -> WebKitMatrixRecord {
                WebKitMatrixRecord(build: build, isolationConfigId: config, network: network ?? env.fingerprint, admitted: admitted,
                                   cases: [], prefetch: [], javaScriptWithRules: [:], problems: [], at: Date().addingTimeInterval(-age))
            }
            func admit(_ r: WebKitMatrixRecord) -> (Bool, String) {
                try? PackFS.writeJSON(r, WebKitMatrix.recordURL)
                let a = WebKitMatrix.localAdmission(build: "B1", helper: "/nonexistent")
                return (a.admitted, a.why)
            }
            let again = WebKitMatrix.environment()
            check("MF33", "the network fingerprint is stable across calls (no object addresses in it)", again.fingerprint == env.fingerprint)
            check("MF30", "a passing record for this build, configuration and network admits", admit(record(admitted: true)).0)
            let other = [admit(record(build: "B2", admitted: true)), admit(record(config: "x", admitted: true)),
                         admit(record(network: "n", admitted: true))]
            check("MF31", "a record for another build, configuration or network does not admit (the matrix must run again)",
                  other.allSatisfy { !$0.0 && $0.1.contains("no GUI") }, "\(other)")
            let fresh = admit(record(admitted: false)), stale = admit(record(admitted: false, age: 3600))
            check("MF32", "a recent refusal is reused; an old one runs the matrix again",
                  !fresh.0 && fresh.1.contains("refused") && !stale.0 && stale.1.contains("no GUI"), "\(fresh) \(stale)")
        }
    }

    /// The whole matrix on this machine (needs a GUI session; about a minute).
    func runMatrixReal() {
        run("matrix real") {
            guard CGSessionCopyCurrentDictionary() != nil else { check("MF40", "real matrix skipped: no GUI session", true); return }
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let helper = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath().path
            let a = WebKitMatrix.localAdmission(build: WebKitIsolation.build, helper: helper)
            let rec = try? PackFS.readJSON(WebKitMatrixRecord.self, WebKitMatrix.recordURL)
            let uncovered = rec?.cases.filter { !$0.covered } ?? []
            print("  (matrix: \(a.admitted ? "admitted" : "refused") — \(a.why))")
            check("MF40", "the real matrix runs to a record naming the build, every destination's cases, DNS and proxy",
                  rec?.build == WebKitIsolation.build && (rec?.cases.contains { $0.id == "dns-name" } ?? false)
                  && (rec?.cases.contains { $0.id == "proxy" } ?? false) && (rec?.cases.contains { $0.destination == "::1" } ?? false)
                  && (rec?.cases.contains { $0.id == "image-hostname" } ?? false)
                  && rec?.javaScriptWithRules["127.0.0.1"] != nil && rec?.prefetch.count == rec?.javaScriptWithRules.count,
                  "\(String(describing: rec?.problems))")
            if MatrixVerdict.ciMode() {
                // Release CI (a GitHub runner, set by the smoke harness): whether this runner's
                // WebKit build can be admitted is a host capability; the security properties
                // still block. Product admission (`WebKitMatrix.localAdmission`) is unchanged.
                let v = MatrixVerdict.judge(admitted: a.admitted, record: rec, ciMode: true)
                check("MF41", "on this CI runner no destination leaks and the admission follows the record (fail-closed)", v.ok, v.detail)
            } else {
                check("MF41", "on this Mac every case is covered and the build is admitted locally", a.admitted && uncovered.isEmpty,
                      "\(uncovered.map { "\($0.id)@\($0.destination): \($0.reason)" }) \(rec?.problems ?? [])")
            }
        }
    }

    /// The CI verdict on synthetic records (no WebKit needed).
    func runMatrixVerdict() {
        run("matrix verdict") {
            func rec(_ cases: [WebKitMatrixCase], admitted: Bool, problems: [String] = []) -> WebKitMatrixRecord {
                WebKitMatrixRecord(build: "B1", isolationConfigId: "c", network: "n", admitted: admitted, cases: cases,
                                   prefetch: [], javaScriptWithRules: [:], problems: problems, at: Date())
            }
            func cs(_ id: String, _ d: String, _ ok: Bool, _ why: String) -> WebKitMatrixCase {
                WebKitMatrixCase(id: id, destination: d, covered: ok, reason: why)
            }
            let dests = ["127.0.0.1", "::1", "192.0.2.14"]
            func base(prodLeakAt leak: String? = nil) -> [WebKitMatrixCase] {
                dests.flatMap { d in
                    [d == leak ? cs("production", d, false, "production reached the canary: 3 TCP, 0 UDP, 0 preconnect, paths [\"/css\"]")
                               : cs("production", d, true, "production recorded nothing"),
                     cs("stylesheet", d, true, "control fired; production silent"),
                     cs("prefetch", d, false, "the prefetch feature switches were not set and read back as on ([\"LinkPrefetchEnabled\": true]): no admission")]
                } + [cs("dns-name", "dns", false, "calibration lookups not seen in the log (inconclusive)"),
                     cs("proxy", "proxy", true, "control reached the proxy (2); production did not")]
            }
            let runner = rec(base(), admitted: false)
            check("MF42", "CI mode: a refused build whose only gaps are host capabilities (prefetch switches, DNS log) passes; strict mode does not",
                  MatrixVerdict.judge(admitted: false, record: runner, ciMode: true).ok
                  && !MatrixVerdict.judge(admitted: false, record: runner, ciMode: false).ok,
                  MatrixVerdict.judge(admitted: false, record: runner, ciMode: true).detail)
            let leaks = dests.map { MatrixVerdict.judge(admitted: false, record: rec(base(prodLeakAt: $0), admitted: false), ciMode: true) }
            check("MF43", "CI mode: production traffic at ANY destination fails (loopback v4, v6 and the LAN address)",
                  leaks.allSatisfy { !$0.ok && $0.detail.contains("production") }, "\(leaks.map(\.detail))")
            var proxyLeak = base(); proxyLeak[proxyLeak.count - 1] = cs("proxy", "proxy", false, "production reached the proxy (1)")
            var dnsLeak = base(); dnsLeak[dnsLeak.count - 2] = cs("dns-name", "dns", false, "production looked the name up")
            var jsOff = base(); jsOff.append(cs("fetch", "::1", false, "fired with page JavaScript off"))
            var noRun = base().filter { !($0.id == "production" && $0.destination == "::1") }
            noRun.append(cs("runs", "::1", false, "a helper run did not complete (control true, no-JS true, production false)"))
            let others = [proxyLeak, dnsLeak, jsOff, noRun].map { MatrixVerdict.judge(admitted: false, record: rec($0, admitted: false), ciMode: true) }
            check("MF44", "CI mode: a proxy or DNS leak, a mechanism firing with JavaScript off, or a destination without a production run fails",
                  others.allSatisfy { !$0.ok }, "\(others.map(\.detail))")
            let wrongAdmit = MatrixVerdict.judge(admitted: true, record: runner, ciMode: true)
            let recordSays = MatrixVerdict.judge(admitted: false, record: rec(base(), admitted: true), ciMode: true)
            let problems = MatrixVerdict.judge(admitted: false, record: rec(base(), admitted: false, problems: ["::1: listener"]), ciMode: true)
            let none = MatrixVerdict.judge(admitted: false, record: nil, ciMode: true)
            check("MF45", "CI mode: admission despite a gap, a record that disagrees, matrix problems or no record fail (fail-closed)",
                  !wrongAdmit.ok && !recordSays.ok && !problems.ok && !none.ok,
                  "\(wrongAdmit.detail) | \(recordSays.detail) | \(problems.detail) | \(none.detail)")
            let ciEnv = [MatrixVerdict.key: "1", "GITHUB_ACTIONS": "true"]
            check("MF46", "CI mode needs the dev-only smoke seam AND GitHub Actions, and is never on in a release version",
                  MatrixVerdict.ciMode(environment: ciEnv, version: "1.0.0-dev")
                  && !MatrixVerdict.ciMode(environment: ciEnv, version: "1.0.0")
                  && !MatrixVerdict.ciMode(environment: ["GITHUB_ACTIONS": "true"], version: "1.0.0-dev")
                  && !MatrixVerdict.ciMode(environment: [MatrixVerdict.key: "1"], version: "1.0.0-dev")
                  && !MatrixVerdict.ciMode(environment: [MatrixVerdict.key: "1", "GITHUB_ACTIONS": "1"], version: "1.0.0-dev"))
        }
    }
}

/// MF41's verdict. Selftest code only: the product's admission
/// (`WebKitMatrix.localAdmission`) never reads it.
enum MatrixVerdict {
    /// Set by the smoke harness only on GitHub Actions; a `BRIGLIA_PACK_TEST_` seam, so a
    /// release version ignores it (PackSeams.env).
    static let key = "BRIGLIA_PACK_TEST_CI_RUNNER"

    static func ciMode(environment: [String: String] = ProcessInfo.processInfo.environment, version: String = adaCLIVersion) -> Bool {
        PackSeams.env(key, environment: environment, version: version) == "1" && environment["GITHUB_ACTIONS"] == "true"
    }

    /// Gaps a runner may have without any traffic in production: a control that cannot
    /// fire there (or whose switches do not exist in that WebKit build).
    static func isCapabilityGap(_ c: WebKitMatrixCase) -> Bool {
        guard !["production", "runs"].contains(c.id) else { return false }
        return c.reason.contains("(inconclusive)") || c.reason.contains("were not set and read back as on")
            || c.reason.hasPrefix("control did not fire")
    }

    static func judge(admitted: Bool, record: WebKitMatrixRecord?, ciMode: Bool) -> (ok: Bool, detail: String) {
        guard let r = record else { return (false, "no matrix record") }
        let uncovered = r.cases.filter { !$0.covered }
        let text = "\(uncovered.map { "\($0.id)@\($0.destination): \($0.reason)" }) \(r.problems)"
        guard ciMode else { return (admitted && uncovered.isEmpty, text) }
        let complete = r.problems.isEmpty && !r.cases.isEmpty && uncovered.isEmpty
        if admitted != r.admitted || admitted != complete { return (false, "admission \(admitted) does not follow the record (record \(r.admitted), complete \(complete)): " + text) }
        if !r.problems.isEmpty { return (false, "matrix problems: \(r.problems)") }
        let dests = Set(r.cases.map(\.destination)).subtracting(["dns", "proxy"])
        for d in dests.sorted() where !r.cases.contains(where: { $0.id == "production" && $0.destination == d && $0.covered }) {
            return (false, "production at \(d) is not proven silent: " + text)
        }
        if let bad = uncovered.first(where: { !isCapabilityGap($0) }) {
            return (false, "\(bad.id)@\(bad.destination) is not a host-capability gap: \(bad.reason)")
        }
        return (true, "refused on this runner for host capabilities only: " + text)
    }
}
#endif
