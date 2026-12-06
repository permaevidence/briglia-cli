import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if os(macOS)
import CoreGraphics
#endif

// MARK: - The pinned HTML→PDF engine: `chrome-headless-shell` (plan §31)
//
// One pinned build per Briglia release, the same on macOS and Linux. Every
// render (§31.3): the admitted generation's member, never quarantined; a
// print copy with an injected CSP (script, frames, objects, workers off);
// the §4.7 part-1 network-off flags; Chromium's own sandbox on (never
// `--no-sandbox`, never `--blink-settings`); `--use-mock-keychain` on macOS;
// stdin /dev/null and stdout/stderr into files; the child leads its own
// process group, which is stopped and reaped at the end or at the deadline;
// success = a fresh PDF that opens and has pages.

enum HeadlessShellPDF {
    static let pack = "chrome-headless-shell"
    static let member = "chs/chrome-headless-shell"
    static let deadline: TimeInterval = 60

    /// The base flags of one platform: a pure function, so any binary can
    /// compute every platform's isolationConfigId (plan v7.11 §34.3, C3) and
    /// production (`arguments`) uses exactly the flags the id hashes.
    static func baseFlags(for platform: PackPlatform) -> [String] {
        var f = ["--headless", "--no-first-run", "--disable-gpu", "--no-pdf-header-footer"]
        if platform == .macosArm64 { f.append("--use-mock-keychain") }
        return f
    }

    /// This build's platform (macOS builds are Apple silicon only).
    static var currentPlatform: PackPlatform {
        #if os(macOS)
        return .macosArm64
        #else
        #if arch(arm64)
        return .linuxArm64
        #else
        return .linuxX64
        #endif
        #endif
    }

    static var baseFlags: [String] { baseFlags(for: currentPlatform) }

    /// §4.7 part 1, plus the probe's two (report A §5).
    static let isolationFlags = [
        "--proxy-server=127.0.0.1:9", "--proxy-bypass-list=<-loopback>",
        "--host-resolver-rules=MAP * ~NOTFOUND",
        "--webrtc-ip-handling-policy=disable_non_proxied_udp",
        "--disable-background-networking", "--disable-component-update", "--no-pings",
    ]

    /// Version of the print-copy rules (§31.3 item 2); part of the id.
    /// 2: every `<meta` candidate is checked on its own (M5a round 1).
    static let injectionFormat: Int64 = 2

    /// The admitted configuration: flags, CSP and injection rules, hashed. A
    /// change is a new configuration that the matrix and the per-generation
    /// self-test must cover again (§31.5).
    static var isolationConfigId: String { configId(base: baseFlags, isolation: isolationFlags) }

    /// The admitted configuration's id on any platform (C3 ties the committed
    /// `packs/isolation/chrome-headless-shell.json` to this).
    static func configId(for platform: PackPlatform) -> String {
        configId(base: baseFlags(for: platform), isolation: isolationFlags)
    }

    static func configId(base: [String], isolation: [String], csp: String = HTMLPrintCopy.csp) -> String {
        HTMLPDFConfigId.of(.object([
            "engine": .string(pack), "format": .int(1),
            "base": .array(base.map { .string($0) }),
            "isolation": .array(isolation.map { .string($0) }),
            "csp": .string(csp), "injection": .int(injectionFormat),
        ]))
    }

    static func arguments(input: URL, output: URL, profile: URL, isolated: Bool = true) -> [String] {
        baseFlags + ["--user-data-dir=\(profile.path)"] + (isolated ? isolationFlags : [])
            + ["--print-to-pdf=\(output.path)", input.absoluteString]
    }

    /// Nothing of Briglia's own environment is inherited (no proxy
    /// variables, no BRIGLIA_*); Linux adds the fonts pack's fontconfig.
    /// The matrix's proxy-variable case only (§4.7 part 3): variables a
    /// user's environment could carry, added to show the flags win.
    nonisolated(unsafe) static var extraEnvironmentForTesting: [String: String] = [:]

