import Foundation

struct DiscoveryPreview {
    private let redactor: BashTools.SecretRedactor
    private let overlap: Int
    static let unavailable = "[preview unavailable]"

    init(redactor: BashTools.SecretRedactor) {
        self.redactor = redactor
        // Use the same injected or production replacements, without keeping
        // a second copy of the secrets or assuming a fixed token length.
        var longest = 0
        _ = redactor.transformingSecrets { value in
            longest = max(longest, value.utf8.count)
            return ""
        }
        overlap = longest
    }

    /// The caller supplies the first hit in the original line. Take a bounded
    /// working window around it, then redact before choosing either cut.
    func text(_ line: Substring, hit: Range<String.Index>?) -> String {
        let cap = DiscoveryTools.maxLineLength
        let start = hit?.lowerBound ?? line.startIndex
        let end = hit?.upperBound ?? start
        let reach = cap + min(overlap, 8192)
        let left = line.index(start, offsetBy: -reach, limitedBy: line.startIndex) ?? line.startIndex
        let right = line.index(start, offsetBy: reach, limitedBy: line.endIndex) ?? line.endIndex
        let window = line[left..<right]
        guard window.utf8.count <= 32 * 1024, overlap <= 8192 else { return Self.unavailable }

        // If a working-window edge bisects a secret, do not release even a
        // fragment. Inspection extends in both directions across that edge.
        func safe(_ edge: String.Index) -> Bool {
            if overlap == 0 || edge == line.startIndex || edge == line.endIndex { return true }
            let low = line.index(edge, offsetBy: -overlap, limitedBy: line.startIndex) ?? line.startIndex
            let high = line.index(edge, offsetBy: overlap, limitedBy: line.endIndex) ?? line.endIndex
            guard line[low..<high].utf8.count <= 64 * 1024 else { return false }
            let a = String(line[low..<edge]), b = String(line[edge..<high])
            return redactor.redact(a + b) == redactor.redact(a) + redactor.redact(b)
        }
        guard safe(left), safe(right) else { return Self.unavailable }
        func render(_ value: Substring) -> String {
            MarkerNeutralizer.escape(redactor.redact(String(value)))
        }
        let clean = render(window)
        let missingLeft = left != line.startIndex
        let missingRight = right != line.endIndex
        if !missingLeft && !missingRight && clean.count <= cap { return clean }

        // Mapping through a replacement that straddles the match uses the
        // common prefix/suffix, so the placeholder itself stays in view.
        let prefix = render(line[left..<start])
        let suffix = render(line[min(end, right)..<right])
        let offset = clean.commonPrefix(with: prefix).count
        var tail = 0
        for (a, b) in zip(clean.reversed(), suffix.reversed()) {
            if a != b { break }
            tail += 1
        }
        let length = max(0, clean.count - offset - tail)
        let middle = cap - 2
        if !missingLeft && offset == 0 { return String(clean.prefix(cap - 1)) + "…" }
        if !missingRight && clean.count - offset <= cap - 1 { return "…" + String(clean.suffix(cap - 1)) }

        let spare = max(0, middle - length)
        let low = max(0, offset - spare / 2)
        if !missingLeft && low == 0 { return String(clean.prefix(cap - 1)) + "…" }
        if !missingLeft && offset + length <= cap - 1 && length < middle / 2 {
            // The hit would just fit at the far edge of a prefix. Keep the
            // line opening and mark the gap to leave room for trailing text
            // (including a redaction immediately following the match).
            let opening = min(80, low - 1)
            let focus = String(clean.dropFirst(low).prefix(middle - opening))
            return String(clean.prefix(opening)) + "…" + focus + "…"
        }
        return "…" + String(clean.dropFirst(low).prefix(middle)) + "…"
    }
}
