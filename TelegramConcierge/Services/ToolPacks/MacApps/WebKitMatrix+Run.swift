import Foundation
#if os(macOS)

extension WebKitMatrix {
    static let settle: Double = 3
    /// A refused result is cached this long for the same key, so a refused
    /// machine does not pay a full matrix on every render.
    static let negativeCacheSeconds: TimeInterval = 600
    static var recordURL: URL { MacAppRecords.dir.appendingPathComponent("webkit-matrix.json") }

    // MARK: Admission (§27.3 (b))

    /// A complete, passing local matrix for this exact build, configuration
    /// and network environment; runs the matrix when no fresh record exists
    /// (needs a GUI session for the helper).
    static func localAdmission(build: String?, helper: String) -> (admitted: Bool, why: String) {
        guard let build else { return (false, "WebKit build unknown") }
        let env = environment()
        if let r = try? PackFS.readJSON(WebKitMatrixRecord.self, recordURL), r.build == build,
           r.isolationConfigId == WebKitIsolation.isolationConfigId, r.network == env.fingerprint {
            if r.admitted { return (true, "local matrix passed \(r.at)") }
            if Date().timeIntervalSince(r.at) < negativeCacheSeconds { return (false, "local matrix refused: \(summary(r))") }
        }
        guard WebKitPDFHelper.hasGUISession() else { return (false, "no GUI session to run the local matrix") }
        let r = run(build: build, env: env, helper: helper)
        try? PackFS.writeJSON(r, recordURL)
        return r.admitted ? (true, "local matrix passed") : (false, "local matrix refused: \(summary(r))")
    }

    static func summary(_ r: WebKitMatrixRecord) -> String {
        let missing = r.cases.filter { !$0.covered }.map { "\($0.id)@\($0.destination): \($0.reason)" }
        return (r.problems + missing).prefix(4).joined(separator: "; ")
    }

    // MARK: Running

    static func run(build: String, env: Environment, helper: String) -> WebKitMatrixRecord {
        var cases: [WebKitMatrixCase] = []
        var problems = env.problems
        var prefetch: [WebKitPrefetchDetermination] = []
        var withRules: [String: String] = [:]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-webkit-matrix-\(UUID().uuidString)", isDirectory: true)
        do { try PrivateStorage.ensureDirectory(root) } catch { problems.append("scratch folder: \(error)") }
        defer { HeadlessShellPDF.removeRunFolder(root) }
        if problems.isEmpty {
            for d in env.destinations {
                switch destination(d, root: root, helper: helper) {
                case .success(let r):
                    cases += r.cases
                    if let pf = r.prefetch { prefetch.append(pf) }
                    withRules[d] = r.withRules
                case .failure(let why): problems.append("\(d): \(why)")
                }
            }
            cases += dnsCases(root: root, helper: helper)
            cases += proxyCases(root: root, helper: helper)
        }
        let admitted = problems.isEmpty && !cases.isEmpty && cases.allSatisfy(\.covered)
        return WebKitMatrixRecord(build: build, isolationConfigId: WebKitIsolation.isolationConfigId, network: env.fingerprint,
                                  admitted: admitted, cases: cases, prefetch: prefetch, javaScriptWithRules: withRules,
                                  problems: problems, at: Date())
    }

    struct HelperRun { var ok: Bool; var json: [String: Any] }

