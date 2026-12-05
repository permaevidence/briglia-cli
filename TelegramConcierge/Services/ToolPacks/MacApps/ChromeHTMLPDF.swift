import Foundation
#if os(macOS)
import CoreGraphics

/// HTML→PDF with the user's own (or Briglia-installed) Google Chrome (plan
/// §26.4): headless, a fresh throw-away profile per run, the mock keychain,
/// the network-off flags of §4.7 part 1; Chrome's own sandbox stays on and no
/// `sandbox-exec` is used. Executed directly, never through `open`.
enum ChromeHTMLPDF {
    /// Every Briglia-launched Chrome passes these (report §23: without
    /// `--use-mock-keychain` Chrome asked for the login keychain).
    static let baseFlags = [
        "--headless=new", "--no-first-run", "--no-default-browser-check",
        "--use-mock-keychain", "--no-pdf-header-footer",
    ]
    /// Network off (§4.7 part 1, §25.3 item 3).
    static let isolationFlags = [
        "--proxy-server=127.0.0.1:9", "--proxy-bypass-list=<-loopback>",
        "--host-resolver-rules=MAP * ~NOTFOUND",
        "--webrtc-ip-handling-policy=disable_non_proxied_udp",
        "--disable-background-networking",
    ]

    /// The flag set, hashed; a flag change is a new configuration that the
    /// proven list and the self-test cache must cover again.
    static var isolationConfigId: String { configId(base: baseFlags, isolation: isolationFlags) }

    static func configId(base: [String], isolation: [String]) -> String {
        HTMLPDFConfigId.of(.object([
            "engine": .string("chrome"), "format": .int(1),
            "base": .array(base.map { .string($0) }),
            "isolation": .array(isolation.map { .string($0) }),
        ]))
    }

    static func arguments(input: URL, output: URL, profile: URL, isolated: Bool = true) -> [String] {
        baseFlags + ["--user-data-dir=\(profile.path)"] + (isolated ? isolationFlags : [])
            + ["--print-to-pdf=\(output.path)", input.absoluteString]
    }

    /// Normal deadline; the first launch of a version gets 30 s (§26.4).
    static let deadline: TimeInterval = 60
    static let firstLaunchDeadline: TimeInterval = 30

    enum Outcome: Equatable {
        case pdf(pages: Int, seconds: Double)
        /// The child never finished within the first-launch deadline: a
        /// Gatekeeper first-open prompt would look exactly like this.
        case needsFirstOpen
        /// The code that started is not the admitted one (the app was
        /// replaced or updated since detection): nothing ran.
        case changed(String)
        case timedOut
        case failed(String)
    }

    /// One render into `output` (which must not exist). Success requires a
    /// fresh, valid PDF; Chrome's exit status alone is never trusted (§25.3
    /// item 4). The run folder holds the throw-away profile and is deleted.
    static func render(_ chrome: MacAppCandidate, input: URL, output: URL, isolated: Bool = true,
                       deadlines: (first: TimeInterval, normal: TimeInterval) = (firstLaunchDeadline, deadline)) -> Outcome {
        guard RuntimeFS.kind(output.path) == .absent else { return .failed("the output already exists") }
        let run = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-chrome-pdf-\(UUID().uuidString)", isDirectory: true)
        do { try PrivateStorage.ensureDirectory(run) } catch { return .failed("cannot create the run folder: \(error)") }
        defer { removeRunFolder(run) }
        let profile = run.appendingPathComponent("profile", isDirectory: true)
        let first = !MacAppRecords.hasLaunched(chrome.executable, chrome.version)
        var env = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": run.path + "/"]
        if let lang = ProcessInfo.processInfo.environment["LANG"] { env["LANG"] = lang }
        let r = GroupProcess.run(chrome.executable, arguments(input: input, output: output, profile: profile, isolated: isolated),
                                 env: env, cwd: run.path, deadline: first ? deadlines.first : deadlines.normal, outputDir: run,
                                 verify: { pid in
                                     let v = MacCodeCheck.validateRunning(pid: pid, requirement: chrome.requirement, cdhash: chrome.cdhash)
                                     return v.ok ? nil : v.message
                                 })
        switch r.end {
        case .notStarted(let why): return .failed("Chrome did not start: \(why)")
        case .refused(let why):
            MacAppDetector.invalidate(.chrome)
            return .changed(why)
        case .timedOut:
            discardPartial(output)
            return first ? .needsFirstOpen : .timedOut
        case .exited, .signaled:
            if let pages = validPDF(output) {
                MacAppRecords.recordLaunch(chrome.executable, chrome.version)
                return .pdf(pages: pages, seconds: r.seconds)
            }
            discardPartial(output)
            let tail = String(decoding: r.stderr.suffix(600), as: UTF8.self)
            return .failed("Chrome ended (\(r.end)) without a valid PDF\(tail.isEmpty ? "" : ": \(tail)")")
        }
    }

