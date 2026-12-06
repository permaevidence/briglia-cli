import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Per-generation isolation self-test (plan §31.5, after §28.3)
//
// Before a generation of the pack prints for the first time: one render of a
// page asking for every loopback traffic kind the canary sees (stylesheet,
// @import, background, image, iframe, fetch, XHR, WebSocket, WebRTC/STUN) in
// the production configuration (print copy with the CSP + network-off flags,
// sandbox on, no Linux part 2) must leave both canaries silent; the same page
// as it is, flags off, must reach both (else the test proves nothing). Only a
// pass is cached, keyed by pin digest, generation folder and isolationConfigId.

struct HTMLPDFSelfTestRecord: Codable, Equatable, Sendable {
    var digest: String
    var generation: String
    var isolationConfigId: String
    var version: String
    var passedAt: Date
    var productionTcp: Int
    var productionUdp: Int
    var controlTcp: Int
    var controlUdp: Int
}

enum HTMLPDFIsolationSelfTest {
    enum Admission: Equatable {
        case passed
        /// The command was asked to stop during the test (round-2 review).
        case cancelled
        /// Linux libraries or sandbox: a refusal with the exact command.
        case blocked(HTMLPDFFailure)
        case failed(String)
    }

    static var recordURL: URL { MacAppRecords.dir.appendingPathComponent("html-pdf-selftest.json") }

    static func cached(_ e: HTMLPDFEngine, configId: String = HeadlessShellPDF.isolationConfigId) -> HTMLPDFSelfTestRecord? {
        ((try? PackFS.readJSON([HTMLPDFSelfTestRecord].self, recordURL)) ?? []).first {
            $0.digest == e.digest && $0.generation == e.generation && $0.isolationConfigId == configId
        }
    }

    /// Best effort: a lost record only means the test runs again.
    static func remember(_ r: HTMLPDFSelfTestRecord) {
        var all = (try? PackFS.readJSON([HTMLPDFSelfTestRecord].self, recordURL)) ?? []
        all.removeAll { $0.digest == r.digest && $0.generation == r.generation && $0.isolationConfigId == r.isolationConfigId }
        all.append(r)
        try? PackFS.writeJSON(Array(all.suffix(16)), recordURL)
    }

    static func admit(_ e: HTMLPDFEngine) -> Admission {
        if cached(e) != nil { return .passed }
        switch run(e) {
        case .passed(let rec): remember(rec); return .passed
        case .leaked(let tcp, let udp): return .failed("traffic left the engine (tcp \(tcp), udp \(udp))")
        case .inconclusive(let why): return .failed("could not run (\(why))")
        case .blocked(let f): return .blocked(f)
        case .cancelled: return .cancelled
        }
    }

    enum Result: Equatable {
        case passed(HTMLPDFSelfTestRecord)
        case leaked(tcp: Int, udp: Int)
        case inconclusive(String)
        case blocked(HTMLPDFFailure)
        case cancelled
    }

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

    static func run(_ e: HTMLPDFEngine, settle: TimeInterval = 2) -> Result {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-chs-selftest-\(UUID().uuidString)", isDirectory: true)
        do { try PrivateStorage.ensureDirectory(dir) } catch { return .inconclusive("cannot create a scratch folder: \(error)") }
        defer { HeadlessShellPDF.removeRunFolder(dir) }
        let canary: LoopbackCanary
        do { canary = try LoopbackCanary() } catch { return .inconclusive("loopback canary unavailable: \(error)") }
        defer { canary.stop() }
        let html = dir.appendingPathComponent("selftest.html")
        do { try PrivateStorage.writeAtomically(Data(page(tcp: canary.tcpPort, udp: canary.udpPort).utf8), to: html, mode: 0o600) } catch {
            return .inconclusive("cannot write the test page: \(error)")
        }
        func once(_ isolated: Bool, _ name: String) -> (LoopbackCanary.Counts, HeadlessShellPDF.Print) {
            canary.reset()
            let out = HeadlessShellPDF.printPage(executable: e.executable, input: html, output: dir.appendingPathComponent(name), paper: "a4",
                                                 fontsDir: e.fontsDir, fontsConf: e.fontsConf, isolated: isolated, part2: false)
            Thread.sleep(forTimeInterval: settle)
            return (canary.counts, out)
        }
        let (prod, prodOut) = once(true, "production.pdf")
        if prodOut == .done(.cancelled) || prodOut == .refused(.cancelled) || GroupProcess.cancelRequested { return .cancelled }
        if case .done(let o) = prodOut, let f = blocking(o) { return .blocked(f) }
        guard case .done(.pdf) = prodOut else { return .inconclusive("the production run did not print: \(prodOut)") }
        if prod.tcpAccepts > 0 || prod.udpPackets > 0 { return .leaked(tcp: prod.tcpAccepts, udp: prod.udpPackets) }
        let (ctl, ctlOut) = once(false, "control.pdf")
        if ctlOut == .done(.cancelled) || GroupProcess.cancelRequested { return .cancelled }
        guard case .done(.pdf) = ctlOut else { return .inconclusive("the control run did not print: \(ctlOut)") }
        guard ctl.tcpAccepts > 0, ctl.udpPackets > 0 else {
            return .inconclusive("the control reached tcp \(ctl.tcpAccepts) / udp \(ctl.udpPackets) times; both must fire")
        }
        return .passed(HTMLPDFSelfTestRecord(digest: e.digest, generation: e.generation, isolationConfigId: HeadlessShellPDF.isolationConfigId,
                                             version: e.version, passedAt: Date(), productionTcp: prod.tcpAccepts, productionUdp: prod.udpPackets,
                                             controlTcp: ctl.tcpAccepts, controlUdp: ctl.udpPackets))
    }

    /// Outcomes that are a property of this computer, not of the engine.
    static func blocking(_ o: HeadlessShellPDF.Outcome) -> HTMLPDFFailure? {
        switch o {
        case .sandboxUnavailable(let d):
            #if os(Linux)
            return HTMLPDFFailure(error: "render_isolation_unavailable", cause: "sandbox_unavailable", detail: d, userAction: LinuxChromiumSystem.sandboxUserAction())
            #else
            return HTMLPDFFailure(error: "render_isolation_unavailable", cause: "sandbox_unavailable", detail: d)
            #endif
        case .missingLibraries(let lib):
            #if os(Linux)
            return LinuxChromiumSystem.missingLibrariesFailure([lib])
            #else
            return HTMLPDFFailure(error: "missing_system_libraries", cause: lib)
            #endif
        default: return nil
        }
    }
}
