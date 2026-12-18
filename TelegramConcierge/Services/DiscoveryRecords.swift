import Foundation

/// Decode only fields used to construct a result. In particular, a dense
/// single-line match needs just its first span, never a tree of submatches.
private struct DiscoveryEvent: Decodable {
    struct Field: Decodable {
        let text: String?
        let bytes: String?

        var string: String? {
            if let text { return text }
            guard let bytes, let data = Data(base64Encoded: bytes) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    struct Span: Decodable {
        let start: Int
        let end: Int
    }

    enum Outer: String, CodingKey { case type, data }
    enum Inner: String, CodingKey { case path, lines, line_number, submatches }
    let kind: String
    var path: String?
    var line: Int?
    var lines: Field?
    var spans: [Span] = []
    var firstLF: String.Index?

    // Keep rg's UTF-8 byte offsets, including when a CRLF spans two bytes.
    // Reuse the first boundary for both submatch decoding and the preview.
    static func lineEnd(_ bytes: String.UTF8View, start: String.Index, offset: Int) -> String.Index {
        if let length = bytes.withContiguousStorageIfAvailable({ buffer -> Int in
            guard offset < buffer.count, let base = buffer.baseAddress else { return 0 }
            return DiscoveryBuffers.prefixLength(base + offset, count: buffer.count - offset, until: 10)
        }) {
            return bytes.index(start, offsetBy: length)
        }
        return bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
    }

    init(from decoder: Decoder) throws {
        let outer = try decoder.container(keyedBy: Outer.self)
        kind = try outer.decode(String.self, forKey: .type)
        let data = try outer.nestedContainer(keyedBy: Inner.self, forKey: .data)
        guard kind == "match" || kind == "context" else { return }
        path = try data.decode(Field.self, forKey: .path).string
        line = try data.decode(Int.self, forKey: .line_number)
        lines = try data.decode(Field.self, forKey: .lines)
        if kind == "match" {
            var source = try data.nestedUnkeyedContainer(forKey: .submatches)
            let first = try source.decode(Span.self)
            spans.append(first)
            // Multiline output may group several hits into one record.
            if let bytes = lines?.text?.utf8 {
                let lf = Self.lineEnd(bytes, start: bytes.startIndex, offset: 0)
                firstLF = lf
                guard lf != bytes.endIndex, bytes.index(after: lf) != bytes.endIndex else { return }
                while !source.isAtEnd {
                    let span = try source.decode(Span.self)
                    guard spans.count < DiscoveryTools.parseBound else {
                        throw DiscoverySearch.Failure.partial("Multiline match limit reached.")
                    }
                    spans.append(span)
                }
            }
        }
    }
}

extension DiscoverySearch {
    func jsonRecord(_ record: Data, sourcePath: (String) -> String?) throws -> Bool {
        let event: DiscoveryEvent
        do {
            event = try JSONDecoder().decode(DiscoveryEvent.self, from: record)
        } catch let error as Failure { throw error }
        catch { return false }
        switch event.kind {
        case "begin", "end", "summary": return true
        case "match", "context": break
        default: return false
        }
        guard let path = event.path.flatMap(sourcePath), let display = try displayPath(path), let first = event.line,
              first > 0, first < Int.max - DiscoveryTools.parseBound, let field = event.lines else { return false }
        let match = event.kind == "match"
        let file = file(display)
        guard let text = field.string else {
            // Invalid UTF-8 cannot be repaired without changing byte offsets.
            // Retain a verified location without manufacturing an excerpt.
            guard let bytes = field.bytes, let data = Data(base64Encoded: bytes) else { return false }
            guard event.spans.allSatisfy({ $0.start >= 0 && $0.end >= $0.start && $0.end <= data.count }) else {
                return false
            }
            try add(.init(file: file, line: first, text: DiscoveryPreview.unavailable, match: match))
            if data.dropLast().contains(10) { incomplete("Could not decode a multiline record.") }
            return true
        }
        let bytes = text.utf8
        guard event.spans.allSatisfy({ $0.start >= 0 && $0.end >= $0.start && $0.end <= bytes.count }) else {
            return false
        }
        var line = first, span = 0, offset = 0
        var start = bytes.startIndex
        repeat {
            let cached = offset == 0 ? event.firstLF : nil
            let lf = cached ?? DiscoveryEvent.lineEnd(bytes, start: start, offset: offset)
            let next = lf == bytes.endIndex ? lf : bytes.index(after: lf)
            var end = lf
            if lf != bytes.endIndex && lf != start && bytes[bytes.index(before: lf)] == 13 {
                end = bytes.index(before: lf)
            }
            let subject = text[start..<end]
            var preview = DiscoveryPreview.unavailable
            if match {
                while span + 1 < event.spans.count && event.spans[span].end <= offset { span += 1 }
                let hit = event.spans[span]
                guard hit.start <= offset + subject.utf8.count, hit.end >= offset else { return false }
                let low = bytes.index(start, offsetBy: max(0, hit.start - offset))
                let high = bytes.index(start, offsetBy: min(subject.utf8.count, hit.end - offset))
                if let a = String.Index(low, within: text), let b = String.Index(high, within: text) {
                    preview = previews.text(subject, hit: a..<b)
                }
            } else {
                preview = previews.text(subject, hit: nil)
            }
            try add(.init(file: file, line: line, text: preview, match: match))
            line += 1
            offset += bytes.distance(from: start, to: next)
            start = next
        } while start != bytes.endIndex
        return true
    }
}