    /// Pages of a PDF that opens, or nil.
    static func validPDF(_ url: URL) -> Int? {
        guard RuntimeFS.kind(url.path) == .regular, let doc = CGPDFDocument(url as CFURL), doc.numberOfPages > 0 else { return nil }
        return doc.numberOfPages
    }

    static func discardPartial(_ url: URL) {
        if RuntimeFS.kind(url.path) == .regular { unlink(url.path) }
    }

    static func removeRunFolder(_ url: URL) {
        _ = try? PackFS.walk(url.path) { p, st in
            if (st.st_mode & S_IFMT) == S_IFDIR { _ = chmod(p, (st.st_mode | 0o700) & 0o7777) }
        }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Local loopback self-test (§26.4 item 2)

enum ChromeSelfTest {
    enum Result: Equatable {
        case passed(ChromeSelfTestRecord)
        /// Production flags let traffic through.
        case leaked(tcp: Int, udp: Int)
        /// The positive control recorded nothing (or could not run): the
        /// test proves nothing, so the render is refused.
        case inconclusive(String)
    }

    /// A page that asks for every kind of loopback traffic the canary can
    /// see: stylesheet, @import, background, image, iframe, fetch, XHR,
    /// WebSocket, and WebRTC (STUN over UDP).
    static func page(tcp: UInt16, udp: UInt16) -> String {
        let h = "http://127.0.0.1:\(tcp)"
        return """
        <!doctype html><html><head><meta charset="utf-8"><link rel="stylesheet" href="\(h)/s.css">
        <style>@import url("\(h)/imp.css"); body { background: url("\(h)/bg.png") }</style></head>
        <body><h1>Briglia isolation self-test</h1><img src="\(h)/i.png"><iframe src="\(h)/f"></iframe>
        <script>
        fetch("\(h)/fetch").catch(function(){});
        try { var x = new XMLHttpRequest(); x.open("GET", "\(h)/xhr"); x.send(); } catch (e) {}
        try { new WebSocket("ws://127.0.0.1:\(tcp)/ws"); } catch (e) {}
        try { var pc = new RTCPeerConnection({iceServers: [{urls: "stun:127.0.0.1:\(udp)"}]});
              pc.createDataChannel("x"); pc.createOffer().then(function (o) { return pc.setLocalDescription(o); }); } catch (e) {}
        </script></body></html>
        """
    }

    /// Production run first (must stay silent), then the control without
    /// the isolation flags (must reach both canaries). Each run is a full
    /// render whose PDF is discarded.
    static func run(_ chrome: MacAppCandidate, settle: TimeInterval = 2) -> Result {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-chrome-selftest-\(UUID().uuidString)", isDirectory: true)
        do { try PrivateStorage.ensureDirectory(dir) } catch { return .inconclusive("cannot create a scratch folder: \(error)") }
        defer { ChromeHTMLPDF.removeRunFolder(dir) }
        let canary: LoopbackCanary
        do { canary = try LoopbackCanary() } catch { return .inconclusive("loopback canary unavailable: \(error)") }
        defer { canary.stop() }
        let html = dir.appendingPathComponent("selftest.html")
        do { try PrivateStorage.writeAtomically(Data(page(tcp: canary.tcpPort, udp: canary.udpPort).utf8), to: html, mode: 0o600) } catch {
            return .inconclusive("cannot write the test page: \(error)")
        }
        func once(_ isolated: Bool, _ name: String) -> (LoopbackCanary.Counts, ChromeHTMLPDF.Outcome) {
            canary.reset()
            let out = ChromeHTMLPDF.render(chrome, input: html, output: dir.appendingPathComponent(name), isolated: isolated)
            Thread.sleep(forTimeInterval: settle)
            return (canary.counts, out)
        }
        let (prod, prodOut) = once(true, "production.pdf")
        guard case .pdf = prodOut else { return .inconclusive("the production run did not print: \(prodOut)") }
        if prod.tcpAccepts > 0 || prod.udpPackets > 0 { return .leaked(tcp: prod.tcpAccepts, udp: prod.udpPackets) }
        let (ctl, ctlOut) = once(false, "control.pdf")
        guard case .pdf = ctlOut else { return .inconclusive("the control run did not print: \(ctlOut)") }
        guard ctl.tcpAccepts > 0, ctl.udpPackets > 0 else {
            return .inconclusive("the control reached tcp \(ctl.tcpAccepts) / udp \(ctl.udpPackets) times; both must fire")
        }
        return .passed(ChromeSelfTestRecord(version: chrome.version, executable: chrome.executable, cdhash: chrome.cdhash,
                                            isolationConfigId: ChromeHTMLPDF.isolationConfigId, passedAt: Date(),
                                            productionTcp: prod.tcpAccepts, productionUdp: prod.udpPackets,
                                            controlTcp: ctl.tcpAccepts, controlUdp: ctl.udpPackets))
    }
}
#endif
