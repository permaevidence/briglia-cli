import Foundation
#if os(macOS)
import CoreGraphics
import Darwin
import PDFKit

/// A stand-in for Chrome that is real signed code: a copy of this very
/// binary inside `<dir>/Google Chrome.app`, signed ad hoc with the fixture
/// identifier, so the suspended-start code check (§26.4) applies to it as to
/// Chrome. Run under that name in a `-dev` build with a mode file beside the
/// app, `main` hands it to `FakeChromeMain` (nothing else runs). It writes
/// the fixture PDF to `--print-to-pdf=` and, per mode, reaches the loopback
/// canaries named in the page:
///   honest  – traffic only without the isolation flags (the real behaviour)
///   leak    – traffic with the isolation flags too
///   silent  – never any traffic (a control that cannot fire)
///   hang    – starts a child (`/bin/sleep 297`), then never ends
///   nopdf   – exits 0 without writing a PDF
///   exit2   – writes the PDF, then exits 2 (Chrome for Testing's watchdog)
enum FakeChrome {
    static let modeFile = "briglia-fake-chrome-mode"

    /// `<dir>/Google Chrome.app` + mode file + `fixture.pdf`; returns the
    /// candidate exactly as detection would (fixture requirement, cdhash).
    @discardableResult
    static func make(in dir: URL, version: String = "158.0.8127.108", mode: String = "honest") throws -> MacAppCandidate {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let app = dir.appendingPathComponent("Google Chrome.app")
        if RuntimeFS.kind(app.path) != .absent { PacksFixture.forceRemove(app) }
        let macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let me = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        try FileManager.default.copyItem(at: me, to: macos.appendingPathComponent("Google Chrome"))   // APFS clone
        let info: [String: Any] = ["CFBundleIdentifier": "com.google.Chrome", "CFBundleShortVersionString": version,
                                   "CFBundleVersion": version, "CFBundleExecutable": "Google Chrome", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try MacAppsFixture.sign(app, identifier: MacAppsFixture.fixtureId(.chrome))
        try writePDF(dir.appendingPathComponent("fixture.pdf"), pages: 2)
        try setMode(dir, mode)
        guard case .valid(let c) = MacAppDetector.examine(.init(path: app.path, source: "applications"), spec: MacAppsFixture.spec(.chrome)) else {
            throw PackStoreError("the fake Chrome does not validate")
        }
        return c
    }

    static func setMode(_ dir: URL, _ mode: String) throws { try Data(mode.utf8).write(to: dir.appendingPathComponent(modeFile)) }

    static func runs(_ dir: URL) -> Int {
        (try? String(contentsOf: dir.appendingPathComponent("runs"), encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    static func writePDF(_ url: URL, pages: Int) throws {
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { throw PackStoreError("cannot create a fixture PDF") }
        for _ in 0..<pages { ctx.beginPDFPage(nil); ctx.endPDFPage() }
        ctx.closePDF()
    }
}

/// The fake's behaviour (development builds only; see `FakeChrome`).
enum FakeChromeMain {
    /// `<dir>` when this process is a fake Chrome of a `-dev` build.
    static func fixtureDir(_ argv0: String) -> URL? {
        guard PackSeams.isDev, argv0.hasSuffix(".app/Contents/MacOS/Google Chrome") else { return nil }
        let dir = URL(fileURLWithPath: argv0).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return RuntimeFS.kind(dir.appendingPathComponent(FakeChrome.modeFile).path) == .regular ? dir : nil
    }

    static func run(_ dir: URL, _ args: [String]) -> Never {
        let mode = ((try? String(contentsOf: dir.appendingPathComponent(FakeChrome.modeFile), encoding: .utf8)) ?? "honest")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        append(dir.appendingPathComponent("runs"), "x\n")
        try? Data(args.joined(separator: " ").utf8).write(to: dir.appendingPathComponent("last-args"))
        var out = "", isolated = false, page = ""
        for a in args {
            if a.hasPrefix("--print-to-pdf=") { out = String(a.dropFirst("--print-to-pdf=".count)) }
            if a.hasPrefix("--proxy-server=") { isolated = true }
            if a.hasPrefix("file://") { page = URL(string: a)?.path ?? "" }
        }
        if mode == "hang" {
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("297"), nil]
            _ = posix_spawn(&pid, "/bin/sleep", nil, nil, argv, nil)
            while true { sleep(60) }
        }
        if (mode == "honest" && !isolated) || mode == "leak", let html = try? String(contentsOfFile: page, encoding: .utf8) {
            if let p = port(html, after: "http://127.0.0.1:") { tcp(p) }
            if let p = port(html, after: "stun:127.0.0.1:") { udp(p) }
        }
        if mode == "nopdf" { exit(0) }
        _ = try? FileManager.default.copyItem(at: dir.appendingPathComponent("fixture.pdf"), to: URL(fileURLWithPath: out))
        exit(mode == "exit2" ? 2 : 0)
    }

    static func append(_ url: URL, _ s: String) {
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(s.utf8)); try? h.close() }
        else { try? Data(s.utf8).write(to: url) }
    }

    static func port(_ html: String, after prefix: String) -> UInt16? {
        guard let r = html.range(of: prefix) else { return nil }
        return UInt16(html[r.upperBound...].prefix(while: { $0.isNumber }))
    }

    static func address(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }

    static func tcp(_ port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = address(port)
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if ok == 0 { _ = "GET /fake HTTP/1.0\r\n\r\n".withCString { send(fd, $0, strlen($0), 0) }; var b = [UInt8](repeating: 0, count: 256); _ = recv(fd, &b, b.count, 0) }
        close(fd)
    }

    static func udp(_ port: UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var a = address(port)
        let payload: [UInt8] = Array("stun".utf8)
        _ = withUnsafePointer(to: &a) { sa in
            sa.withMemoryRebound(to: sockaddr.self, capacity: 1) { dst in
                payload.withUnsafeBytes { sendto(fd, $0.baseAddress, 4, 0, dst, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        close(fd)
    }
}

extension MacAppsHarness {
    func fakeDir(_ name: String) -> URL { group.appendingPathComponent(name, isDirectory: true) }

    func runFakeChrome() {
        run("chrome render") {
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let dir = fakeDir("fake")
            let c = try FakeChrome.make(in: dir)
            let page = group.appendingPathComponent("p.html")
            try Data("<p>hi</p>".utf8).write(to: page)
            let out = group.appendingPathComponent("o.pdf")
            if case .pdf(2, _) = ChromeHTMLPDF.render(c, input: page, output: out) {
                check("MC1", "a fresh valid PDF is a success, with its page count", RuntimeFS.kind(out.path) == .regular)
            } else { check("MC1", "a fresh valid PDF is a success", false) }
            check("MC2", "an existing output is never replaced", ChromeHTMLPDF.render(c, input: page, output: out) == .failed("the output already exists"))
            try FakeChrome.setMode(dir, "exit2")
            if case .pdf(2, _) = ChromeHTMLPDF.render(c, input: page, output: group.appendingPathComponent("o3.pdf")) {
                check("MC3", "a non-zero exit with a fresh valid PDF is accepted (Chrome for Testing's teardown watchdog)", true)
            } else { check("MC3", "a non-zero exit with a fresh valid PDF is accepted", false) }
            try FakeChrome.setMode(dir, "nopdf")
            let o4 = group.appendingPathComponent("o4.pdf")
            if case .failed = ChromeHTMLPDF.render(c, input: page, output: o4) {
                check("MC4", "exit 0 without a PDF is a failure, and nothing is left at the output", RuntimeFS.kind(o4.path) == .absent)
            } else { check("MC4", "exit 0 without a PDF is a failure", false) }
            let args = (try? String(contentsOf: dir.appendingPathComponent("last-args"), encoding: .utf8)) ?? ""
            check("MC5", "Chrome is executed directly with the mock keychain, a profile under the run folder and the network-off flags",
                  args.contains("--use-mock-keychain") && args.contains("--user-data-dir=") && args.contains("--host-resolver-rules=MAP * ~NOTFOUND"), args)
        }
        run("chrome replaced") {
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let dir = fakeDir("fake")
            let admitted = try FakeChrome.make(in: dir, version: "1.0.0.1")
            try FakeChrome.make(in: dir, version: "2.0.0.1")          // replaced in place after detection
            let page = group.appendingPathComponent("p.html")
            try Data("<p>hi</p>".utf8).write(to: page)
            let before = FakeChrome.runs(dir)
            let out = group.appendingPathComponent("x.pdf")
            let r = ChromeHTMLPDF.render(admitted, input: page, output: out)
            if case .changed = r {
                check("MC20", "an app replaced after detection is stopped before it runs: no PDF, no run",
                      RuntimeFS.kind(out.path) == .absent && FakeChrome.runs(dir) == before, "runs \(FakeChrome.runs(dir) - before)")
            } else { check("MC20", "an app replaced after detection is stopped before it runs", false, "\(r)") }
            let fresh = MacAppDetector.examine(.init(path: dir.appendingPathComponent("Google Chrome.app").path, source: "applications"),
                                               spec: MacAppsFixture.spec(.chrome))
            if case .valid(let c2) = fresh, case .pdf = ChromeHTMLPDF.render(c2, input: page, output: out) {
                check("MC21", "the freshly detected code runs normally (the check is the cdhash, not a blanket refusal)", c2.cdhash != admitted.cdhash)
            } else { check("MC21", "the freshly detected code runs normally", false, "\(fresh)") }
            let res = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("y.pdf"), paper: "a4",
                                           facts: HTMLPDFFacts(chrome: .admitted(admitted), webkitBuild: "1", webkitAdmitted: true))
            check("MC22", "through the request, a replaced Chrome is a render failure (app_changed), never a PDF credited to the admitted version",
                  !res.ok && res.cause == "app_changed" && res.pdf == nil, "\(res)")
        }
        run("chrome swapped while starting") {
            let dir = fakeDir("fake")
            let first = try FakeChrome.make(in: dir, version: "1.0.0.1", mode: "nopdf")
            var second: MacAppCandidate?
            var verdicts: [MacCodeCheck.Outcome] = []
            let run = group.appendingPathComponent("run", isDirectory: true)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            // The file on disk is replaced after exec, while the child is
            // still suspended: the running code is the first, the disk the second.
            let r = GroupProcess.run(first.executable, ["--version"], env: ["PATH": "/usr/bin:/bin"], cwd: run.path, deadline: 20, outputDir: run) { pid in
                second = try? FakeChrome.make(in: dir, version: "2.0.0.1", mode: "nopdf")
                verdicts.append(MacCodeCheck.validateRunning(pid: pid, requirement: first.requirement, cdhash: second?.cdhash ?? "none"))
                verdicts.append(MacCodeCheck.validateRunning(pid: pid, requirement: first.requirement, cdhash: first.cdhash))
                return "test stops it"
            }
            check("MC23", "the identity is the running code's, not the replaced file's: the new file's hash is refused for the old process",
                  second != nil && second?.cdhash != first.cdhash && verdicts.count == 2 && !verdicts[0].ok,
                  "\(verdicts.map { "\($0.ok) \($0.message)" }) end \(r.end)")
            check("MC24", "a file that no longer matches the running code is not accepted for it either (fail closed)",
                  verdicts.count == 2 && !verdicts[1].ok, "\(verdicts.map { "\($0.ok) \($0.message)" })")
        }
        run("chrome deadlines") {
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let dir = fakeDir("fake")
            let c = try FakeChrome.make(in: dir, mode: "hang")
            let page = group.appendingPathComponent("p.html")
            try Data("<p>hi</p>".utf8).write(to: page)
            let t0 = Date()
            let first = ChromeHTMLPDF.render(c, input: page, output: group.appendingPathComponent("a.pdf"), deadlines: (first: 2, normal: 30))
            let firstSecs = Date().timeIntervalSince(t0)
            check("MC6", "a first launch that hangs is stopped at the first-launch deadline and reported as needing a first open",
                  first == .needsFirstOpen && firstSecs < 9, "\(first) after \(firstSecs) s")
            let left = sleepersLeft(dir)
            check("MC7", "the hung run's whole process group is gone (its child too)", left == 0, "\(left) left")
            MacAppRecords.recordLaunch(c.executable, c.version)
            let later = ChromeHTMLPDF.render(c, input: page, output: group.appendingPathComponent("b.pdf"), deadlines: (first: 2, normal: 3))
            check("MC8", "after a successful launch the same hang is an ordinary timeout", later == .timedOut, "\(later)")
        }
    }

    /// `sleep 297` processes started by the fake in `dir` (none must survive).
    func sleepersLeft(_ dir: URL) -> Int {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,pgid=,command="]
        let pipe = Pipe(); p.standardOutput = pipe
        try? p.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").filter { $0.contains("/bin/sleep 297") }.count
    }

    func runChromeState() {
        run("chrome selftest") {
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil }
            let dir = fakeDir("fake")
            let c = try FakeChrome.make(in: dir)
            if case .passed(let r) = ChromeSelfTest.run(c, settle: 0.5) {
                check("MC10", "the honest stand-in passes: production silent, control reached TCP and UDP",
                      r.productionTcp == 0 && r.productionUdp == 0 && r.controlTcp > 0 && r.controlUdp > 0, "\(r)")
            } else { check("MC10", "the honest stand-in passes", false) }
            try FakeChrome.setMode(dir, "leak")
            let leak = ChromeSelfTest.run(c, settle: 0.5)
            if case .leaked = leak { check("MC11", "traffic despite the flags is a failure", true) } else { check("MC11", "traffic despite the flags is a failure", false, "\(leak)") }
            try FakeChrome.setMode(dir, "silent")
            let silent = ChromeSelfTest.run(c, settle: 0.5)
            if case .inconclusive = silent { check("MC12", "a control that never fires proves nothing: inconclusive, not a pass", true) } else {
                check("MC12", "a control that never fires is inconclusive", false, "\(silent)")
            }
            try FakeChrome.setMode(dir, "honest")
            try writeSeam(proven: [])
            let before = FakeChrome.runs(dir)
            check("MC14", "an unlisted version never runs Chrome at all (no self-test)",
                  HTMLPDFRender.chromeState(detected: c) == .notProven(version: c.version) && FakeChrome.runs(dir) == before)
            try writeSeam(proven: [HTMLPDFProven(engine: .chrome, version: c.version, isolationConfigId: ChromeHTMLPDF.isolationConfigId)])
            check("MC15", "a listed version runs the local self-test once and is admitted",
                  HTMLPDFRender.chromeState(detected: c) == .admitted(c) && FakeChrome.runs(dir) == before + 2
                  && MacAppRecords.passingSelfTest(version: c.version, executable: c.executable, cdhash: c.cdhash, configId: ChromeHTMLPDF.isolationConfigId) != nil)
            check("MC16", "the next render uses the cached pass (Chrome not run again)",
                  HTMLPDFRender.chromeState(detected: c) == .admitted(c) && FakeChrome.runs(dir) == before + 2)
            try FakeChrome.setMode(dir, "leak")
            var c2 = c; c2.version = "158.0.8127.109"
            try writeSeam(proven: [HTMLPDFProven(engine: .chrome, version: c2.version, isolationConfigId: ChromeHTMLPDF.isolationConfigId)])
            if case .selfTestFailed = HTMLPDFRender.chromeState(detected: c2) {
                check("MC17", "a version change invalidates the cache; a leaking self-test is not admitted", FakeChrome.runs(dir) == before + 3)
            } else { check("MC17", "a version change invalidates the cache; a leaking self-test is not admitted", false) }
            try FakeChrome.setMode(dir, "nopdf")
            if case .inconclusive = ChromeSelfTest.run(c, settle: 0.1) { check("MC13", "a run that does not print makes the self-test inconclusive", true) } else {
                check("MC13", "a run that does not print makes the self-test inconclusive", false)
            }
        }
    }
}
#endif