    static func helperRun(_ helper: String, page: URL, root: URL, variant: String, proxy: String? = nil) -> HelperRun {
        let dir = root.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try? PrivateStorage.ensureDirectory(dir)
        var args = ["__webkit-pdf", "--in", page.path, "--out", dir.appendingPathComponent("out.pdf").path, "--paper", "a4",
                    "--run-dir", dir.path, "--variant", variant, "--settle", "\(settle)"]
        if let proxy { args += ["--proxy", proxy] }
        var env = ProcessInfo.processInfo.environment
        env["TMPDIR"] = dir.path + "/"
        let r = GroupProcess.run(helper, args, env: env, cwd: dir.path, deadline: 40, outputDir: dir)
        let line = String(decoding: r.stdout, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
        let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        return HelperRun(ok: obj["ok"] as? Bool == true, json: obj)
    }

    static func observe(_ main: LoopbackCanary, _ pre: LoopbackCanary, _ h: HelperRun) -> WebKitMatrixObservation {
        Thread.sleep(forTimeInterval: 1)
        let m = main.counts, p = pre.counts
        let paths = Set(m.requests.compactMap { line -> String? in
            let parts = line.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            return String(parts[1].split(separator: "?").first ?? parts[1])
        })
        main.reset(); pre.reset()
        return WebKitMatrixObservation(paths: paths, tcpAccepts: m.tcpAccepts, udpPackets: m.udpPackets, preconnectAccepts: p.tcpAccepts,
                                       features: (h.json["features"] as? [String: Bool]) ?? [:],
                                       iconDelegate: h.json["iconDelegate"] as? Bool ?? false, helperOK: h.ok)
    }

    static func destination(_ d: String, root: URL, helper: String)
        -> Result<(cases: [WebKitMatrixCase], prefetch: WebKitPrefetchDetermination?, withRules: String), MatrixError> {
        let main: LoopbackCanary, pre: LoopbackCanary
        do { main = try LoopbackCanary(host: d); pre = try LoopbackCanary(host: d) } catch {
            return .failure(MatrixError("canary unavailable: \(error)"))
        }
        defer { main.stop(); pre.stop() }
        let page = root.appendingPathComponent("page-\(UUID().uuidString).html")
        do {
            try PrivateStorage.writeAtomically(Data(self.page(origin: main.origin, preconnectOrigin: pre.origin, udp: (d, main.udpPort),
                                                              hostnameOrigin: d == "127.0.0.1" ? "http://localhost:\(main.tcpPort)" : nil).utf8),
                                               to: page, mode: 0o600)
        } catch { return .failure(MatrixError("cannot write the page: \(error)")) }
        let c = observe(main, pre, helperRun(helper, page: page, root: root, variant: "control"))
        let n = observe(main, pre, helperRun(helper, page: page, root: root, variant: "control-nojs"))
        let p = observe(main, pre, helperRun(helper, page: page, root: root, variant: "production"))
        // Recorded, not judged: page JavaScript on with the rule list on (§27.3).
        let j = observe(main, pre, helperRun(helper, page: page, root: root, variant: "rules-js"))
        let withRules = j.helperOK ? "TCP \(j.tcpAccepts), UDP \(j.udpPackets), preconnect \(j.preconnectAccepts), paths \(j.paths.sorted())"
                                   : "run did not complete"
        let r = evaluate(destination: d, control: c, noJS: n, production: p, hostnameCase: d == "127.0.0.1")
        return .success((r.cases, r.prefetch, withRules))
    }

    struct MatrixError: Error, CustomStringConvertible { let description: String; init(_ d: String) { description = d } }

    // MARK: Proxy (§27.3 item 4)

    /// A canary HTTP CONNECT proxy on loopback and a page with a
    /// non-loopback target (TEST-NET-3): the control must reach the proxy,
    /// production must not.
    static func proxyCases(root: URL, helper: String) -> [WebKitMatrixCase] {
        func fail(_ why: String) -> [WebKitMatrixCase] { [WebKitMatrixCase(id: "proxy", destination: "proxy", covered: false, reason: why)] }
        guard let proxy = try? LoopbackCanary() else { return fail("proxy canary unavailable") }
        defer { proxy.stop() }
        let page = root.appendingPathComponent("proxy-\(UUID().uuidString).html")
        guard (try? PrivateStorage.writeAtomically(Data(#"<html><body><img src="http://203.0.113.9/p.png"><link rel="stylesheet" href="http://203.0.113.9/p.css"></body></html>"#.utf8), to: page, mode: 0o600)) != nil else {
            return fail("cannot write the page")
        }
        let addr = "127.0.0.1:\(proxy.tcpPort)"
        let c = helperRun(helper, page: page, root: root, variant: "control", proxy: addr)
        Thread.sleep(forTimeInterval: 1)
        let controlHits = proxy.counts.tcpAccepts
        proxy.reset()
        let p = helperRun(helper, page: page, root: root, variant: "production", proxy: addr)
        Thread.sleep(forTimeInterval: 1)
        let prodHits = proxy.counts.tcpAccepts
        guard c.ok, p.ok else { return fail("a helper run did not complete") }
        guard controlHits > 0 else { return fail("control did not reach the proxy (inconclusive)") }
        return [WebKitMatrixCase(id: "proxy", destination: "proxy", covered: prodHits == 0,
                                 reason: prodHits == 0 ? "control reached the proxy (\(controlHits)); production did not" : "production reached the proxy (\(prodHits))")]
    }
}
#endif
