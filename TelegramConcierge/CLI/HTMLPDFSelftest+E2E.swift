import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if os(macOS)
import PDFKit
import Security
#endif

// MARK: - With the real pinned engine (plan §31.9 "Real pack, e2e")
//
// The gate installs `chrome-headless-shell` into the child's private store
// (`--e2e-store`) first. Prints real pages, runs the full local matrix, and on
// macOS compares the side-effect locations of the real home before and after
// (read only: LaunchServices dump, attribute-only keychain query, preference
// and Application Support listings, Launch Agents; no `security`, no sfltool).

extension HTMLPDFHarness {
    func runE2E() {
        print("\n— e2e (real pack)")
        defer { PacksFixture.forceRemove(base) }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        #if os(macOS)
        let before = SideEffects.snapshot()
        #endif
        let (state, lease) = HTMLPDFRender.packFacts(askOwner: false)
        defer { lease?.release() }
        guard case .ready(let e) = state else { check("HE1", "the installed pack is admitted (isolation self-test passed)", false, "\(state)"); return }
        check("HE1", "the installed pack is admitted after its isolation self-test, and the pass is recorded",
              HTMLPDFIsolationSelfTest.cached(e) != nil, e.executable)
        let dir = base.appendingPathComponent("work", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let page = dir.appendingPathComponent("report.html")
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>t</title>
        <style>@page { margin: 20mm; @bottom-center { content: "Page " counter(page) " of " counter(pages) } }
        body { font-family: Inter } .b { break-before: page }</style></head>
        <body><h1 id="top">Sentinel ALPHA-7731 – àèì €</h1>
        <p><a href="#part">fragment</a> <a href="report.html#part">by name</a> <a href="file:///tmp/other.html">absolute</a></p>
        <p id="js">STATIC</p><script>document.getElementById("js").textContent = "JSRAN"</script>
        <p class="b" id="part">Second page</p></body></html>
        """
        try? Data(html.utf8).write(to: page)
        let a4 = dir.appendingPathComponent("a4.pdf")
        let r = HTMLPDFRender.render(input: page, output: a4, paper: "a4")
        check("HE2", "a real print: engine, version, two pages", r.ok && r.engine == HeadlessShellPDF.pack && r.engineVersion == e.version && r.pages == 2, "\(r)")
        let bytes = FileManager.default.contents(atPath: a4.path) ?? Data()
        // A subset font named after Inter (`/BaseFont /ABCDEF+Inter…`): the
        // pack's font was found and embedded, not a system substitute.
        let fontNames = baseFonts(bytes)
        check("HE3", "the pack's Inter is the embedded font (fonts pack: absolute fontconfig on Linux, injected @font-face on macOS)",
              fontNames.contains { $0.contains("+Inter") }, "embedded: \(fontNames)")
        let letter = dir.appendingPathComponent("letter.pdf")
        let rl = HTMLPDFRender.render(input: page, output: letter, paper: "letter")
        let lb = [UInt8](FileManager.default.contents(atPath: letter.path) ?? Data())
        check("HE4", "Letter when asked, A4 by default (MediaBox)",
              rl.ok && HeadlessShellPDF.contains(lb, "/MediaBox [0 0 612 792]") && HeadlessShellPDF.contains([UInt8](bytes), "/MediaBox [0 0 594.95996 841.91998]"), "")
        let copies = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasPrefix(".briglia-print-") } ?? ["?"]
        check("HE5", "no print copy is left next to the input", copies.isEmpty, "\(copies)")
        let trick = dir.appendingPathComponent("trick.html")
        try? Data("<!doctype html><!-- <meta x=\" -->\n<meta http-equiv=refresh content='0;url=next.html'>\n\"><p>first</p>".utf8).write(to: trick)
        try? Data("<!doctype html><p id=n>NEXT</p><script>document.getElementById('n').textContent='SCRIPT-RAN'</script>".utf8).write(to: dir.appendingPathComponent("next.html"))
        let tr = HTMLPDFRender.render(input: trick, output: dir.appendingPathComponent("trick.pdf"), paper: "a4")
        check("HE12", "a refresh hidden behind a false <meta candidate in a comment is refused before any engine runs",
              tr.error == "bad_request" && tr.cause == "meta_refresh" && RuntimeFS.kind(dir.appendingPathComponent("trick.pdf").path) == .absent, "\(tr)")
        #if os(macOS)
        if let doc = PDFDocument(url: a4) {
            let text = doc.string ?? ""
            check("HE6", "@page margin boxes and counters print; page JavaScript does not run",
                  text.contains("Page 1 of 2") && text.contains("Page 2 of 2") && text.contains("STATIC") && !text.contains("JSRAN") && text.contains("ALPHA-7731"), text)
            var internalLinks = 0, external: [String] = []
            for i in 0..<doc.pageCount {
                for ann in doc.page(at: i)?.annotations ?? [] where ann.type == "Link" {
                    if let u = ann.url { external.append(u.absoluteString) } else if ann.destination != nil || ann.action is PDFActionGoTo { internalLinks += 1 }
                }
            }
            check("HE7", "links: the fragment-only link is internal; the by-name and absolute file links point to their files (disclosed)",
                  internalLinks >= 1 && external.contains { $0.hasSuffix("/report.html#part") } && external.contains("file:///tmp/other.html"), "internal \(internalLinks) external \(external)")
        } else { check("HE6", "the PDF opens with PDFKit", false) }
        #else
        check("HE6", "Linux: the structural check counts both pages of the real PDF", HeadlessShellPDF.structuralPages(bytes) == 2)
        check("HE7", "links: an external file link annotation exists (/URI) and an internal one (/Dest or GoTo)",
              HeadlessShellPDF.contains([UInt8](bytes), "/URI (file:///tmp/other.html)")
              && (HeadlessShellPDF.contains([UInt8](bytes), "/Dest") || HeadlessShellPDF.contains([UInt8](bytes), "/GoTo")), "")
        #endif
        // The full local matrix (§31.5): every control fires, production silent.
        let platform = PackPinTable.compiled.platform?.rawValue ?? "?"
        let m = HTMLPDFMatrix.run(e, platform: platform, settle: 1.0, log: { print("    \($0)") })
        let bad = m.cases.filter { !HTMLPDFMatrix.accepted($0.verdict) }
        check("HE8", "the full matrix passes on every own address (\(Set(m.cases.map(\.destination)).count) destinations, \(m.cases.count) rows); the record names the pinned artifact and the runner",
              m.passed && m.artifactSha256.count == 64 && m.pinDigest == e.digest && m.runner["briglia"] != nil,
              bad.map { "\($0.destination) \($0.name): \($0.verdict)" }.joined(separator: "; "))
        if let out = ProcessInfo.processInfo.environment["HTMLPDF_E2E_MATRIX_OUT"] {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
            try? enc.encode(m).write(to: URL(fileURLWithPath: out))
        }
        check("HE9", "no engine process is left behind", enginesLeft(e.executable) == 0)
        #if os(macOS)
        // A quarantined generation is never started (§31.2): mark the real
        // member, ask for facts, then restore.
        var st = stat()
        _ = stat(e.executable, &st)
        chmod(e.executable, (st.st_mode | 0o200) & 0o7777)          // the payload is read-only
        let marked = setxattr(e.executable, "com.apple.quarantine", "0081;00000000;briglia-selftest;", 33, 0, 0) == 0
        let (q, ql) = HTMLPDFRender.packFacts(askOwner: false)
        ql?.release()
        removexattr(e.executable, "com.apple.quarantine", 0)
        chmod(e.executable, st.st_mode & 0o7777)
        check("HE10a", "the test could mark the member quarantined", marked)
        if case .unusable(_, let f) = q { check("HE10", "a quarantined generation is reported (quarantined) and not used", f.cause == "quarantined") }
        else { check("HE10", "a quarantined generation is not used", false, "\(q)") }
        let after = SideEffects.snapshot()
        for (k, v) in before.diff(after) { check("HE11", "macOS side effects unchanged: \(k)", false, v) }
        if before.diff(after).isEmpty { check("HE11", "macOS side effects unchanged: LaunchServices, keychain, com.google.* preferences, Application Support/Google, Launch Agents", true) }
        #endif
    }

    /// Every `/BaseFont /Name` in a PDF (font dictionaries are not compressed
    /// in Chromium's output).
    func baseFonts(_ data: Data) -> [String] {
        let text = String(decoding: data, as: UTF8.self)
        var out: [String] = []
        var rest = text[...]
        while let r = rest.range(of: "/BaseFont /") {
            out.append(String(rest[r.upperBound...].prefix(while: { !" /\n\r>".contains($0) })))
            rest = rest[r.upperBound...]
        }
        return Array(Set(out)).sorted()
    }

    func enginesLeft(_ exe: String) -> Int {
        #if os(Linux)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        return names.compactMap { Int32($0) }.filter {
            ((try? String(contentsOfFile: "/proc/\($0)/cmdline", encoding: .utf8)) ?? "").hasPrefix(exe)
        }.count
        #else
        let r = GroupProcess.run("/bin/ps", ["-axo", "command="], env: ["PATH": "/usr/bin:/bin"], cwd: base.path, deadline: 10, outputDir: base)
        return String(decoding: r.stdout, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix(exe) }.count
        #endif
    }
}

#if os(macOS)
/// Read-only snapshots of the places a private Chrome would touch (§31.3 item 7).
struct SideEffects {
    var items: [String: String]

    static func home() -> String {
        if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { return String(cString: d) }
        return NSHomeDirectory()
    }

    static func snapshot() -> SideEffects {
        let h = home()
        var items: [String: String] = [:]
        items["LaunchServices entries under the pack store"] = "\(lsregisterHits())"
        items["keychain items named Chrome/Chromium"] = keychainChromeItems()
        items["com.google.* preferences"] = listing(h + "/Library/Preferences", prefix: "com.google.")
        items["Application Support/Google"] = tree(h + "/Library/Application Support/Google")
        items["Launch Agents"] = listing(h + "/Library/LaunchAgents", prefix: "")
        return SideEffects(items: items)
    }

    func diff(_ other: SideEffects) -> [(String, String)] {
        items.keys.sorted().compactMap { k in items[k] == other.items[k] ? nil : (k, "before \(items[k] ?? "-") after \(other.items[k] ?? "-")") }
    }

    static func lsregisterHits() -> Int {
        let ls = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        let tmp = FileManager.default.temporaryDirectory
        let r = GroupProcess.run(ls, ["-dump"], env: ["PATH": "/usr/bin:/bin"], cwd: tmp.path, deadline: 60, outputDir: tmp)
        let root = PackStorePaths.root.path
        return String(decoding: r.stdout, as: UTF8.self).components(separatedBy: root).count - 1
    }

    /// Attribute-only query (no data, no ACL prompt).
    static func keychainChromeItems() -> String {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecMatchLimit as String: kSecMatchLimitAll,
                                kSecReturnAttributes as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let rows = out as? [[String: Any]] else { return "none" }
        return rows.compactMap { a -> String? in
            let label = (a[kSecAttrLabel as String] as? String) ?? (a[kSecAttrService as String] as? String) ?? ""
            guard label.contains("Chrom") else { return nil }
            return "\(label)@\((a[kSecAttrModificationDate as String] as? Date)?.timeIntervalSince1970 ?? 0)"
        }.sorted().joined(separator: ",")
    }

    static func listing(_ dir: String, prefix: String) -> String {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix(prefix) }.sorted().map { name in
            var st = stat()
            _ = lstat(dir + "/" + name, &st)
            return "\(name)@\(st.st_mtimespec.tv_sec)"
        }.joined(separator: ",")
    }

    static func tree(_ dir: String) -> String {
        var rows: [String] = []
        _ = try? PackFS.walk(dir) { p, st in rows.append("\(p.dropFirst(dir.count))@\(st.st_mtimespec.tv_sec)@\(st.st_size)") }
        return rows.sorted().joined(separator: ",")
    }
}
#endif
