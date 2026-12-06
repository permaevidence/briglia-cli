import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The selftests' stand-in for the pinned headless shell (development builds
/// only): this very binary, hard-linked as `<gen>/chs/chrome-headless-shell`
/// next to a mode file. `main` hands it here before anything else runs. Per
/// mode it writes a fixture PDF to `--print-to-pdf=` and reaches the loopback
/// canaries named in the page:
///   honest    – traffic only without the isolation flags (the real behaviour)
///   leak      – traffic with the isolation flags too
///   webrtc    – like honest, but with the flags still sends the STUN packet
///               unless the page carries the injected CSP (the probe's leak)
///   silent    – never any traffic (a control that cannot fire)
///   hang      – starts a child (`/bin/sleep 297`), then never ends
///   ignoreterm – as hang, but ignores SIGTERM
///   hangcontrol – honest with the isolation flags, hangs without them
///   nopdf     – exits 0 without writing a PDF
///   bigout    – writes 2 MiB to stdout and to stderr, then the PDF
///   nosandbox – Chromium's "No usable sandbox!" message, exit 133
///   missinglib – the dynamic linker's missing-library message, exit 127
/// In every mode `--blink-settings=…` makes it exit 0 without a PDF, as the
/// real binary does with `scriptEnabled=false` (report A §5).
enum FakeHeadlessShell {
    static let modeFile = "briglia-fake-chs-mode"

    static func fixtureDir(_ argv0: String) -> URL? {
        guard PackSeams.isDev, argv0.hasSuffix("/" + HeadlessShellPDF.member) else { return nil }
        let dir = URL(fileURLWithPath: argv0).deletingLastPathComponent()
        return RuntimeFS.kind(dir.appendingPathComponent(modeFile).path) == .regular ? dir : nil
    }

    /// `<gen>/chs/chrome-headless-shell` (a hard link to this binary, or a
    /// copy) with its mode file; returns the executable path.
    @discardableResult
    static func make(gen: URL, mode: String = "honest") throws -> String {
        let chs = gen.appendingPathComponent("chs", isDirectory: true)
        try FileManager.default.createDirectory(at: chs, withIntermediateDirectories: true)
        let exe = gen.appendingPathComponent(HeadlessShellPDF.member)
        if RuntimeFS.kind(exe.path) == .absent {
            let me = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
            if link(me.path, exe.path) != 0 { try FileManager.default.copyItem(at: me, to: exe) }
        }
        try setMode(chs, mode)
        return exe.path
    }

    static func setMode(_ chs: URL, _ mode: String) throws { try Data(mode.utf8).write(to: chs.appendingPathComponent(modeFile)) }

