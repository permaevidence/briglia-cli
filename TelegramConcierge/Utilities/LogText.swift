import Foundation

/// What a log line says in place of something a person wrote, said, sent or
/// received. A log can outlive the assistant and a wipe, because the system's
/// journal and the Mac app's own log aren't Briglia's to clear.
/// `scripts/private_log_scan.py` looks at every line that is printed.
enum LogText {
    static func size(_ text: String) -> String { "\(text.count) characters" }

    /// The kind of a file, not its name.
    static func kind(_ fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return (1...5).contains(ext.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? "\(ext) file" : "file"
    }

    /// The site, not the page.
    static func site(_ address: String) -> String { URL(string: address)?.host ?? "unknown" }

    /// Why something failed. A provider that refuses a request may quote the
    /// message in its answer, and the system names the file.
    static func reason(_ error: Error) -> String {
        if let text = (error as? LocalizedError)?.errorDescription { return reason(text) }
        return reason(error is CustomNSError || type(of: error) is NSError.Type ? error.localizedDescription : "\(error)")
    }

    /// For an error whose text names a file with a name somebody chose.
    static func code(_ error: Error) -> String { "\((error as NSError).domain) \((error as NSError).code)" }

    static func reason(_ text: String) -> String {
        let line = String(text.prefix(4_000)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var out = "", rest = line.startIndex
        for match in quoted.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let range = Range(match.range, in: line) else { continue }
            // One or two words are the name of a setting or a type.
            guard line[range].first == "“" || line[range].filter({ $0 == " " }).count > 1 else { continue }
            out += String(line[rest..<range.lowerBound]) + "“…”"
            rest = range.upperBound
        }
        out += String(line[rest...])
        return out.count > 200 ? String(out.prefix(200)) + "…" : out
    }

    /// Text in quotation marks, also when its end is cut off, but not the
    /// reason itself in an answer like {"message": "…"}.
    private static let quoted = try! NSRegularExpression(pattern:
        #"(?<!(?:message|msg|detail|error|reason)["'] ?: ?)(?<!Description: )(?<![\p{L}\p{N}])"#
        + #"(?:"[^"]*(?:"|$)|“[^”]*(?:”|$)|'(?:[^']|(?<=\p{L})'(?=\p{L}))*(?:'|$))"#)
}
