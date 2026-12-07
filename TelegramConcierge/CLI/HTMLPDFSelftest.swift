import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if os(macOS)
import PDFKit
#endif

/// Hidden test of the pinned HTML→PDF engine (toolchain plan v7.8 §31): the
/// print copy (encoding, injection, refusals), the engine's arguments and
/// process handling with a stand-in binary, the isolation self-test, the
/// engine order, the Linux libraries/AppArmor pieces and the PDF checks.
/// `--e2e` also prints with the real installed pack (the gate installs it in
/// the child's private store first). Re-execs under a private process name
/// with private XDG folders (and, without `--e2e`, a scratch home).
struct HTMLPDFSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__htmlpdf-selftest",
        abstract: "Internal: verify the pinned HTML→PDF engine.",
        shouldDisplay: false
    )

    @Flag(name: .long, help: .hidden) var child = false
    @Option(name: .long, help: .hidden) var only: String?
    @Flag(name: .long, help: .hidden) var e2e = false
    @Flag(name: .customLong("release-config"), help: .hidden) var releaseConfig = false
    /// `<root> <uid>`: print the AppArmor profile Briglia would install (the
    /// gate loads it on an Ubuntu 24.04 server to prove the attachment).
    @Option(name: .customLong("print-apparmor-profile"), parsing: .upToNextOption, help: .hidden) var printProfile: [String] = []
    @Option(name: .customLong("e2e-store"), help: .hidden) var e2eStore: String?

    static let linkName = "briglia-mw-htmlpdf-selftest"

    func run() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        if releaseConfig { try Self.releaseConfigCheck(); return }
        if printProfile.count == 2, let uid = UInt32(printProfile[1]) {
            switch LinuxChromiumSystem.profileText(root: printProfile[0], uid: uid) {
            case .success(let t): print(t, terminator: ""); return
            case .failure(let p): print("✖ \(p)"); throw ExitCode(1)
            }
        }
        guard adaCLIVersion.hasSuffix("-dev") else { print("✖ development build required"); throw ExitCode(1) }
        guard child else { try Self.reexecIsolated(only: only, e2e: e2e, store: e2eStore); return }
        SelftestChild.watchParent()
        let h = HTMLPDFHarness(only: only)
        if e2e { h.runE2E() } else { h.runAll() }
        if h.failures > 0 {
            print("\n\(h.failures) of \(h.total) HTML→PDF check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(h.total) HTML→PDF checks passed")
    }

    /// §11.2: in a shipped build the stand-in engine is never recognised
    /// (the library seam is in PacksSelftest.seamKeys).
    static func releaseConfigCheck() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("htmlpdf-rc-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let chs = dir.appendingPathComponent("chs")
        try FileManager.default.createDirectory(at: chs, withIntermediateDirectories: true)
        try Data("honest".utf8).write(to: chs.appendingPathComponent(FakeHeadlessShell.modeFile))
        let argv0 = dir.appendingPathComponent(HeadlessShellPDF.member).path
        let recognised = FakeHeadlessShell.fixtureDir(argv0) != nil
        if PackSeams.isDev {
            print(recognised ? "✔ release configuration: the stand-in engine is development-only (this build is -dev)"
                             : "✖ release configuration: the stand-in is not recognised even in a -dev build")
            if !recognised { throw ExitCode(1) }
            return
        }
        if recognised { print("✖ release configuration: the stand-in engine is recognised in a release build"); throw ExitCode(1) }
        print("✔ release configuration: the stand-in engine is inert")
    }

    /// The child gets a private process name and private XDG folders. The
    /// unit run also gets a scratch home; `--e2e` keeps the real home (the
    /// macOS side-effect checks look at the real ~/Library) and uses the
    /// store given by `--e2e-store` (an isolated store the gate filled).
    static func reexecIsolated(only: String?, e2e: Bool, store: String?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("briglia-htmlpdf-selftest-" + UUID().uuidString)
        for sub in ["home", "home/.config", "home/.local/share", "tmp", "work"] {
            try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        defer { PacksFixture.forceRemove(root) }
        let home = root.appendingPathComponent("home").path
        var env = ProcessInfo.processInfo.environment
        if !e2e {
            env["HOME"] = home
            env["CFFIXED_USER_HOME"] = home
        }
        env["XDG_CONFIG_HOME"] = home + "/.config"
        env["XDG_DATA_HOME"] = store ?? (home + "/.local/share")
        env["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        for k in env.keys where k.hasPrefix("BRIGLIA_") || k.hasPrefix("ADA_") || k.hasPrefix("SM_") || k.hasPrefix("PLAYWRIGHT_") {
            env.removeValue(forKey: k)
        }
        // HP123 reads the committed isolation file from the checkout.
        env["BRIGLIA_REPO_ROOT"] = ProcessInfo.processInfo.environment["BRIGLIA_REPO_ROOT"] ?? fm.currentDirectoryPath
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        let linked = root.appendingPathComponent(linkName)
        if link(source.path, linked.path) != 0 { try fm.copyItem(at: source, to: linked) }
        SelftestBundle.linkBeside(linked, source: source)
        var args = ["__htmlpdf-selftest", "--child"]
        if let only { args += ["--only", only] }
        if e2e { args.append("--e2e") }
        let status = SelftestChild.run(linked.path, args, env: env)
        TestPrefsDomains.purge(linkName)
        TestPrefsDomains.finalSweep(settle: 5)
        if status != 0 { throw ExitCode(status) }
    }
}

final class HTMLPDFHarness {
    var failures = 0
    var total = 0
    let only: String?
    let base: URL
    var group: URL

    init(only: String?) {
        self.only = only
        base = FileManager.default.temporaryDirectory.appendingPathComponent("htmlpdf-" + UUID().uuidString)
        group = base
    }

    func check(_ id: String, _ text: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        total += 1
        if ok { print("✔ \(id) \(text)") } else {
            failures += 1
            let d = detail()
            print("✖ \(id) \(text)\(d.isEmpty ? "" : " — \(d)")")
        }
    }

    func run(_ name: String, _ body: () throws -> Void) {
        if let only, !name.lowercased().contains(only.lowercased()) { return }
        print("\n— \(name)")
        group = base.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-"))
        do {
            try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
            PackStorePaths.rootOverride = group.appendingPathComponent("briglia-packs")
            defer { PackStorePaths.rootOverride = nil; OwnerSocket.transportForTesting = nil }
            try body()
        } catch {
            total += 1; failures += 1
            print("✖ SETUP-\(name) \(error)")
        }
    }

    /// The repository file next to the binary's sources (selftests run from
    /// the checkout; `BRIGLIA_REPO_ROOT` overrides).
    static func committedSpec() -> [String: Any]? {
        let root = ProcessInfo.processInfo.environment["BRIGLIA_REPO_ROOT"] ?? FileManager.default.currentDirectoryPath
        guard let d = FileManager.default.contents(atPath: root + "/packs/isolation/chrome-headless-shell.json"),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o
    }