    static func runs(_ chs: URL) -> Int {
        (try? String(contentsOf: chs.appendingPathComponent("runs"), encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    static func lastArgs(_ chs: URL) -> String { (try? String(contentsOf: chs.appendingPathComponent("last-args"), encoding: .utf8)) ?? "" }

    static func run(_ dir: URL, _ args: [String]) -> Never {
        let mode = ((try? String(contentsOf: dir.appendingPathComponent(modeFile), encoding: .utf8)) ?? "honest")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        append(dir.appendingPathComponent("runs"), "x\n")
        try? Data("\(getpid())".utf8).write(to: dir.appendingPathComponent("pid"))
        try? Data(args.joined(separator: " ").utf8).write(to: dir.appendingPathComponent("last-args"))
        try? Data(ProcessInfo.processInfo.environment.keys.sorted().joined(separator: "\n").utf8).write(to: dir.appendingPathComponent("last-env"))
        if let fc = ProcessInfo.processInfo.environment["FONTCONFIG_FILE"] {
            try? Data(fc.utf8).write(to: dir.appendingPathComponent("last-fontconfig"))
            try? Data(contentsOf: URL(fileURLWithPath: fc)).write(to: dir.appendingPathComponent("last-fontconfig-text"))
        }
        var out = "", isolated = false, page = ""
        for a in args {
            if a.hasPrefix("--print-to-pdf=") { out = String(a.dropFirst("--print-to-pdf=".count)) }
            if a.hasPrefix("--proxy-server=") { isolated = true }
            if a.hasPrefix("file://") { page = URL(string: a)?.path ?? "" }
        }
        try? Data(page.utf8).write(to: dir.appendingPathComponent("last-page"))
        if let text = try? String(contentsOfFile: page, encoding: .utf8) {
            try? Data(text.utf8).write(to: dir.appendingPathComponent("last-page-text"))
        }
        if args.contains(where: { $0.hasPrefix("--blink-settings") }) { exit(0) }
        if mode == "hangcontrol", !isolated { while true { sleep(60) } }     // hangs in the self-test's control run only
        switch mode {
        case "hang", "ignoreterm":
            if mode == "ignoreterm" { signal(SIGTERM, SIG_IGN) }
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("297"), nil]
            _ = posix_spawn(&pid, "/bin/sleep", nil, nil, argv, nil)
            while true { sleep(60) }
        case "waitchild":
            // Like Chrome's browser process: on TERM the leader waits for its
            // child before exiting. Only a TERM sent to the whole group lets
            // it finish within the grace period (planted bug H19).
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("297"), nil]
            _ = posix_spawn(&pid, "/bin/sleep", nil, nil, argv, nil)     // spawned before TERM is blocked
            var set = sigset_t(); sigemptyset(&set); sigaddset(&set, SIGTERM)
            pthread_sigmask(SIG_BLOCK, &set, nil)
            var got: Int32 = 0
            sigwait(&set, &got)
            var st: Int32 = 0
            while waitpid(pid, &st, 0) < 0 && errno == EINTR {}
            exit(0)
        case "nosandbox":
            FileHandle.standardError.write(Data("[1206/0:FATAL:zygote_host_impl_linux.cc(144)] No usable sandbox! If you are running on Ubuntu 23.10+ …\n".utf8))
            exit(133)
        case "missinglib":
            FileHandle.standardError.write(Data("chrome-headless-shell: error while loading shared libraries: libnss3.so: cannot open shared object file: No such file or directory\n".utf8))
            exit(127)
        case "bigout":
            let chunk = Data(repeating: 0x41, count: 1 << 21)
            FileHandle.standardOutput.write(chunk)
            FileHandle.standardError.write(chunk)
        default: break
        }
        let html = (try? String(contentsOfFile: page, encoding: .utf8)) ?? ""
        let csp = html.contains("script-src 'none'")
        if ((mode == "honest" || mode == "hangcontrol") && !isolated) || mode == "leak" || mode == "webrtc" && (!isolated || !csp) {
            if let p = port(html, after: "http://127.0.0.1:") { tcp(p) }
            if let p = port(html, after: "stun:127.0.0.1:") { udp(p) }
        }
        if mode == "nopdf" { exit(0) }
        try? minimalPDF(pages: 2).write(to: URL(fileURLWithPath: out))
        exit(0)
    }

    /// A small valid PDF (CGPDFDocument and the Linux structural check both
    /// accept it).
    static func minimalPDF(pages: Int) -> Data {
        var objs: [String] = []
        objs.append("<< /Type /Catalog /Pages 2 0 R >>")
        let kids = (0..<pages).map { "\(3 + $0) 0 R" }.joined(separator: " ")
        objs.append("<< /Type /Pages /Kids [\(kids)] /Count \(pages) >>")
        for _ in 0..<pages { objs.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] >>") }
        var body = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (i, o) in objs.enumerated() {
            offsets.append(body.utf8.count)
            body += "\(i + 1) 0 obj\n\(o)\nendobj\n"
        }
        let xref = body.utf8.count
        body += "xref\n0 \(objs.count + 1)\n0000000000 65535 f \n"
        for off in offsets { body += String(format: "%010d 00000 n \n", off) }
        body += "trailer\n<< /Size \(objs.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(body.utf8)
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
        #if os(macOS)
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }

    static func tcp(_ port: UInt16) {
        let fd = socket(AF_INET, LoopbackCanary.stream, 0)
        var a = address(port)
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if ok == 0 { _ = "GET /fake HTTP/1.0\r\n\r\n".withCString { send(fd, $0, strlen($0), LoopbackCanary.sendFlags) }; var b = [UInt8](repeating: 0, count: 256); _ = recv(fd, &b, b.count, 0) }
        close(fd)
    }

    static func udp(_ port: UInt16) {
        let fd = socket(AF_INET, LoopbackCanary.datagram, 0)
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
