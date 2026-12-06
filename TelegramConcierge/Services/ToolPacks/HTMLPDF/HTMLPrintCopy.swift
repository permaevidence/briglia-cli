import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The print copy (plan §31.3 item 2)
//
// Briglia never prints the user's file directly. It writes a copy next to it
// (same folder: relative paths and same-document links behave as in the
// original) with, before any content of the page:
// - a Content-Security-Policy that turns every script off (the WebRTC leak
//   of the M5a probe needs script; `--blink-settings=scriptEnabled=false` is
//   forbidden: the headless shell then exits 0 without writing a PDF) and
//   blocks frames and objects (a framed document would not inherit it);
// - the default paper size (an author `@page size` later in the page wins);
// - on macOS, `@font-face` rules for the fonts pack (no font-dir switch).
// A page that can navigate itself without script (`<meta http-equiv>` other
// than a short list of harmless values, e.g. refresh) is refused, because
// the new document would run without the policy.

enum HTMLPrintCopy {
    static let csp = "script-src 'none'; object-src 'none'; frame-src 'none'; child-src 'none'; worker-src 'none'"
    /// `<meta http-equiv>` values that cannot navigate or load anything.
    static let harmlessHttpEquiv: Set<String> = ["content-type", "content-language", "x-ua-compatible",
                                                 "content-security-policy", "default-style"]
    /// WHATWG labels of UTF-8.
    static let utf8Labels: Set<String> = ["utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8"]
    /// Hidden name prefix of print copies (the stale-copy sweep looks for it).
    static let prefix = ".briglia-print-"
    static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    enum Refusal: String, Error, Equatable {
        case metaRefresh = "meta_refresh", encoding
        /// `<meta` candidates whose tags together would take more than
        /// `parseBudget` bytes of tokenizing (fail closed; round-2 review).
        case metaTooComplex = "meta_too_complex"
        /// The command was asked to stop while the page was being checked.
        case cancelled
    }

    /// Total bytes the attribute tokenizer may walk over all `<meta`
    /// candidates of one page: real pages need a few hundred; a page of
    /// overlapping candidates (each running to the same far `>`) is refused
    /// instead of costing quadratic time (round-2 review, P2).
    static let parseBudget = 1 << 20

    /// The bytes of the print copy, or why the page is refused (§31.3 item 2):
    /// strict UTF-8 in, a UTF-8 BOM out (it wins over every declaration and
    /// over sniffing), the block injected where HTML's tokenizer would put
    /// it in the head.
    static func prepare(_ original: Data, paper: String, fontFaceCSS: String?) -> Result<Data, Refusal> {
        var b = [UInt8](original)
        if b.starts(with: utf8BOM) { b.removeFirst(3) }
        if let r = check(b) { return .failure(r) }
        let at = insertionOffset(b)
        var block = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">"
        block += "<style>@page { size: \(paper == "letter" ? "Letter" : "A4") }</style>"
        if let fontFaceCSS, !fontFaceCSS.isEmpty { block += "<style>\(fontFaceCSS)</style>" }
        var out = Data(utf8BOM)
        out.append(contentsOf: b[0..<at])
        out.append(Data(block.utf8))
        out.append(contentsOf: b[at...])
        return .success(out)
    }

    /// The request-level content rules, for every engine and every pack
    /// state (§31.4: checked before the engine is chosen; round-1 review,
    /// P2): strict UTF-8, no NUL, no other declared encoding, no navigating
    /// `<meta http-equiv>`.
    static func check(_ b: [UInt8]) -> Refusal? {
        guard !b.contains(0), String(bytes: b, encoding: .utf8) != nil else { return .encoding }
        let scan = metaTags(b)
        if scan.cancelled { return .cancelled }
        if scan.exhausted { return .metaTooComplex }
        for t in scan.tags {
            if let r = refusal(t) { return r }
        }
        return nil
    }

    static func check(_ data: Data) -> Refusal? {
        var b = [UInt8](data)
        if b.starts(with: utf8BOM) { b.removeFirst(3) }
        return check(b)
    }

    /// Why one `<meta>` tag is refused, if it is.
    static func refusal(_ t: MetaTag) -> Refusal? {
        if let v = t.attributes["http-equiv"] {
            if v.contains("&") { return .metaRefresh }
            let norm = trimHTMLSpace(v).lowercased()
            if !harmlessHttpEquiv.contains(norm) { return .metaRefresh }
            if norm == "content-type", let content = t.attributes["content"] {
                if content.contains("&") { return .encoding }
                if let label = charsetInContent(content), !utf8Labels.contains(label) { return .encoding }
            }
        }
        if let cs = t.attributes["charset"] {
            if cs.contains("&") { return .encoding }
            if !utf8Labels.contains(trimHTMLSpace(cs).lowercased()) { return .encoding }
        }
        return nil
    }