    static func canonical(_ o: Any?) -> String {
        guard let o, let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return "nil" }
        return String(decoding: d, as: UTF8.self)
    }

    static func committedSpecMatches() -> Bool {
        guard let c = committedSpec() else { return false }
        let want = HTMLPDFMatrixCommand.specObject()
        func sorted(_ spec: Any?) -> Any? {
            guard var s = spec as? [String: Any] else { return spec }
            for k in ["required", "udp"] { s[k] = (s[k] as? [String])?.sorted() }
            return s
        }
        return canonical(c["configIds"]) == canonical(want["configIds"]) && canonical(sorted(c["cases"])) == canonical(sorted(want["cases"]))
    }

    static func committedSpecDetail() -> String {
        "committed \(canonical(committedSpec().map { ["configIds": $0["configIds"] as Any, "cases": $0["cases"] as Any] })) code \(canonical(HTMLPDFMatrixCommand.specObject()))"
    }

    func runAll() {
        defer { PacksFixture.forceRemove(base) }
        runCopy()
        runCopyFiles()
        runArgs()
        runFakeEngine()
        runCancelProcess()
        runSelfTest()
        runDecision()
        runRender()
        runPackFacts()
        runLinuxPure()
        runStructural()
        runStatus()
    }

    // MARK: Print copy (§31.3 item 2)

    func prep(_ s: String, paper: String = "a4", css: String? = nil) -> Result<Data, HTMLPrintCopy.Refusal> {
        HTMLPrintCopy.prepare(Data(s.utf8), paper: paper, fontFaceCSS: css)
    }
    func text(_ r: Result<Data, HTMLPrintCopy.Refusal>) -> String {
        if case .success(let d) = r { return String(decoding: d.dropFirst(3), as: UTF8.self) }
        return "REFUSED"
    }
    var meta: String { "<meta http-equiv=\"Content-Security-Policy\" content=\"\(HTMLPrintCopy.csp)\">" }

    func runCopy() {
        run("print copy") {
            let r = prep("<!doctype html><html><head><title>t</title></head><body>x</body></html>")
            if case .success(let d) = r {
                check("HP1", "the copy starts with a UTF-8 BOM and the CSP comes right after the doctype",
                      Array(d.prefix(3)) == HTMLPrintCopy.utf8BOM && text(r).hasPrefix("<!doctype html>" + meta), text(r))
            } else { check("HP1", "a plain page is accepted", false) }
            check("HP2", "an input BOM is dropped (one BOM in the copy), no doctype: the block goes first",
                  text(prep("\u{FEFF}<p>x</p>")).hasPrefix(meta) && !text(prep("\u{FEFF}<p>x</p>")).contains("\u{FEFF}"))
            check("HP3", "leading whitespace and a comment before the doctype are skipped; DOCTYPE in any case",
                  text(prep("  \n<!-- c --><!DOCTYPE HTML>\n<html>")).hasPrefix("  \n<!-- c --><!DOCTYPE HTML>" + meta))
            check("HP4", "the tokenizer's short comment endings: `<!-->` and `<!--->` end the comment at once",
                  text(prep("<!--><script>evil()</script>-->")).hasPrefix("<!-->" + meta)
                  && text(prep("<!---><script>evil()</script>-->")).hasPrefix("<!--->" + meta), text(prep("<!--><script>evil()</script>-->")))
            check("HP5", "`--!>` ends a comment; a dash run inside a comment does not",
                  text(prep("<!-- a --!><p>x")).hasPrefix("<!-- a --!>" + meta) && text(prep("<!-- a -- b ---><p>")).hasPrefix("<!-- a -- b --->" + meta))
            check("HP6", "bogus comments (`<?xml …>`, `<!x>`) end at the first `>`",
                  text(prep("<?xml version=\"1.0\"?><!x><html>")).hasPrefix("<?xml version=\"1.0\"?><!x>" + meta))
            check("HP7", "an unterminated comment: the block goes before it",
                  text(prep("<!-- never ends <script>x</script>")).hasPrefix(meta))
            let letter = text(prep("<!doctype html><style>@page{size:A5}</style>", paper: "letter"))
            check("HP8", "the paper default comes before the page's own @page (which wins later in the cascade)",
                  letter.contains("@page { size: Letter }") && letter.range(of: "@page { size: Letter }")!.lowerBound < letter.range(of: "@page{size:A5}")!.lowerBound)
            check("HP9", "font-face rules are added only when given (macOS)", text(prep("<p>", css: "@font-face{x}")).contains("<style>@font-face{x}</style>")
                  && !text(prep("<p>")).contains("@font-face"))
            func refused(_ s: String) -> HTMLPrintCopy.Refusal? { if case .failure(let r) = prep(s) { return r }; return nil }
            check("HP10", "invalid UTF-8, a NUL byte and UTF-16/32 marks are refused (encoding)",
                  HTMLPrintCopy.prepare(Data([0x3C, 0x70, 0x3E, 0xC3, 0x28]), paper: "a4", fontFaceCSS: nil) == .failure(.encoding)
                  && refused("<p>\u{0}</p>") == .encoding
                  && HTMLPrintCopy.prepare(Data([0xFF, 0xFE, 0x3C, 0x00]), paper: "a4", fontFaceCSS: nil) == .failure(.encoding)
                  && HTMLPrintCopy.prepare(Data([0x00, 0x00, 0xFE, 0xFF]), paper: "a4", fontFaceCSS: nil) == .failure(.encoding))
            check("HP11", "the review's ISO-2022-JP page and any other declared encoding are refused; UTF-8 labels pass",
                  refused("<!--\u{1B}$B-->X\u{1B}(B--><meta charset=\"iso-2022-jp\"><script>x</script>") == .encoding
                  && refused("<meta charset=windows-1252>") == .encoding
                  && refused("<meta http-equiv=\"Content-Type\" content=\"text/html; charset=Shift_JIS\">") == .encoding
                  && refused("<meta charset=\"UTF-8\"><meta http-equiv=content-type content='text/html; charset=utf8'>") == nil)
            check("HP12", "meta refresh in every attribute form is refused",
                  refused("<meta http-equiv=refresh content=0>") == .metaRefresh
                  && refused("<META HTTP-EQUIV=\"Refresh\" CONTENT=\"0;url=x\">") == .metaRefresh
                  && refused("<meta http-equiv = 'refresh' content=1>") == .metaRefresh
                  && refused("<meta/http-equiv=refresh>") == .metaRefresh
                  && refused("<meta\nhttp-equiv=\"\trefresh \">") == .metaRefresh)
            check("HP13", "an encoded value, set-cookie and unknown pragmas are refused (fail closed)",
                  refused("<meta http-equiv=\"&#114;efresh\" content=0>") == .metaRefresh
                  && refused("<meta http-equiv=set-cookie content=a=b>") == .metaRefresh
                  && refused("<meta http-equiv=x-dns-prefetch-control content=on>") == .metaRefresh)
            check("HP14", "attributes are tokenized: a value that mentions http-equiv does not hide the real one; the first attribute wins",
                  refused("<meta content=\"http-equiv='content-type'\" http-equiv=refresh>") == .metaRefresh
                  && refused("<meta http-equiv=content-type http-equiv=refresh content='text/html; charset=utf-8'>") == nil
                  && refused("<meta http-equiv=refresh http-equiv=content-type>") == .metaRefresh)
            check("HP15", "a <meta refresh> inside a comment or script is refused too (false refusal accepted)",
                  refused("<!-- <meta http-equiv=refresh content=0> --><p>") == .metaRefresh
                  && refused("<script>document.write('<meta http-equiv=refresh content=0>')</script>") == .metaRefresh)
            check("HP16", "harmless pragmas and other meta tags pass",
                  refused("<meta name=viewport content=width=device-width><meta http-equiv=X-UA-Compatible content=IE=edge><meta http-equiv=content-language content=it><meta http-equiv=default-style content=x><meta http-equiv=content-security-policy content=\"img-src 'self'\"><metadata>") == nil)
            check("HP17", "a false <meta candidate cannot hide a real one inside its quoted value (comment, script and style text)",
                  refused("<!-- <meta x=\" -->\n<meta http-equiv=refresh content='0;url=next.html'>\n\">") == .metaRefresh
                  && refused("<script>var s='<meta x=\"';</script><meta http-equiv=refresh content=0><script>'\"'</script>") == .metaRefresh
                  && refused("<style>/* <meta x=' */</style><meta http-equiv=refresh content=0><style>/* ' */</style>") == .metaRefresh)
            check("HP18", "the content check is the same function the request runs before choosing an engine",
                  HTMLPrintCopy.check(Data("<meta http-equiv=refresh content=0>".utf8)) == .metaRefresh
                  && HTMLPrintCopy.check(Data([0xC3, 0x28])) == .encoding && HTMLPrintCopy.check(Data("<p>ok</p>".utf8)) == nil)
            let flood = "<!-- " + String(repeating: "<meta a ", count: 100_000) + "--><p>hello</p>"
            let t0 = Date()
            // Bounded from outside (round-3 note): a quadratic scan must fail
            // this check, not run into the planted-bug supervisor's timeout.
            let fr = boundedPure(10) { refused(flood) } ?? nil
            let many = String(repeating: "<meta name=x content=y>", count: 20_000) + "<p>ok</p>"
            let small = Array("<!-- <meta a <meta b <meta c x='y'> -->".utf8)
            let tight = HTMLPrintCopy.metaTags(small, budget: 12)
            let roomy = HTMLPrintCopy.metaTags(small, budget: 1 << 20)
            check("HP19b", "the budget is shared and fail-closed: a small budget is exhausted deterministically, a large one is not",
                  tight.exhausted && !tight.cancelled && !roomy.exhausted && roomy.tags.count == 3, "\(tight.exhausted) \(roomy.tags.count)")
            check("HP19", "overlapping unterminated <meta candidates are refused within the parse budget (no quadratic scan); many ordinary tags pass",
                  fr == .metaTooComplex && Date().timeIntervalSince(t0) < 3 && refused(many) == nil, "\(String(describing: fr)) \(Date().timeIntervalSince(t0)) s")
        }
    }

    func runCopyFiles() {
        run("print copy files") {
            let input = group.appendingPathComponent("report.html")
            try Data("<p>x</p>".utf8).write(to: input)
            let copy = try HTMLPrintCopy.create(next: input, bytes: Data("x".utf8))
            var st = stat()
            _ = lstat(copy.path, &st)
            check("HP20", "the copy is a hidden 0600 file next to the input, named with this process",
                  copy.deletingLastPathComponent().path == group.path && copy.lastPathComponent.hasPrefix(".briglia-print-\(getpid())-")
                  && (st.st_mode & 0o777) == 0o600 && copy.pathExtension == "html", copy.lastPathComponent)
            let dead = group.appendingPathComponent(".briglia-print-999999-1-\(UUID().uuidString).html")
            let reused = group.appendingPathComponent(".briglia-print-\(getpid())-1-\(UUID().uuidString).html")
            let other = group.appendingPathComponent(".briglia-printed.html")
            for u in [dead, reused, other] { try Data("x".utf8).write(to: u) }
            HTMLPrintCopy.sweepStale(in: group)
            check("HP21", "the sweep removes copies of dead or reused processes and keeps a live one and other files",
                  RuntimeFS.kind(dead.path) == .absent && RuntimeFS.kind(reused.path) == .absent
                  && RuntimeFS.kind(copy.path) == .regular && RuntimeFS.kind(other.path) == .regular)
            let ro = group.appendingPathComponent("ro", isDirectory: true)
            try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
            let inRO = ro.appendingPathComponent("p.html")
            try Data("<p>x</p>".utf8).write(to: inRO)
            chmod(ro.path, 0o500)
            defer { chmod(ro.path, 0o700) }
            let exe = try FakeHeadlessShell.make(gen: group.appendingPathComponent("gen"))
            let r = HeadlessShellPDF.printPage(executable: exe, input: inRO, output: group.appendingPathComponent("o.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil)
            if case .folderNotWritable = r { check("HP22", "an input folder where the copy cannot be created is refused (no fallback)", true) }
            else { check("HP22", "an unwritable input folder is refused", false, "\(r)") }
        }
    }

    // MARK: Arguments and environment (§31.3 items 3, 4, 8)

    func runArgs() {
        run("engine arguments") {
            let a = HeadlessShellPDF.arguments(input: URL(fileURLWithPath: "/in.html"), output: URL(fileURLWithPath: "/o.pdf"), profile: URL(fileURLWithPath: "/p"))
            #if os(macOS)
            let mock = a.contains("--use-mock-keychain")
            #else
            let mock = !a.contains("--use-mock-keychain")
            #endif
            check("HP30", "headless, a throw-away profile, no header/footer, --use-mock-keychain on macOS only; never --no-sandbox or --blink-settings",
                  a.contains("--headless") && a.contains("--user-data-dir=/p") && a.contains("--no-pdf-header-footer") && mock
                  && !a.contains { $0.contains("no-sandbox") || $0.hasPrefix("--blink-settings") } && a.last == "file:///in.html", "\(a)")
            let ctl = HeadlessShellPDF.arguments(input: URL(fileURLWithPath: "/i"), output: URL(fileURLWithPath: "/o"), profile: URL(fileURLWithPath: "/p"), isolated: false)
            check("HP31", "every network-off flag is in production and none in the control",
                  HeadlessShellPDF.isolationFlags.allSatisfy(a.contains) && !HeadlessShellPDF.isolationFlags.contains(where: ctl.contains)
                  && a.contains("--webrtc-ip-handling-policy=disable_non_proxied_udp") && a.contains("--host-resolver-rules=MAP * ~NOTFOUND"))
            var fewer = HeadlessShellPDF.isolationFlags; fewer.removeLast()
            check("HP32", "the isolationConfigId is stable, 64 hex, and changes with any flag or the CSP",
                  HeadlessShellPDF.isolationConfigId.count == 64
                  && HeadlessShellPDF.isolationConfigId == HeadlessShellPDF.configId(base: HeadlessShellPDF.baseFlags, isolation: HeadlessShellPDF.isolationFlags)
                  && HeadlessShellPDF.isolationConfigId != HeadlessShellPDF.configId(base: HeadlessShellPDF.baseFlags, isolation: fewer)
                  && HeadlessShellPDF.isolationConfigId != HeadlessShellPDF.configId(base: HeadlessShellPDF.baseFlags, isolation: HeadlessShellPDF.isolationFlags, csp: "script-src 'self'"))
            // Plan v7.11 §34.3 (C3): the per-platform flag builder is what
            // production uses, and the committed isolation file equals the code.
            check("HP122", "the base flags are a pure function of the platform; production uses this platform's",
                  HeadlessShellPDF.baseFlags == HeadlessShellPDF.baseFlags(for: HeadlessShellPDF.currentPlatform)
                  && HeadlessShellPDF.baseFlags(for: .macosArm64).contains("--use-mock-keychain")
                  && !HeadlessShellPDF.baseFlags(for: .linuxX64).contains("--use-mock-keychain")
                  && HeadlessShellPDF.isolationConfigId == HeadlessShellPDF.configId(for: HeadlessShellPDF.currentPlatform)
                  && Set(PackPlatform.allCases.map { HeadlessShellPDF.configId(for: $0) }).count == 2)
            check("HP123", "the committed packs/isolation/chrome-headless-shell.json carries the code's configIds and case list",
                  Self.committedSpecMatches(), Self.committedSpecDetail())
            let d32 = String(repeating: "a", count: 64)
            check("HP124", "the matrix refuses a lease that is not the exact current pin (an acceptsPrevious fallback)",
                  HTMLPDFMatrix.leaseIsCurrentPin(generation: "/s/chrome-headless-shell/158.0.1.2-\(d32.prefix(32))-g3", version: "158.0.1.2", digest: d32)
                  && !HTMLPDFMatrix.leaseIsCurrentPin(generation: "/s/chrome-headless-shell/157.0.1.2-\(d32.prefix(32))-g1", version: "158.0.1.2", digest: d32)
                  && !HTMLPDFMatrix.leaseIsCurrentPin(generation: "/s/chrome-headless-shell/158.0.1.2-\(String(repeating: "b", count: 32))-g1", version: "158.0.1.2", digest: d32))
            let rn = HTMLPDFMatrix.runner()
            #if os(Linux)
            let kernel = rn["usernsRestriction"] != nil && ["present", "absent"].contains(rn["apparmorProfile"] ?? "")
            #else
            let kernel = rn["usernsRestriction"] == nil && rn["apparmorProfile"] == nil
            #endif
            check("HP125", "a matrix record states the kernel's user-namespace setting and the AppArmor profile (Linux), which C3 reads",
                  kernel && rn["os"] != nil && rn["briglia"] != nil, "\(rn)")
            setenv("BRIGLIA_SECRET_X", "1", 1); setenv("HTTPS_PROXY", "http://p:1", 1)
            defer { unsetenv("BRIGLIA_SECRET_X"); unsetenv("HTTPS_PROXY") }
            let env = HeadlessShellPDF.environment(run: URL(fileURLWithPath: "/r"), fontsConf: "/f/fonts.conf")
            #if os(Linux)
            let fc = env["FONTCONFIG_FILE"] == "/f/fonts.conf"
            #else
            let fc = env["FONTCONFIG_FILE"] == nil
            #endif
            let packText = PackPinTable.compiled.pin("fonts")?.platform(.linuxX64)?.generated.first { $0.path == "fonts.conf" }?.text ?? ""
            let absText = PackFontsConfig.absoluteText(packText: packText, fontsDir: "/s/fonts/4.1-g1")
            let fdir = group.appendingPathComponent("fontsgen", isDirectory: true)
            try FileManager.default.createDirectory(at: fdir, withIntermediateDirectories: true)
            try Data(packText.utf8).write(to: fdir.appendingPathComponent("fonts.conf"))
            let written = PackFontsConfig.write(packConf: fdir.appendingPathComponent("fonts.conf").path, into: group.appendingPathComponent("runfc"))
            let writtenText = (try? String(contentsOfFile: written, encoding: .utf8)) ?? ""
            check("HP34", "the Chromium consumers get the fonts pack's fonts.conf with its folder absolute (fontconfig 2.13.1 reads the relative <dir> against the current folder)",
                  !packText.isEmpty && absText?.contains("<dir>/s/fonts/4.1-g1</dir>") == true && absText?.contains("prefix=\"relative\"") == false
                  && absText?.replacingOccurrences(of: "<dir>/s/fonts/4.1-g1</dir>", with: PackFontsConfig.relativeDir) == packText
                  && written.hasSuffix("runfc/fonts.conf") && writtenText.contains("<dir>\(fdir.path)</dir>")
                  && PackFontsConfig.absoluteText(packText: "<fontconfig/>", fontsDir: "/x") == nil, written)
            var fst = stat()
            let statOK = lstat(written, &fst) == 0
            let twice = packText + PackFontsConfig.relativeDir
            let odd = PackFontsConfig.absoluteText(packText: packText, fontsDir: "/s/a&b<c>\"d'e")
            check("HP34b", "the copy is 0600; two relative folders are refused; XML-special characters in the folder are escaped",
                  statOK && (fst.st_mode & 0o777) == 0o600 && PackFontsConfig.absoluteText(packText: twice, fontsDir: "/x") == nil
                  && odd?.contains("<dir>/s/a&amp;b&lt;c&gt;&quot;d&apos;e</dir>") == true, "\(String(fst.st_mode & 0o777, radix: 8))")
            check("HP33", "the child's environment is built, not inherited: no BRIGLIA_*, no proxy variables; FONTCONFIG_FILE on Linux",
                  env["BRIGLIA_SECRET_X"] == nil && env["HTTPS_PROXY"] == nil && env["TMPDIR"] == "/r/" && env["PATH"] == "/usr/bin:/bin" && fc, "\(env)")
        }
    }

    // MARK: The engine with the stand-in (§31.3 items 1, 5)

    func runFakeEngine() {
        run("engine process") {
            let gen = group.appendingPathComponent("gen")
            let exe = try FakeHeadlessShell.make(gen: gen)
            let chs = gen.appendingPathComponent("chs")
            let input = group.appendingPathComponent("page.html")
            try Data("<!doctype html><p>hello</p>".utf8).write(to: input)
            func out(_ n: String) -> URL { group.appendingPathComponent(n) }
            func copies() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: group.path))?.filter { $0.hasPrefix(".briglia-print-") } ?? ["?"] }
            let r1 = HeadlessShellPDF.printPage(executable: exe, input: input, output: out("a.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil)
            if case .done(.pdf(2, _)) = r1 { check("HP40", "a fresh valid PDF is a success with its page count", RuntimeFS.kind(out("a.pdf").path) == .regular) }
            else { check("HP40", "a fresh valid PDF is a success", false, "\(r1)") }
            let printed = (try? String(contentsOf: chs.appendingPathComponent("last-page-text"), encoding: .utf8)) ?? ""
            check("HP41", "the engine printed the print copy (CSP inside), not the input, and the copy is gone afterwards",
                  printed.contains("script-src 'none'") && !FakeHeadlessShell.lastArgs(chs).contains("/page.html") && copies().isEmpty, "\(copies())")
            check("HP42", "an existing output is never replaced", HeadlessShellPDF.render(executable: exe, page: input, output: out("a.pdf"), fontsConf: nil) == .failed("the output already exists"))
            try FakeHeadlessShell.setMode(chs, "nopdf")
            if case .done(.failed) = HeadlessShellPDF.printPage(executable: exe, input: input, output: out("b.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil) {
                check("HP43", "exit 0 without a PDF is a failure, nothing at the output, the copy removed", RuntimeFS.kind(out("b.pdf").path) == .absent && copies().isEmpty)
            } else { check("HP43", "exit 0 without a PDF is a failure", false) }
            try FakeHeadlessShell.setMode(chs, "bigout")
            let t0 = Date()
            let big = HeadlessShellPDF.printPage(executable: exe, input: input, output: out("c.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil)
            if case .done(.pdf) = big { check("HP44", "2 MiB on stdout and stderr cannot stall the engine (files, not pipes)", Date().timeIntervalSince(t0) < 20) }
            else { check("HP44", "a chatty engine completes", false, "\(big)") }
            for (mode, id) in [("hang", "HP45"), ("ignoreterm", "HP46")] {
                try FakeHeadlessShell.setMode(chs, mode)
                let start = Date()
                // Bounded from outside: a broken stop path must fail this
                // check, not hang the suite (round-1 review, H20).
                let hung = bounded(25, chs: chs) {
                    HeadlessShellPDF.printPage(executable: exe, input: input, output: out("\(mode).pdf"), paper: "a4", fontsDir: nil, fontsConf: nil, deadline: 2)
                }
                Thread.sleep(forTimeInterval: 0.5)
                let left = sleepers()
                let gone = engineGone(chs)
                check(id, "\(mode): stopped at the deadline (timeout), the whole group gone (leader and child), the copy removed",
                      hung == .done(.timedOut) && left == 0 && gone && copies().isEmpty && Date().timeIntervalSince(start) < 15, "\(String(describing: hung)) left \(left) engine gone \(gone)")
                killEngine(chs)
            }
            // The deadline TERM goes to the whole group (planted bug H19): a
            // leader that waits for its child on TERM ends within the grace
            // period only if the child got the TERM too; otherwise it takes
            // the 5-second KILL path.
            try FakeHeadlessShell.setMode(chs, "waitchild")
            let w0 = Date()
            let waited = bounded(25, chs: chs) {
                HeadlessShellPDF.printPage(executable: exe, input: input, output: out("waitchild.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil, deadline: 2)
            }
            let wElapsed = Date().timeIntervalSince(w0)
            Thread.sleep(forTimeInterval: 0.5)
            check("HP45b", "the deadline TERM reaches the whole group: a leader that waits for its child on TERM ends within the grace period, not by the KILL fallback",
                  waited == .done(.timedOut) && wElapsed < 4.5 && sleepers() == 0 && engineGone(chs), "\(String(describing: waited)) \(String(format: "%.1f", wElapsed)) s")
            killEngine(chs)
            // Cancellation (round-1 review, P2): the command's signal source
            // sets the flag; the group is stopped and reaped, files removed.
            try FakeHeadlessShell.setMode(chs, "hang")
            let started = DispatchSemaphore(value: 0)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { GroupProcess.cancelRequested = true; started.signal() }
            let t1 = Date()
            let cancelled = bounded(25, chs: chs) {
                HeadlessShellPDF.printPage(executable: exe, input: input, output: out("cancel.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil, deadline: 60)
            }
            started.wait()
            GroupProcess.cancelRequested = false
            Thread.sleep(forTimeInterval: 0.5)
            let leftC = sleepers()
            check("HP52", "a cancelled render stops and reaps the engine's whole group, removes the print copy and reports cancelled",
                  cancelled == .done(.cancelled) && leftC == 0 && copies().isEmpty && Date().timeIntervalSince(t1) < 15, "\(String(describing: cancelled)) left \(leftC)")
            if leftC > 0 { killSleepers() }
            check("HP52b", "the hung stand-in's own group is gone after the cancelled render", engineGone(chs))
            killEngine(chs)
            // Cancellation during first-use admission (round-2 review, P2):
            // never a failed self-test (which would fall back), never cached.
            for (mode, id) in [("hang", "HP54"), ("hangcontrol", "HP54b")] {
                try FakeHeadlessShell.setMode(chs, mode)
                let e = HTMLPDFEngine(executable: exe, version: "v", generation: gen.path + "-\(mode)", digest: "d-\(mode)", fontsDir: nil, fontsConf: nil)
                let flagged = DispatchSemaphore(value: 0)
                DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) { GroupProcess.cancelRequested = true; flagged.signal() }
                let a = bounded(30, chs: chs) { HTMLPDFIsolationSelfTest.admit(e) }
                flagged.wait()
                GroupProcess.cancelRequested = false
                check(id, "cancelled during the self-test's \(mode == "hang" ? "production" : "control") run: admission says cancelled (no fallback), nothing cached, the engine gone",
                      a == .cancelled && HTMLPDFIsolationSelfTest.cached(e) == nil && engineGone(chs), "\(String(describing: a))")
                killEngine(chs)
            }
            try FakeHeadlessShell.setMode(chs, "nosandbox")
            check("HP47", "Chromium's 'No usable sandbox' is reported as such (never retried without the sandbox)",
                  { if case .done(.sandboxUnavailable) = HeadlessShellPDF.printPage(executable: exe, input: input, output: out("d.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil) { return true }; return false }()
                  && !FakeHeadlessShell.lastArgs(chs).contains("no-sandbox") && FakeHeadlessShell.runs(chs) >= 1)
            try FakeHeadlessShell.setMode(chs, "missinglib")
            check("HP48", "a missing library is reported with its name",
                  HeadlessShellPDF.printPage(executable: exe, input: input, output: out("e.pdf"), paper: "a4", fontsDir: nil, fontsConf: nil) == .done(.missingLibraries("libnss3.so")))
            try FakeHeadlessShell.setMode(chs, "honest")
            let blink = HeadlessShellPDF.render(executable: exe, page: input, output: out("f.pdf"), fontsConf: nil)
            check("HP49", "baseline for the trap: with the production flags (and no --blink-settings) the stand-in prints",
                  { if case .pdf = blink { return true }; return false }() && FakeHeadlessShell.lastArgs(chs).contains("--proxy-server"))
            let env = (try? String(contentsOf: chs.appendingPathComponent("last-env"), encoding: .utf8)) ?? ""
            check("HP50", "the engine's environment carries no BRIGLIA_* or proxy variable", !env.contains("BRIGLIA_") && !env.lowercased().contains("proxy"), env)
            #if os(Linux)
            let fgen = group.appendingPathComponent("fonts-g1", isDirectory: true)
            try FileManager.default.createDirectory(at: fgen, withIntermediateDirectories: true)
            let packText = PackPinTable.compiled.pin("fonts")?.platform(.linuxX64)?.generated.first { $0.path == "fonts.conf" }?.text ?? ""
            try Data(packText.utf8).write(to: fgen.appendingPathComponent("fonts.conf"))
            _ = HeadlessShellPDF.printPage(executable: exe, input: input, output: out("fc.pdf"), paper: "a4", fontsDir: fgen.path,
                                           fontsConf: fgen.appendingPathComponent("fonts.conf").path)
            let usedPath = (try? String(contentsOf: chs.appendingPathComponent("last-fontconfig"), encoding: .utf8)) ?? ""
            let usedText = (try? String(contentsOf: chs.appendingPathComponent("last-fontconfig-text"), encoding: .utf8)) ?? ""
            check("HP35", "Linux: the engine's FONTCONFIG_FILE is a run-folder copy naming the fonts folder absolutely, never the pack's relative file",
                  usedPath.hasSuffix("/fonts.conf") && !usedPath.hasPrefix(fgen.path) && usedText.contains("<dir>\(fgen.path)</dir>")
                  && !usedText.contains("prefix=\"relative\""), "\(usedPath)")
            #endif
            #if os(macOS)
            let q = gen.appendingPathComponent("q")
            try FileManager.default.createDirectory(at: q, withIntermediateDirectories: true)
            let qexe = q.appendingPathComponent("x")
            try Data("x".utf8).write(to: qexe)
            _ = setxattr(qexe.path, "com.apple.quarantine", "0081;00000000;test;", 19, 0, 0)
            check("HP51", "a quarantined engine file is recognised (it is never started)", HeadlessShellPDF.isQuarantined(qexe.path) && !HeadlessShellPDF.isQuarantined(exe))
            #endif
        }
    }

    /// Runs `body` on another thread for at most `seconds`; on overrun the
    /// stand-in's process group is killed so the suite goes on (nil = hung).
    func bounded<T>(_ seconds: Double, chs: URL, _ body: @escaping () -> T) -> T? {
        let done = DispatchSemaphore(value: 0)
        let box = HTMLPDFBox<T>()
        Thread.detachNewThread { box.value = body(); done.signal() }
        if done.wait(timeout: .now() + seconds) == .timedOut {
            killEngine(chs)
            _ = done.wait(timeout: .now() + 10)
            return nil
        }
        return box.value
    }

    /// `body` on another thread for at most `seconds` (nil on overrun; the
    /// thread is abandoned and ends with the process).
    func boundedPure<T>(_ seconds: Double, _ body: @escaping () -> T) -> T? {
        let done = DispatchSemaphore(value: 0)
        let box = HTMLPDFBox<T>()
        Thread.detachNewThread { box.value = body(); done.signal() }
        return done.wait(timeout: .now() + seconds) == .timedOut ? nil : box.value
    }

    /// The stand-in's recorded group (it leads its own), and its sleeper.
    func killEngine(_ chs: URL) {
        if let pidText = try? String(contentsOf: chs.appendingPathComponent("pid"), encoding: .utf8), let pid = Int32(pidText) {
            killpg(pid, SIGKILL)
        }
        killSleepers()
    }

    /// True once the stand-in's last recorded group no longer exists
    /// (bounded wait: a reparented leader is reaped by init).
    func engineGone(_ chs: URL) -> Bool {
        guard let pidText = try? String(contentsOf: chs.appendingPathComponent("pid"), encoding: .utf8), let pid = Int32(pidText) else { return true }
        let until = Date().addingTimeInterval(5)
        repeat {
            if killpg(pid, 0) != 0 && errno == ESRCH { return true }
            #if os(Linux)
            if PackProcessTable.isZombie(pid) { return true }
            #endif
            usleep(100_000)
        } while Date() < until
        return false
    }

    func killSleepers() {
        let r = GroupProcess.run("/usr/bin/pkill", ["-KILL", "-f", "^/bin/sleep 297$"], env: ["PATH": "/usr/bin:/bin"], cwd: group.path, deadline: 10, outputDir: group)
        _ = r
    }

    /// The command itself (`__html-pdf`, a child of this selftest under its
    /// private name) receives SIGTERM while the stand-in hangs in the first-
    /// use isolation self-test: in its production run (HP53) and in its
    /// control run (HP53b) (round-2 review, P2).
    func runCancelProcess() {
        run("cancel process") {
            for (mode, id) in [("hang", "HP53"), ("hangcontrol", "HP53b")] {
                let gen = group.appendingPathComponent("gen-\(mode)")
                let exe = try FakeHeadlessShell.make(gen: gen, mode: mode)
                let chs = gen.appendingPathComponent("chs")
                let input = group.appendingPathComponent("page-\(mode).html")
                try Data("<!doctype html><p>hello</p>".utf8).write(to: input)
                var env = ProcessInfo.processInfo.environment
                env["BRIGLIA_PACK_TEST_HTMLPDF_ENGINE"] = exe
                let me = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath().path
                func scratch() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?.filter { $0.hasPrefix("briglia-chs-") } ?? ["?"] }
                let before = Set(scratch())                    // folders of other runs are not this run's leftovers
                let p = Process()
                p.executableURL = URL(fileURLWithPath: me)
                p.arguments = ["__html-pdf", input.path, group.appendingPathComponent("o-\(mode).pdf").path]
                p.environment = env
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try p.run()
                let want = mode == "hang" ? 1 : 2              // hangcontrol: the production run printed, the control hangs
                let until = Date().addingTimeInterval(25)
                while Date() < until, FakeHeadlessShell.runs(chs) < want { usleep(100_000) }
                usleep(700_000)
                let runsSeen = FakeHeadlessShell.runs(chs)
                kill(p.processIdentifier, SIGTERM)
                let t0 = Date()
                while p.isRunning, Date().timeIntervalSince(t0) < 15 { usleep(100_000) }
                let ended = !p.isRunning
                if !ended { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
                let gone = engineGone(chs)
                Thread.sleep(forTimeInterval: 0.3)
                let left = sleepers()
                let leftover = scratch().filter { !before.contains($0) }
                killEngine(chs)                               // unconditional: never leave the stand-in behind
                check(id, "SIGTERM during the first-use self-test (\(mode == "hang" ? "production" : "control") run): exit 143, the engine's group gone, its scratch folders removed, no fallback started",
                      runsSeen == want && ended && p.terminationStatus == 143 && gone && left == 0 && leftover.isEmpty,
                      "runs \(runsSeen) ended \(ended) status \(ended ? p.terminationStatus : -1) engine gone \(gone) sleepers \(left) scratch \(leftover)")
            }
        }
    }

    func sleepers() -> Int {
        #if os(Linux)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        return names.compactMap { Int32($0) }.filter { pid in
            let cmd = (try? String(contentsOfFile: "/proc/\(pid)/cmdline", encoding: .utf8)) ?? ""
            let stat = (try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)) ?? ""
            return cmd.hasPrefix("/bin/sleep\u{0}297") && !stat.contains(") Z ")
        }.count
        #else
        let tmp = group.appendingPathComponent("ps.txt")
        let r = GroupProcess.run("/bin/ps", ["-axo", "stat=,command="], env: ["PATH": "/usr/bin:/bin"], cwd: group.path, deadline: 10, outputDir: group)
        try? r.stdout.write(to: tmp)
        return String(decoding: r.stdout, as: UTF8.self).split(separator: "\n").filter { $0.contains("/bin/sleep 297") && !$0.hasPrefix("Z") }.count
        #endif
    }

    // MARK: Isolation self-test (§31.5)

    func engine(_ gen: URL, exe: String) -> HTMLPDFEngine {
        HTMLPDFEngine(executable: exe, version: "158.0.8127.107", generation: gen.path, digest: "d1", fontsDir: nil, fontsConf: nil)
    }

    func runSelfTest() {
        run("isolation self-test") {
            let gen = group.appendingPathComponent("gen")
            let exe = try FakeHeadlessShell.make(gen: gen)
            let chs = gen.appendingPathComponent("chs")
            let e = engine(gen, exe: exe)
            if case .passed(let r) = HTMLPDFIsolationSelfTest.run(e, settle: 0.5) {
                check("HP60", "the honest stand-in passes: production silent, the control reached TCP and UDP",
                      r.productionTcp == 0 && r.productionUdp == 0 && r.controlTcp > 0 && r.controlUdp > 0, "\(r)")
            } else { check("HP60", "the honest stand-in passes", false) }
            try FakeHeadlessShell.setMode(chs, "webrtc")
            if case .passed = HTMLPDFIsolationSelfTest.run(e, settle: 0.5) {
                check("HP61", "an engine that leaks WebRTC only without the CSP passes: the print copy's CSP is what stops it", true)
            } else { check("HP61", "the CSP stops the WebRTC leak", false) }
            try FakeHeadlessShell.setMode(chs, "leak")
            if case .leaked = HTMLPDFIsolationSelfTest.run(e, settle: 0.5) { check("HP62", "traffic despite the flags and the CSP is a failure", true) }
            else { check("HP62", "traffic despite the isolation is a failure", false) }
            try FakeHeadlessShell.setMode(chs, "silent")
            if case .inconclusive = HTMLPDFIsolationSelfTest.run(e, settle: 0.5) { check("HP63", "a control that never fires proves nothing: inconclusive", true) }
            else { check("HP63", "a silent control is inconclusive", false) }
            try FakeHeadlessShell.setMode(chs, "nosandbox")
            if case .blocked(let f) = HTMLPDFIsolationSelfTest.run(e, settle: 0.1) {
                check("HP64", "a sandbox that cannot start is a property of the computer (blocked, sandbox_unavailable), not a leak", f.cause == "sandbox_unavailable")
            } else { check("HP64", "a missing sandbox is blocked", false) }
            try FakeHeadlessShell.setMode(chs, "honest")
            let before = FakeHeadlessShell.runs(chs)
            check("HP65", "admission runs the self-test once per generation and configuration, then uses the record",
                  HTMLPDFIsolationSelfTest.admit(e) == .passed && HTMLPDFIsolationSelfTest.admit(e) == .passed && FakeHeadlessShell.runs(chs) == before + 2)
            var other = e; other.generation += "-g2"
            var digest = e; digest.digest = "d2"
            check("HP66", "the record is keyed by digest, generation and isolationConfigId",
                  HTMLPDFIsolationSelfTest.cached(e) != nil && HTMLPDFIsolationSelfTest.cached(other) == nil
                  && HTMLPDFIsolationSelfTest.cached(digest) == nil && HTMLPDFIsolationSelfTest.cached(e, configId: String(repeating: "0", count: 64)) == nil)
            try FakeHeadlessShell.setMode(chs, "leak")
            check("HP67", "a failing self-test is not cached", HTMLPDFIsolationSelfTest.admit(other) != .passed && HTMLPDFIsolationSelfTest.cached(other) == nil)
            // The matrix runner with the stand-in (round-1 review, P2).
            try FakeHeadlessShell.setMode(chs, "nopdf")
            let canary = try LoopbackCanary()
            defer { canary.stop() }
            let failed = HTMLPDFMatrix.proxyCase(e, canary: canary, dir: group, settle: 0.1, log: { _ in })
            try FakeHeadlessShell.setMode(chs, "honest")
            let quiet = HTMLPDFMatrix.proxyCase(e, canary: canary, dir: group, settle: 0.1, log: { _ in })
            check("HP68", "the proxy row is an error when a render fails, and an unexercised control is recorded as informational, never as a pass",
                  failed.verdict.hasPrefix("error") && quiet.verdict.hasPrefix("informational: unexercised control") && !HTMLPDFMatrix.accepted(failed.verdict))
            let rec = HTMLPDFMatrix.run(e, platform: "test", settle: 0.05, hosts: ["127.0.0.1"])
            check("HP69", "the matrix record names the pin digest, the runner and the excluded addresses, and carries the DNS-prefetch exception row",
                  rec.pinDigest == e.digest && rec.runner["briglia"] == adaCLIVersion && rec.runner["machine"]?.isEmpty == false
                  && rec.cases.contains { $0.name == "dns-prefetch" && $0.verdict.hasPrefix("informational") }
                  && rec.cases.contains { $0.name == "preload" } && (rec.artifactSha256.count == 64 || PackPinTable.compiled.platform == nil), "\(rec.runner) \(rec.artifactSha256)")
            let lab = HTMLPDFMatrix.AddressLabeler(key: Array(repeating: 7, count: 32))
            let otherLab = HTMLPDFMatrix.AddressLabeler(key: Array(repeating: 8, count: 32))
            // Invented addresses only (documentation ranges where one exists).
            let classes: [(String, String)] = [("203.0.113.9", "public-ipv4"), ("192.168.77.1", "private-ipv4"), ("172.16.5.4", "private-ipv4"),
                                               ("10.1.2.3", "private-ipv4"), ("100.64.0.9", "private-ipv4"), ("169.254.3.4", "link-local-ipv4"),
                                               ("2001:db8::5", "public-ipv6"), ("fd00::5", "private-ipv6"), ("fe80::1", "link-local-ipv6"),
                                               ("fe80::1%en0", "link-local-ipv6")]
            let labelled = classes.allSatisfy { host, cls in
                let l = lab.label(host)
                return l.hasPrefix(cls + ":") && !l.contains(host) && l.count == cls.count + 17
                    && l.dropFirst(cls.count + 1).allSatisfy { "0123456789abcdef".contains($0) }
            }
            let unreadable = HeadlessShellPDF.Print.inputUnreadable("/Users/someone/private/page.html")
            let engineFailed = HeadlessShellPDF.Print.done(.failed("stderr: /home/someone/x: crashed"))
            check("HP129", "a loopback alias (127.0.0.0/8) is loopback, never the required non-loopback destination; public verdicts carry no path or engine text",
                  HTMLPDFMatrix.addressClass("127.0.0.2") == "loopback-ipv4" && !HTMLPDFMatrix.isTestedDestination("127.0.0.2")
                  && !HTMLPDFMatrix.isTestedDestination("::ffff:127.0.0.3") && !HTMLPDFMatrix.isTestedDestination("127.0.0.1")
                  && HTMLPDFMatrix.isTestedDestination("192.168.77.1") && HTMLPDFMatrix.isTestedDestination("2001:db8::5")
                  && !HTMLPDFMatrix.publicReason(unreadable).contains("/") && !HTMLPDFMatrix.publicReason(engineFailed).contains("/")
                  && HTMLPDFMatrix.publicReason(.refused(.metaRefresh)) == "refused (meta_refresh)",
                  "\(HTMLPDFMatrix.publicReason(unreadable)) \(HTMLPDFMatrix.publicReason(engineFailed))")
            check("HP127", "records and logs carry no raw address: loopback as is, every other address as its class and a keyed id (distinct per address, unlinkable across runs); the executable inside the pack store",
                  labelled && lab.label("127.0.0.1") == "127.0.0.1" && lab.label("::1") == "::1" && lab.label("-") == "-"
                  && lab.label("203.0.113.9") != lab.label("198.51.100.4") && lab.label("203.0.113.9") != otherLab.label("203.0.113.9")
                  && HTMLPDFMatrix.storeRelative("/home/u/.local/share/briglia-packs/chrome-headless-shell/v-g1/chs/chrome-headless-shell") == "chrome-headless-shell/v-g1/chs/chrome-headless-shell"
                  && !rec.executable.hasPrefix("/") && rec.excludedDestinations.allSatisfy { !$0.contains(":") || $0.hasPrefix("link-local-") },
                  "\(classes.map { lab.label($0.0) }) \(rec.executable)")
        }
    }

    // MARK: Engine order (§31.1, §31.4)

    func runDecision() {
        run("decision") {
            let e = HTMLPDFEngine(executable: "/x", version: "158", generation: "/g", digest: "d", fontsDir: nil, fontsConf: nil)
            let f = HTMLPDFFailure(error: "render_unavailable", cause: "hash_mismatch_repeated")
            func d(_ p: HTMLPDFFacts.Pack, _ wk: Bool) -> HTMLPDFDecision { HTMLPDFRender.decide(HTMLPDFFacts(pack: p, webkitBuild: "22625.1", webkitAdmitted: wk)) }
            check("HP70", "a ready pack is used, whatever WebKit's state", d(.ready(e), true) == .pack(e) && d(.ready(e), false) == .pack(e))
            check("HP71", "installing never falls back", d(.installing("installing 40 %"), true) == .installing("installing 40 %"))
            let blocked = HTMLPDFFailure(error: "missing_system_libraries", cause: "libnss3.so")
            check("HP72", "a blocked state (libraries, sandbox, no assistant) is refused as such, never a fallback", d(.blocked(blocked), true) == .refuse(reason: nil, blocked))
            check("HP75", "a render cancelled during admission is refused as cancelled, never a fallback",
                  d(.cancelled, true) == .refuse(reason: nil, HTMLPDFFailure(error: "cancelled")))
            #if os(macOS)
            check("HP73", "macOS: an unusable pack falls back to an admitted WebKit with the reason",
                  d(.unusable(reason: "r", failure: f), true) == .webkit(reason: "r"))
            if case .refuse(let reason, let ff) = d(.unusable(reason: "r", failure: f), false) {
                check("HP74", "macOS: with WebKit unadmitted the refusal is render_isolation_unavailable naming both", ff.error == "render_isolation_unavailable" && reason?.contains("WebKit 22625.1") == true)
            } else { check("HP74", "unadmitted WebKit refuses", false) }
            #else
            check("HP73", "Linux: an unusable pack is a refusal (no fallback engine)", d(.unusable(reason: "r", failure: f), true) == .refuse(reason: "r", f))
            #endif
        }
    }

    // MARK: The request (`__html-pdf`)

    func runRender() {
        run("render request") {
            let gen = group.appendingPathComponent("gen")
            let exe = try FakeHeadlessShell.make(gen: gen)
            let e = engine(gen, exe: exe)
            let page = group.appendingPathComponent("p.html")
            try Data("<!doctype html><p>hi</p>".utf8).write(to: page)
            func facts(_ p: HTMLPDFFacts.Pack, wk: Bool = false) -> HTMLPDFFacts { HTMLPDFFacts(pack: p, webkitBuild: "1", webkitAdmitted: wk) }
            let ok = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("r.pdf"), paper: "a4", facts: facts(.ready(e)))
            check("HP80", "the pack prints: engine chrome-headless-shell with its version, the limitations, the PDF at the requested path",
                  ok.ok && ok.engine == "chrome-headless-shell" && ok.engineVersion == "158.0.8127.107" && ok.pages == 2 && ok.limitations == HTMLPDFRender.limitations
                  && RuntimeFS.kind(group.appendingPathComponent("r.pdf").path) == .regular
                  && (try? PackFS.readJSON(HTMLPDFResult.self, MacAppRecords.lastRender))?.engine == "chrome-headless-shell", "\(ok)")
            let inst = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("i.pdf"), paper: "a4", facts: facts(.installing("installing 12 %"), wk: true))
            check("HP81", "installing: engine_installing with the progress and the wait command, no file, no WebKit",
                  inst.error == "engine_installing" && inst.packStatus == "installing 12 %" && inst.engine == nil
                  && inst.next?.first == "briglia-toolchain wait chrome-headless-shell" && RuntimeFS.kind(group.appendingPathComponent("i.pdf").path) == .absent, "\(inst)")
            let refresh = group.appendingPathComponent("refresh.html")
            try Data("<meta http-equiv=refresh content=0><p>x</p>".utf8).write(to: refresh)
            let rr = HTMLPDFRender.render(input: refresh, output: group.appendingPathComponent("x.pdf"), paper: "a4", facts: facts(.ready(e), wk: true))
            let unusable = facts(.unusable(reason: "r", failure: HTMLPDFFailure(error: "render_isolation_unavailable")), wk: true)
            let rw = HTMLPDFRender.render(input: refresh, output: group.appendingPathComponent("x2.pdf"), paper: "a4", facts: unusable)
            let bad = group.appendingPathComponent("bad.html")
            try Data([0x3C, 0x70, 0x3E, 0xC3, 0x28]).write(to: bad)
            let ri = HTMLPDFRender.render(input: bad, output: group.appendingPathComponent("x3.pdf"), paper: "a4", facts: facts(.installing("x")))
            check("HP82", "content errors (meta refresh, encoding) are bad_request in every pack state, checked before an engine is chosen (never WebKit, never engine_installing)",
                  rr.error == "bad_request" && rr.cause == "meta_refresh" && rw.error == "bad_request" && rw.engine == nil
                  && ri.error == "bad_request" && ri.cause == "encoding", "\(rr) | \(rw) | \(ri)")
            let again = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("r.pdf"), paper: "a4", facts: facts(.ready(e)))
            check("HP83", "an existing output and an unknown paper are refused before anything runs",
                  again.cause == "output_exists" && HTMLPDFRender.render(input: page, output: group.appendingPathComponent("y.pdf"), paper: "a3", facts: facts(.ready(e))).cause == "paper")
            let real = group.appendingPathComponent("out-real", isDirectory: true)
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            let staged = group.appendingPathComponent("staged.pdf")
            try FakeHeadlessShell.minimalPDF(pages: 1).write(to: staged)
            let taken = real.appendingPathComponent("taken.pdf")
            try Data("mine".utf8).write(to: taken)
            let clash = HTMLPDFRender.publish(staged, to: taken)
            let partials = (try? FileManager.default.contentsOfDirectory(atPath: real.path))?.filter { $0.hasSuffix(".partial") } ?? ["?"]
            check("HP84", "publication never replaces a file that appeared meanwhile, and leaves no partial",
                  clash?.cause == "output_exists" && (try? Data(contentsOf: taken)) == Data("mine".utf8) && partials.isEmpty)
            let blocked = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("b.pdf"), paper: "a4",
                                               facts: facts(.blocked(HTMLPDFFailure(error: "missing_system_libraries", cause: "libnss3.so", userAction: "Install them once with: sudo apt-get install -y libnss3"))))
            check("HP85", "a blocked engine answers with the exact command", blocked.error == "missing_system_libraries" && blocked.userAction?.contains("sudo apt-get") == true)
            #if os(macOS)
            setenv("BRIGLIA_PACK_TEST_NO_GUI", "1", 1)
            defer { unsetenv("BRIGLIA_PACK_TEST_NO_GUI") }
            let wk = HTMLPDFRender.render(input: page, output: group.appendingPathComponent("w.pdf"), paper: "a4",
                                          facts: facts(.unusable(reason: "Briglia's PDF engine failed its isolation self-test: x", failure: HTMLPDFFailure(error: "render_isolation_unavailable")), wk: true))
            check("HP86", "macOS: an unusable pack goes to WebKit (here without a GUI session: render_unavailable/no_gui_session) with the reason",
                  wk.engine == "webkit" && wk.error == "render_unavailable" && wk.cause == "no_gui_session" && wk.reason?.contains("isolation self-test") == true, "\(wk)")
            #endif
        }
    }

    // MARK: Pack facts through the owner (§31.4, §6.4)

    func runPackFacts() {
        run("pack facts") {
            OwnerSocket.transportForTesting = { _ in ["state": "installing", "pack": HeadlessShellPDF.pack, "percent": 42] }
            let (a, la) = HTMLPDFRender.packFacts()
            la?.release()
            check("HP90", "not installed: the assistant is asked and the answer is installing (no download here)", a == .installing("installing 42 %"), "\(a)")
            OwnerSocket.transportForTesting = { _ in throw OwnerSocket.Failure.unavailable }
            let (b, _) = HTMLPDFRender.packFacts()
            if case .blocked(let f) = b {
                check("HP91", "no assistant: assistant_not_running with the install command (no fallback)", f.error == "assistant_not_running" && f.next == ["briglia toolchain install chrome-headless-shell"])
            } else { check("HP91", "no assistant is blocked", false, "\(b)") }
            OwnerSocket.transportForTesting = { _ in ["state": "failed", "pack": HeadlessShellPDF.pack] }
            let (c, _) = HTMLPDFRender.packFacts()
            if case .unusable(let why, _) = c { check("HP92", "a failed install makes the pack unusable (the macOS fallback applies)", why.contains("could not be installed")) }
            else { check("HP92", "a failed install is unusable", false, "\(c)") }
            var asked: [String: Any] = [:]
            OwnerSocket.transportForTesting = { o in asked = o; return ["state": "installing", "pack": HeadlessShellPDF.pack] }
            _ = HTMLPDFRender.packFacts()
            check("HP93", "the request names the pack, this binary's pins and the launcher origin",
                  asked["type"] as? String == "pack_request" && asked["pack"] as? String == "chrome-headless-shell"
                  && asked["pins"] as? String == PackPinTable.compiled.digest && asked["origin"] as? String == "launcher")
        }
    }

    // MARK: Linux pieces, pure (§31.7)

    func runLinuxPure() {
        run("linux pure") {
            let apt = LinuxChromiumSystem.packages(manager: "apt-get", t64: true)
            check("HP100", "Debian 13/Ubuntu 24.04 names carry t64, older ones not; dnf and pacman lists exist",
                  apt.contains("libasound2t64") && apt.contains("libnss3") && LinuxChromiumSystem.packages(manager: "apt-get", t64: false).contains("libasound2")
                  && LinuxChromiumSystem.packages(manager: "dnf", t64: false).contains("nss") && LinuxChromiumSystem.packages(manager: "pacman", t64: false).contains("nss"))
            check("HP101", "the install line is one exact sudo command",
                  LinuxChromiumSystem.installLine(manager: "apt-get", t64: false).hasPrefix("sudo apt-get install -y libasound2 "))
            let ld = "1234 libs found in cache `/etc/ld.so.cache'\n\tlibnss3.so (libc6,AArch64) => /usr/lib/aarch64-linux-gnu/libnss3.so\n\tlibX11.so.6 (libc6,AArch64) => /usr/lib/x/libX11.so.6\n"
            check("HP102", "ldconfig -p is parsed to sonames", LinuxChromiumSystem.parseLdconfig(ld) == ["libnss3.so", "libX11.so.6"])
            let root = "/home/u/.local/share/briglia-packs"
            if case .success(let t) = LinuxChromiumSystem.profileText(root: root, uid: 1000) {
                check("HP103", "the profile names only the two pack members, by the real layout, per uid, quoted",
                      t.contains("profile briglia-chromium-1000 \"\(root)/chrome-headless-shell/*-g[0-9]*/chs/chrome-headless-shell\" flags=(unconfined) {")
                      && t.contains("profile briglia-chromium-browse-1000 \"\(root)/chromium/*-g[0-9]*/chrome/chrome\"") && t.contains("  userns,")
                      && t.hasPrefix("abi <abi/4.0>,"), t)
            } else { check("HP103", "a plain root gets a profile", false) }
            if case .success(let sp) = LinuxChromiumSystem.profileText(root: "/home/a b/s", uid: 1) {
                check("HP104", "a root with a space is quoted; special characters and a relative root are refused",
                      sp.contains("\"/home/a b/s/chrome-headless-shell/") && LinuxChromiumSystem.profileText(root: "/home/u/*x", uid: 1) == .failure(.specialCharacter("*"))
                      && LinuxChromiumSystem.profileText(root: "/h/{a,b}", uid: 1) == .failure(.specialCharacter("{"))
                      && LinuxChromiumSystem.profileText(root: "rel/x", uid: 1) == .failure(.notAbsolute))
            } else { check("HP104", "a root with a space is accepted", false) }
            if case .success(let desired) = LinuxChromiumSystem.profileText(root: root, uid: 1000),
               case .success(let stale) = LinuxChromiumSystem.profileText(root: "/old/store", uid: 1000) {
                let sha = PackCanonicalJSON.sha256Hex(.string(desired))
                check("HP103b", "setup reinstalls a missing or stale profile (relocated store) and retries one whose load was never recorded; a loaded current one is left alone",
                      LinuxChromiumSystem.profileNeedsInstall(desired: desired, existing: nil, loadedSha256: nil)
                      && LinuxChromiumSystem.profileNeedsInstall(desired: desired, existing: stale, loadedSha256: PackCanonicalJSON.sha256Hex(.string(stale)))
                      && LinuxChromiumSystem.profileNeedsInstall(desired: desired, existing: desired, loadedSha256: nil)
                      && !LinuxChromiumSystem.profileNeedsInstall(desired: desired, existing: desired, loadedSha256: sha))
                let cmd = LinuxChromiumSystem.profileCommand(desired, uid: 1000)
                check("HP104b", "the person's command installs root-owned 0644 from a private temp file, then loads it",
                      cmd.hasPrefix("t=$(mktemp) && ") && cmd.contains("sudo install -m 0644 -o root -g root \"$t\" /etc/apparmor.d/briglia-chromium-1000")
                      && cmd.contains("sudo apparmor_parser -r /etc/apparmor.d/briglia-chromium-1000") && !cmd.contains("tee"), cmd)
            } else { check("HP103b", "profile texts build", false) }
            let A = { LinuxChromiumSystem.attaches($0, root: root) }
            check("HP105", "the attachment covers real generations g1 and a repaired g2 of both packs",
                  A("\(root)/chrome-headless-shell/158.0.8127.107-3db42a4533b7001f39c690f65bb13648-g1/chs/chrome-headless-shell")
                  && A("\(root)/chrome-headless-shell/158.0.8127.107-3db42a4533b7001f39c690f65bb13648-g2/chs/chrome-headless-shell")
                  && A("\(root)/chromium/158.0.8127.107-e4b980e1145a6d5465cf48dccde93c15-g1/chrome/chrome"))
            check("HP106", "…and nothing else: another pack or member, outside the root, no -g<digit>, a nested folder",
                  !A("\(root)/python/3.14.10-ab-g1/chs/chrome-headless-shell") && !A("\(root)/chrome-headless-shell/v-g1/chs/other")
                  && !A("/tmp/briglia-packs/chrome-headless-shell/v-g1/chs/chrome-headless-shell")
                  && !A("\(root)/chrome-headless-shell/g1/chs/chrome-headless-shell") && !A("\(root)/chrome-headless-shell/v-gx/chs/chrome-headless-shell")
                  && !A("\(root)/chrome-headless-shell/v-g1/x/chs/chrome-headless-shell"))
            let mine = group.appendingPathComponent("prot", isDirectory: true)
            try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
            chmod(mine.path, 0o700)
            let okProt = LinuxChromiumSystem.rootIsProtected(PackStore.realPath(mine.path) ?? mine.path, uid: getuid())
            chmod(mine.path, 0o777)
            let open = LinuxChromiumSystem.rootIsProtected(PackStore.realPath(mine.path) ?? mine.path, uid: getuid())
            chmod(mine.path, 0o700)
            check("HP107", "a store root writable by others gets no profile; a private one does (ancestors checked)", !open && (okProt || isTmpChainWritable()), "\(okProt) \(open)")
            chmod(mine.path, 0o770)
            let viaPrivate = LinuxChromiumSystem.rootIsProtected(PackStore.realPath(mine.path) ?? mine.path, uid: getuid(), privateGroup: { _, _ in true })
            let viaShared = LinuxChromiumSystem.rootIsProtected(PackStore.realPath(mine.path) ?? mine.path, uid: getuid(), privateGroup: { _, _ in false })
            let viaACL = LinuxChromiumSystem.rootIsProtected(PackStore.realPath(mine.path) ?? mine.path, uid: getuid(), privateGroup: { _, _ in true },
                                                            extendedACL: { $0 == (PackStore.realPath(mine.path) ?? mine.path) })
            chmod(mine.path, 0o700)
            check("HP126", "group write by the user's private group (Ubuntu's umask 002) is not write by others; a shared group's is",
                  (viaPrivate || isTmpChainWritable()) && !viaShared, "\(viaPrivate) \(viaShared)")
            check("HP128", "…but not when the folder has an access ACL (its group bits are then the ACL mask, which can admit another user)",
                  !viaACL && (viaPrivate || isTmpChainWritable()), "\(viaACL)")
            let user = LinuxBrowse.environment(userChrome: "/usr/bin/google-chrome", packExecutable: "/p/chrome", fontsConf: "/f.conf")
            let packEnv = LinuxBrowse.environment(userChrome: nil, packExecutable: "/p/chrome", fontsConf: "/f.conf")
            let none = LinuxBrowse.environment(userChrome: nil, packExecutable: nil, fontsConf: nil)
            check("HP108", "Linux Browse: the user's Chrome gets only the sandbox switch; the pack gets its executable, chromium, the sandbox and fontconfig; nothing installed names a path that cannot run",
                  user == [ManagedBrowseRuntime.sandboxKey: "1"]
                  && packEnv == [ManagedBrowseRuntime.executableKey: "/p/chrome", LinuxBrowse.browserKey: "chromium", ManagedBrowseRuntime.sandboxKey: "1", "FONTCONFIG_FILE": "/f.conf"]
                  && none[ManagedBrowseRuntime.executableKey] == ManagedBrowseRuntime.notInstalledPath && none[ManagedBrowseRuntime.sandboxKey] == "1", "\(user) \(packEnv) \(none)")
            check("HP109", "Linux Browse: google-chrome or google-chrome-stable counts as the user's Chrome; chromium alone does not",
                  LinuxBrowse.userChrome(find: { $0 == "google-chrome-stable" ? "/usr/bin/google-chrome-stable" : nil }) == "/usr/bin/google-chrome-stable"
                  && LinuxBrowse.userChrome(find: { $0 == "chromium" ? "/usr/bin/chromium" : nil }) == nil)
        }
    }

    /// The test's own scratch chain may include a world-writable non-sticky
    /// folder on some machines; then the positive half cannot be shown here.
    func isTmpChainWritable() -> Bool {
        var p = group.path
        while p != "/" {
            var st = stat()
            if lstat(p, &st) == 0, st.st_mode & 0o022 != 0, st.st_mode & 0o1000 == 0 { return true }
            p = (p as NSString).deletingLastPathComponent
        }
        return false
    }

    // MARK: PDF checks (§31.3 item 5)

    func runStructural() {
        run("pdf checks") {
            let good = FakeHeadlessShell.minimalPDF(pages: 3)
            check("HP110", "a valid PDF passes the structural check with its page count", HeadlessShellPDF.structuralPages(good) == 3)
            check("HP111", "a truncated PDF fails", HeadlessShellPDF.structuralPages(good.prefix(good.count - 40)) == nil
                  && HeadlessShellPDF.structuralPages(good.prefix(good.count / 2)) == nil)
            var text = String(decoding: good, as: UTF8.self)
            let noXref = text.replacingOccurrences(of: "startxref", with: "startxrex")
            let badOff = text.replacingOccurrences(of: "startxref\n", with: "startxref\n1")
            check("HP112", "a missing or corrupt cross-reference pointer fails",
                  HeadlessShellPDF.structuralPages(Data(noXref.utf8)) == nil && HeadlessShellPDF.structuralPages(Data(badOff.utf8)) == nil)
            let wrongPlace = text.replacingOccurrences(of: #"startxref\n\d+"#, with: "startxref\n3", options: .regularExpression)
            check("HP112b", "a cross-reference pointer inside the file but not at xref or an object fails", HeadlessShellPDF.structuralPages(Data(wrongPlace.utf8)) == nil
                  && wrongPlace != text)
            let orphan = text.replacingOccurrences(of: "/Count 3", with: "/Count 0")
            let pagesOnly = text.replacingOccurrences(of: "/Type /Page /Parent", with: "/Type /Pagex /Parent")
            check("HP113", "page objects without a page tree that counts them (orphans) and a /Pages-only file fail",
                  HeadlessShellPDF.structuralPages(Data(orphan.utf8)) == nil && HeadlessShellPDF.structuralPages(Data(pagesOnly.utf8)) == nil)
            text = "%PDF-1.4\nnot a pdf\n%%EOF\n"
            check("HP114", "header and trailer alone are not enough", HeadlessShellPDF.structuralPages(Data(text.utf8)) == nil)
            let f = group.appendingPathComponent("v.pdf")
            try good.write(to: f)
            check("HP115", "validPDF accepts the fixture on this platform", HeadlessShellPDF.validPDF(f) == 3)
        }
    }

    // MARK: Status (§31.8)

    func runStatus() {
        run("status") {
            try PackFS.writeJSON(HTMLPDFResult(ok: true, engine: "chrome-headless-shell", engineVersion: "158.0.8127.107", pdf: "/x.pdf", pages: 1), MacAppRecords.lastRender)
            let a = HTMLPDFStatus.lastEngine()
            try PackFS.writeJSON(HTMLPDFResult(ok: false, reason: "Briglia's PDF engine is being installed", error: "engine_installing", packStatus: "installing 5 %"), MacAppRecords.lastRender)
            let b = HTMLPDFStatus.lastEngine()
            check("HP120", "/status names Briglia's headless shell and an install in progress",
                  a == "Briglia's Chrome headless shell 158.0.8127.107" && b == "waiting: engine_installing, installing 5 %", "\(a ?? "nil") | \(b ?? "nil")")
            let lines = HTMLPDFStatus.statusLines()
            check("HP121", "the status lines carry the last engine", lines.contains { $0.contains("Last HTML→PDF") }, "\(lines)")
        }
    }
}

/// A result slot shared with a worker thread (selftests).
final class HTMLPDFBox<T>: @unchecked Sendable { var value: T?; init() {} }

