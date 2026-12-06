import Foundation
#if os(macOS)
import CoreGraphics
#endif

// MARK: - Checks of a conversion's output (plan §32.5)

enum OfficePDF {
    /// Pages of a PDF that opens: CoreGraphics on macOS; on Linux the
    /// structural check (a sanity check, not a parser; the skills' audit
    /// opens the PDF with pypdfium2).
    static func pages(_ url: URL) -> Int? {
        #if os(macOS)
        guard RuntimeFS.kind(url.path) == .regular, let doc = CGPDFDocument(url as CFURL), doc.numberOfPages > 0 else { return nil }
        return doc.numberOfPages
        #else
        guard let d = FileManager.default.contents(atPath: url.path) else { return nil }
        return structuralPages(d)
        #endif
    }

    /// `%PDF-` first, `%%EOF` in the last KiB, cross-reference data present,
    /// and the number of `/Type /Page` objects (not `/Pages`); nil when any
    /// part is missing or no page object exists.
    static func structuralPages(_ d: Data) -> Int? {
        guard d.count > 16, d.starts(with: Data("%PDF-".utf8)) else { return nil }
        let tail = d.suffix(1024)
        guard tail.range(of: Data("%%EOF".utf8)) != nil else { return nil }
        let text = String(decoding: d, as: UTF8.self)
        guard text.contains("xref") || text.contains("/XRef") else { return nil }
        let n = text.matches(#"/Type\s*/Page(?![a-zA-Z])"#)
        return n > 0 ? n : nil
    }

    /// The PDF really embeds a font of `family`: a font descriptor whose
    /// /FontName is `family…` (or a subset `ABCDEF+family…`) and whose
    /// /FontFile, /FontFile2 or /FontFile3 names an object that is a
    /// non-empty stream. A font named but not embedded does not count (Codex
    /// implementation review r4). Descriptors inside compressed object
    /// streams are not read, so such a file does not count either: the
    /// self-test then fails rather than vouching blindly.
    static func embedsFont(_ d: Data, family: String) -> Bool {
        let text = String(data: d, encoding: .isoLatin1) ?? ""
        let ns = text as NSString
        guard let objRE = try? NSRegularExpression(pattern: #"(?<![0-9])(\d+)\s+(\d+)\s+obj\b(.*?)\bendobj"#, options: [.dotMatchesLineSeparators]) else { return false }
        var bodies: [String: String] = [:]
        for m in objRE.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            bodies["\(ns.substring(with: m.range(at: 1))) \(ns.substring(with: m.range(at: 2)))"] = ns.substring(with: m.range(at: 3))
        }
        let fam = NSRegularExpression.escapedPattern(for: family)
        guard let nameRE = try? NSRegularExpression(pattern: #"/FontName\s*/(?:[A-Z]{6}\+)?"# + fam + #"(?:-[^\s/<>\[\]()]*)?(?![^\s/<>\[\]()])"#),
              let fileRE = try? NSRegularExpression(pattern: #"/FontFile[23]?\s+(\d+)\s+(\d+)\s+R"#),
              let typeRE = try? NSRegularExpression(pattern: #"/Type\s*/FontDescriptor\b"#) else { return false }
        for body in bodies.values {
            let b = body as NSString, r = NSRange(location: 0, length: b.length)
            guard typeRE.firstMatch(in: body, range: r) != nil, nameRE.firstMatch(in: body, range: r) != nil,
                  let f = fileRE.firstMatch(in: body, range: r) else { continue }
            let key = "\(b.substring(with: f.range(at: 1))) \(b.substring(with: f.range(at: 2)))"
            if let stream = bodies[key], streamBytes(stream) > 0 { return true }
        }
        return false
    }

    /// Bytes between `stream` and `endstream` in an object body (0 when
    /// it is not a stream).
    static func streamBytes(_ body: String) -> Int {
        guard let s = body.range(of: "stream"), let e = body.range(of: "endstream", options: .backwards), s.upperBound <= e.lowerBound else { return 0 }
        var start = s.upperBound
        if body[start...].hasPrefix("\r\n") { start = body.index(start, offsetBy: 2) } else if body[start...].hasPrefix("\n") { start = body.index(after: start) }
        guard start <= e.lowerBound else { return 0 }
        return body[start..<e.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).utf16.count
    }

    /// ZIP-based formats (OOXML, ODF) start with a local file header.
    static let zipFormats: Set<String> = ["docx", "xlsx", "pptx", "odt", "ods", "odp"]

    /// nil when `data` looks like `format`; otherwise why not.
    static func formatProblem(_ data: Data, format: String) -> String? {
        guard !data.isEmpty else { return "the output is empty" }
        if format == "pdf" { return data.starts(with: Data("%PDF-".utf8)) ? nil : "the output is not a PDF" }
        if zipFormats.contains(format) { return data.starts(with: Data([0x50, 0x4b, 0x03, 0x04])) ? nil : "the output is not a \(format) file" }
        return nil
    }
}

private extension String {
    func matches(_ pattern: String) -> Int {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return re.numberOfMatches(in: self, range: NSRange(startIndex..., in: self))
    }
}
