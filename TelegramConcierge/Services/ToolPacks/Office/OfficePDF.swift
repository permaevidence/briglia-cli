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

    /// The PDF embeds a font of `family` (a subset `ABCDEF+Inter-Regular`
    /// or the full `/Inter-Regular` name).
    static func embedsFont(_ d: Data, family: String) -> Bool {
        let text = String(decoding: d, as: UTF8.self)
        return text.contains("+\(family)") || text.contains("/FontName /\(family)") || text.contains("/FontName/\(family)")
            || text.contains("/BaseFont /\(family)") || text.contains("/BaseFont/\(family)")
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