    static func isHTMLSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0C || c == 0x0D }

    static func trimHTMLSpace(_ s: String) -> String {
        String(s.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{0C}" })
            .reversed().drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{0C}" }).reversed())
    }

    /// HTML's "extracting a character encoding from a meta element".
    static func charsetInContent(_ content: String) -> String? {
        let b = Array(content.utf8)
        var i = 0
        while i + 7 <= b.count {
            guard Array(b[i..<(i + 7)]).map(lowerASCII) == Array("charset".utf8) else { i += 1; continue }
            var j = i + 7
            while j < b.count, isHTMLSpace(b[j]) { j += 1 }
            guard j < b.count, b[j] == 0x3D else { i += 7; continue }
            j += 1
            while j < b.count, isHTMLSpace(b[j]) { j += 1 }
            guard j < b.count else { return nil }
            if b[j] == 0x22 || b[j] == 0x27 {
                let q = b[j]
                guard let end = b[(j + 1)...].firstIndex(of: q) else { return nil }
                return String(decoding: b[(j + 1)..<end], as: UTF8.self).lowercased()
            }
            var k = j
            while k < b.count, !isHTMLSpace(b[k]), b[k] != 0x3B { k += 1 }
            return String(decoding: b[j..<k], as: UTF8.self).lowercased()
        }
        return nil
    }

    // MARK: Tokenizer pieces (HTML Living Standard §13.2.5)

    /// Where the block goes: after leading whitespace, comments, bogus
    /// comments and the doctype; with nothing to skip, at the start.
    static func insertionOffset(_ b: [UInt8]) -> Int {
        var i = 0
        func at(_ j: Int, _ s: String) -> Bool {
            let u = Array(s.utf8)
            guard j + u.count <= b.count else { return false }
            for k in 0..<u.count where lowerASCII(b[j + k]) != u[k] { return false }
            return true
        }
        while true {
            var j = i
            while j < b.count, isHTMLSpace(b[j]) { j += 1 }
            guard j < b.count, b[j] == 0x3C else { return i }                  // "<"
            if at(j, "<!--") {
                guard let end = commentEnd(b, from: j + 4) else { return i }
                i = end
            } else if at(j, "<!doctype") || at(j, "<?") || (at(j, "<!") && !at(j, "<!--")) {
                guard let gt = b[j...].firstIndex(of: 0x3E) else { return i }    // the first ">" ends all three
                i = gt + 1
            } else {
                return i
            }
        }
    }

    /// The index just after a comment whose data starts at `k` (after
    /// `<!--`), following the comment states exactly; nil at end of input.
    static func commentEnd(_ b: [UInt8], from k: Int) -> Int? {
        enum S { case start, startDash, comment, endDash, end, endBang }
        var s = S.start
        var i = k
        while i < b.count {
            let c = b[i]
            switch s {
            case .start:
                if c == 0x2D { s = .startDash } else if c == 0x3E { return i + 1 } else { s = .comment; continue }
            case .startDash:
                if c == 0x2D { s = .end } else if c == 0x3E { return i + 1 } else { s = .comment; continue }
            case .comment:
                if c == 0x2D { s = .endDash }
            case .endDash:
                if c == 0x2D { s = .end } else { s = .comment; continue }
            case .end:
                if c == 0x3E { return i + 1 } else if c == 0x21 { s = .endBang } else if c != 0x2D { s = .comment; continue }
            case .endBang:
                if c == 0x2D { s = .endDash } else if c == 0x3E { return i + 1 } else { s = .comment; continue }
            }
            i += 1
        }
        return nil
    }

    static func lowerASCII(_ c: UInt8) -> UInt8 { (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c }

    struct MetaTag: Equatable {
        /// Lower-cased names; the first occurrence of a name wins, as in HTML.
        var attributes: [String: String]
    }

    struct MetaScan { var tags: [MetaTag]; var exhausted: Bool; var cancelled: Bool }

    /// Every `<meta` start tag anywhere in the text (also inside comments,
    /// scripts or attribute text: a false refusal is accepted, a missed tag
    /// is not), its attributes tokenized as HTML does. Linear in the input
    /// plus at most `parseBudget` tokenizer steps; checks for cancellation
    /// every MiB.
    static func metaTags(_ b: [UInt8], budget: Int = parseBudget) -> MetaScan {
        var tags: [MetaTag] = []
        var left = budget
        var i = 0
        let n = b.count
        while i + 5 <= n {
            if i & 0xFFFFF == 0, i > 0, GroupProcess.cancelRequested { return MetaScan(tags: tags, exhausted: false, cancelled: true) }
            if b[i] == 0x3C, lowerASCII(b[i + 1]) == 0x6D, lowerASCII(b[i + 2]) == 0x65, lowerASCII(b[i + 3]) == 0x74, lowerASCII(b[i + 4]) == 0x61 {
                let k = i + 5
                if k >= n || isHTMLSpace(b[k]) || b[k] == 0x2F || b[k] == 0x3E {
                    // Every `<meta` start is examined on its own: a false
                    // candidate (in a comment, script or style text) must
                    // never hide a real tag inside its quoted "value"
                    // (round-1 review, P1).
                    let (attrs, end) = attributes(b, from: k, limit: left)
                    guard let end else { return MetaScan(tags: tags, exhausted: true, cancelled: false) }
                    left -= end - k
                    tags.append(MetaTag(attributes: attrs))
                }
            }
            i += 1
        }
        return MetaScan(tags: tags, exhausted: false, cancelled: false)
    }

    /// The tokenizer from "before attribute name" to the end of the tag.
    /// Returns the attributes and the index after the tag, or a nil index
    /// when the tag would run past `limit` bytes (the caller refuses).
    static func attributes(_ b: [UInt8], from start: Int, limit: Int = .max) -> ([String: String], Int?) {
        var attrs: [String: String] = [:]
        let end = limit >= b.count - start ? b.count : start + limit
        var i = start
        func add(_ name: [UInt8], _ value: [UInt8]) {
            let n = String(decoding: name.map(lowerASCII), as: UTF8.self)
            if !n.isEmpty, attrs[n] == nil { attrs[n] = String(decoding: value, as: UTF8.self) }
        }
        while i < end {
            // before attribute name
            while i < end, isHTMLSpace(b[i]) { i += 1 }
            guard i < end else { break }
            if b[i] == 0x3E { return (attrs, i + 1) }
            if b[i] == 0x2F { i += 1; continue }                                // self-closing start tag
            // attribute name ("=" first is part of the name)
            var name: [UInt8] = [b[i]]
            i += 1
            while i < end, !isHTMLSpace(b[i]), b[i] != 0x2F, b[i] != 0x3E, b[i] != 0x3D { name.append(b[i]); i += 1 }
            // after attribute name
            while i < end, isHTMLSpace(b[i]) { i += 1 }
            guard i < end, b[i] == 0x3D else { add(name, []); continue }
            i += 1
            // before attribute value
            while i < end, isHTMLSpace(b[i]) { i += 1 }
            guard i < end else { add(name, []); break }
            if b[i] == 0x3E { add(name, []); return (attrs, i + 1) }
            var value: [UInt8] = []
            if b[i] == 0x22 || b[i] == 0x27 {
                let q = b[i]
                i += 1
                while i < end, b[i] != q { value.append(b[i]); i += 1 }
                i += 1                                                          // past the quote (or the end)
            } else {
                while i < end, !isHTMLSpace(b[i]), b[i] != 0x3E { value.append(b[i]); i += 1 }
            }
            add(name, value)
        }
        // Ran out: at the end of the input the tag simply ends there (HTML
        // drops it, the attributes seen are still judged); at the budget it
        // is refused by the caller.
        return (attrs, end < b.count ? nil : b.count)
    }

    // MARK: The file next to the input

    /// `.briglia-print-<pid>-<start>-<uuid>.html` in the input's folder,
    /// created exclusively (never through a link), mode 0600.
    static func create(next input: URL, bytes: Data) throws -> URL {
        let folder = input.deletingLastPathComponent()
        let name = "\(prefix)\(getpid())-\(ProcessStart.token(getpid()) ?? "0")-\(UUID().uuidString).html"
        let url = folder.appendingPathComponent(name)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PackStoreError("\(folder.path): \(String(cString: strerror(errno)))") }
        var ok = bytes.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
        ok = close(fd) == 0 && ok
        guard ok else { unlink(url.path); throw PackStoreError("writing \(url.path) failed") }
        return url
    }

    /// Print copies in `folder` whose recorded process no longer exists (a
    /// crash) are deleted; a copy of a live process is never touched.
    static func sweepStale(in folder: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".html") {
            let parts = name.dropFirst(prefix.count).split(separator: "-", maxSplits: 2)
            guard parts.count == 3, let pid = Int32(parts[0]) else { continue }
            let alive = kill(pid, 0) == 0 || errno == EPERM
            if alive, ProcessStart.token(pid) == String(parts[1]) { continue }
            let path = folder.appendingPathComponent(name).path
            if RuntimeFS.kind(path) == .regular { unlink(path) }
        }
    }
}

/// A process's start time as a short token (pid reuse check).
enum ProcessStart {
    static func token(_ pid: Int32) -> String? { RuntimeProcessIdentity.startTime(pid: pid).map { String($0) } }
}