    static func environment(run: URL, fontsConf: String?) -> [String: String] {
        var env = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "TMPDIR": run.path + "/"]
        for (k, v) in extraEnvironmentForTesting { env[k] = v }
        if let lang = ProcessInfo.processInfo.environment["LANG"] { env["LANG"] = lang }
        #if os(Linux)
        if let fontsConf { env["FONTCONFIG_FILE"] = fontsConf }
        #endif
        return env
    }

    enum Outcome: Equatable {
        case pdf(pages: Int, seconds: Double)
        case timedOut
        /// The command was asked to stop: the group is gone, files removed.
        case cancelled
        /// Chromium's sandbox could not start (Linux; report B.4).
        case sandboxUnavailable(String)
        /// The dynamic linker named a missing library (Linux).
        case missingLibraries(String)
        case failed(String)
    }

    /// One render of an already prepared page into `output` (must not
    /// exist). The run folder holds the profile and the output files and is
    /// deleted afterwards.
    static func render(executable: String, page: URL, output: URL, isolated: Bool = true, fontsConf: String?,
                       part2: Bool = false, deadline: TimeInterval = HeadlessShellPDF.deadline) -> Outcome {
        guard RuntimeFS.kind(output.path) == .absent else { return .failed("the output already exists") }
        let run = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-chs-\(UUID().uuidString)", isDirectory: true)
        do { try PrivateStorage.ensureDirectory(run) } catch { return .failed("cannot create the run folder: \(error)") }
        defer { removeRunFolder(run) }
        let profile = run.appendingPathComponent("profile", isDirectory: true)
        var exe = executable
        var args = arguments(input: page, output: output, profile: profile, isolated: isolated)
        #if os(Linux)
        if part2, let unshare = LinuxNamespaces.unshare {
            args = ["--user", "--net", "--map-current-user", "--", exe] + args
            exe = unshare
        }
        #endif
        // Linux: an absolute copy of the fonts pack's fonts.conf in the run
        // folder (fontconfig 2.13.1 reads the pack's relative <dir> against
        // the current folder; M5b finding).
        let conf = fontsConf.map { PackFontsConfig.write(packConf: $0, into: run) }
        let r = GroupProcess.run(exe, args, env: environment(run: run, fontsConf: conf), cwd: run.path,
                                 deadline: deadline, outputDir: run)
        let err = String(decoding: r.stderr.suffix(4000), as: UTF8.self)
        switch r.end {
        case .notStarted(let why): return .failed("the engine did not start: \(why)")
        case .refused(let why): return .failed(why)
        case .timedOut:
            discardPartial(output)
            return .timedOut
        case .cancelled:
            discardPartial(output)
            return .cancelled
        case .exited, .signaled:
            if let pages = validPDF(output) { return .pdf(pages: pages, seconds: r.seconds) }
            discardPartial(output)
            if let c = classify(stderr: err) { return c }
            return .failed("the engine ended (\(r.end)) without a valid PDF\(err.isEmpty ? "" : ": \(err.suffix(600))")")
        }
    }

    /// Known Linux failures, from the engine's own stderr.
    static func classify(stderr: String) -> Outcome? {
        if stderr.contains("No usable sandbox") { return .sandboxUnavailable(String(stderr.suffix(400))) }
        if let r = stderr.range(of: "error while loading shared libraries: ") {
            return .missingLibraries(String(stderr[r.upperBound...].prefix(while: { $0 != ":" && $0 != "\n" })))
        }
        return nil
    }

    // MARK: The fresh-PDF check (§25.3 item 4, §31.3 item 5)

    static func validPDF(_ url: URL) -> Int? {
        guard RuntimeFS.kind(url.path) == .regular else { return nil }
        #if os(macOS)
        guard let doc = CGPDFDocument(url as CFURL), doc.numberOfPages > 0 else { return nil }
        return doc.numberOfPages
        #else
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return structuralPages(data)
        #endif
    }

    /// Linux (no CoreGraphics): a structural sanity check (§31.3 item 5;
    /// round-2 note: not a proof of a valid page tree). `%PDF-` header;
    /// `%%EOF` in the last 1 KiB; the last `startxref` offset points at
    /// `xref` or at an object; the trailer's `/Root` object names a `/Pages`
    /// object whose `/Count` is ≥ 1; and at least that many `/Type /Page`
    /// objects exist. Returns `/Count`.
    static func structuralPages(_ data: Data) -> Int? {
        let b = [UInt8](data)
        guard b.count > 16, b.starts(with: Array("%PDF-".utf8)) else { return nil }
        guard contains(Array(b.suffix(1024)), "%%EOF") else { return nil }
        guard let sx = lastIndex(b, "startxref") else { return nil }
        var i = sx + 9
        while i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D { i += 1 }
        var off = 0, digits = 0
        while i < b.count, b[i] >= 0x30, b[i] <= 0x39, digits < 12 { off = off * 10 + Int(b[i] - 0x30); i += 1; digits += 1 }
        guard digits > 0, off < sx else { return nil }
        let at = Array(b[off..<min(b.count, off + 32)])
        guard at.starts(with: Array("xref".utf8)) || objectHeader(at) != nil else { return nil }
        guard let root = reference(after: "/Root", in: b), let catalog = objectBody(root, in: b),
              let pagesRef = reference(after: "/Pages", in: catalog), let pages = objectBody(pagesRef, in: b),
              let count = integer(after: "/Count", in: pages), count >= 1 else { return nil }
        var pageObjects = 0
        for marker in ["/Type /Page", "/Type/Page"] {
            let m = Array(marker.utf8)
            var k = 0
            while k + m.count <= b.count {
                if b[k] == m[0], Array(b[k..<(k + m.count)]) == m {
                    let next = k + m.count < b.count ? b[k + m.count] : 0x20
                    if next != 0x73 && !(next >= 0x41 && next <= 0x5A) && !(next >= 0x61 && next <= 0x7A) { pageObjects += 1 }
                    k += m.count
                } else { k += 1 }
            }
        }
        return pageObjects >= count ? count : nil
    }

    static func lastIndex(_ b: [UInt8], _ s: String) -> Int? {
        let m = Array(s.utf8)
        var i = b.count - m.count
        while i >= 0 {
            if b[i] == m[0], Array(b[i..<(i + m.count)]) == m { return i }
            i -= 1
        }
        return nil
    }

    /// "N G obj" at the start of `b` → N.
    static func objectHeader(_ b: [UInt8]) -> Int? {
        let s = String(decoding: b.prefix(32), as: UTF8.self)
        let parts = s.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" })
        guard parts.count >= 3, let n = Int(parts[0]), Int(parts[1]) != nil, parts[2].hasPrefix("obj") else { return nil }
        return n
    }

    /// The object number of `<key> N G R` (the last occurrence of the key
    /// for `/Root`, which a trailer or an xref stream carries).
    static func reference(after key: String, in b: [UInt8]) -> Int? {
        guard let k = (key == "/Root" ? lastIndex(b, key) : firstIndex(b, key)) else { return nil }
        let s = String(decoding: b[(k + key.utf8.count)..<min(b.count, k + key.utf8.count + 40)], as: UTF8.self)
        let parts = s.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "/" || $0 == ">" })
        guard parts.count >= 3, let n = Int(parts[0]), Int(parts[1]) != nil, parts[2].hasPrefix("R") else { return nil }
        return n
    }

    static func firstIndex(_ b: [UInt8], _ s: String) -> Int? {
        let m = Array(s.utf8)
        var i = 0
        while i + m.count <= b.count {
            if b[i] == m[0], Array(b[i..<(i + m.count)]) == m { return i }
            i += 1
        }
        return nil
    }

    /// The bytes between "N 0 obj" and the next "endobj".
    static func objectBody(_ n: Int, in b: [UInt8]) -> [UInt8]? {
        let head = Array("\(n) 0 obj".utf8)
        var i = 0
        while i + head.count <= b.count {
            if b[i] == head[0], Array(b[i..<(i + head.count)]) == head, i == 0 || b[i - 1] == 0x0A || b[i - 1] == 0x0D || b[i - 1] == 0x20 {
                let rest = Array(b[(i + head.count)...])
                guard let end = firstIndex(rest, "endobj") else { return nil }
                return Array(rest[..<end])
            }
            i += 1
        }
        return nil
    }

    static func integer(after key: String, in b: [UInt8]) -> Int? {
        guard let k = firstIndex(b, key) else { return nil }
        var i = k + key.utf8.count
        while i < b.count, b[i] == 0x20 { i += 1 }
        var v = 0, digits = 0
        while i < b.count, b[i] >= 0x30, b[i] <= 0x39, digits < 9 { v = v * 10 + Int(b[i] - 0x30); i += 1; digits += 1 }
        return digits > 0 ? v : nil
    }

    static func contains(_ b: [UInt8], _ s: String) -> Bool {
        let m = Array(s.utf8)
        guard m.count <= b.count else { return false }
        var i = 0
        while i + m.count <= b.count {
            if b[i] == m[0], Array(b[i..<(i + m.count)]) == m { return true }
            i += 1
        }
        return false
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

    // MARK: Quarantine (§31.2): a quarantined unsigned binary would wait on
    // a Gatekeeper dialog; it is never started.

    static func isQuarantined(_ path: String) -> Bool {
        #if os(macOS)
        return getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
        #else
        return false
        #endif
    }

    // MARK: Fonts (§31.3 item 6)

    /// macOS: `@font-face` rules for the fonts pack (there is no font-dir
    /// switch); nil on Linux (fontconfig) or without the pack.
    static func fontFaceCSS(fontsDir: String?) -> String? {
        #if os(macOS)
        guard let fontsDir else { return nil }
        let faces: [(String, String, Int, String)] = [
            ("Inter-Regular.ttf", "Inter", 400, "normal"), ("Inter-Bold.ttf", "Inter", 700, "normal"),
            ("Inter-Italic.ttf", "Inter", 400, "italic"), ("Inter-BoldItalic.ttf", "Inter", 700, "italic"),
            ("SourceSerif4-Regular.ttf", "Source Serif 4", 400, "normal"), ("SourceSerif4-Bold.ttf", "Source Serif 4", 700, "normal"),
            ("SourceSerif4-It.ttf", "Source Serif 4", 400, "italic"), ("SourceSerif4-BoldIt.ttf", "Source Serif 4", 700, "italic"),
            ("DejaVuSans.ttf", "DejaVu Sans", 400, "normal"), ("DejaVuSans-Bold.ttf", "DejaVu Sans", 700, "normal"),
            ("DejaVuSans-Oblique.ttf", "DejaVu Sans", 400, "italic"), ("DejaVuSans-BoldOblique.ttf", "DejaVu Sans", 700, "italic"),
            ("DejaVuSansMono.ttf", "DejaVu Sans Mono", 400, "normal"), ("DejaVuSansMono-Bold.ttf", "DejaVu Sans Mono", 700, "normal"),
            ("DejaVuSerif.ttf", "DejaVu Serif", 400, "normal"), ("DejaVuSerif-Bold.ttf", "DejaVu Serif", 700, "normal"),
        ]
        var css = ""
        for (file, family, weight, style) in faces {
            let path = fontsDir + "/" + file
            guard RuntimeFS.kind(path) == .regular else { continue }
            css += "@font-face{font-family:\"\(family)\";src:url(\"\(URL(fileURLWithPath: path).absoluteString)\");font-weight:\(weight);font-style:\(style)}"
        }
        return css.isEmpty ? nil : css
        #else
        return nil
        #endif
    }

    // MARK: One print through the print copy

    enum Print: Equatable {
        case done(Outcome)
        case refused(HTMLPrintCopy.Refusal)
        case folderNotWritable(String)
        case inputUnreadable(String)
    }

    /// `isolated`: the production configuration (print copy with the CSP +
    /// the network-off flags). The control (`false`) prints the page as it
    /// is, flags off (isolation self-tests and the matrix only).
    static func printPage(executable: String, input: URL, output: URL, paper: String, fontsDir: String?, fontsConf: String?,
                          isolated: Bool = true, part2: Bool = false, deadline: TimeInterval = HeadlessShellPDF.deadline) -> Print {
        guard isolated else {
            return .done(render(executable: executable, page: input, output: output, isolated: false, fontsConf: fontsConf, part2: false, deadline: deadline))
        }
        guard let original = FileManager.default.contents(atPath: input.path) else { return .inputUnreadable(input.path) }
        let bytes: Data
        switch HTMLPrintCopy.prepare(original, paper: paper, fontFaceCSS: fontFaceCSS(fontsDir: fontsDir)) {
        case .failure(let why): return .refused(why)
        case .success(let d): bytes = d
        }
        HTMLPrintCopy.sweepStale(in: input.deletingLastPathComponent())
        let copy: URL
        do { copy = try HTMLPrintCopy.create(next: input, bytes: bytes) } catch { return .folderNotWritable("\(error)") }
        defer { if RuntimeFS.kind(copy.path) == .regular { unlink(copy.path) } }
        PackSeams.pause("chs-print-copy")
        return .done(render(executable: executable, page: copy, output: output, isolated: true, fontsConf: fontsConf, part2: part2, deadline: deadline))
    }
}

#if os(Linux)
/// §4.7 part 2 on Linux: `unshare --user --net --map-current-user`, used
/// where it works as extra defence only (§31.3 item 3). Probed once per
/// process with `/bin/true`.
enum LinuxNamespaces {
    static let unshare: String? = {
        for p in ["/usr/bin/unshare", "/bin/unshare"] where RuntimeFS.kind(p) == .regular {
            let tmp = FileManager.default.temporaryDirectory
            let r = GroupProcess.run(p, ["--user", "--net", "--map-current-user", "--", "/bin/true"], env: ["PATH": "/usr/bin:/bin"],
                                     cwd: tmp.path, deadline: 5, outputDir: tmp)
            return r.end == .exited(0) ? p : nil
        }
        return nil
    }()
}
#endif
