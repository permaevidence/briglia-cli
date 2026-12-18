import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Reserve separate space for the outer path walk and the active search.
/// The walker can be suspended with one chunk and a partial path while a
/// bounded batch runs. No task or dispatch queue holds additional chunks.
final class DiscoveryBuffers {
    static let chunk = 64 * 1024
    static let record = 4 * 1024 * 1024
    static let path = 16 * 1024
    static let native = record + chunk
    static let aggregate = 16 * 1024 * 1024
    static let retained = 3 * 1024 * 1024
    static let pending = 1024 * 1024
    static let batch = 128 * 1024

    /// Scan only the bytes available in this read. A missing delimiter
    /// consumes the entire span and leaves the record open for the next read.
    static func prefixLength(_ bytes: UnsafePointer<UInt8>, count: Int, until delimiter: UInt8) -> Int {
        guard let end = memchr(bytes, Int32(delimiter), count) else { return count }
        return UnsafeRawPointer(bytes).distance(to: UnsafeRawPointer(end))
    }

    var rows = 0
    var context = 0
    var paths = 0
    var walker = 0
    var stderr = 0

    private var activeRecord = 0
    private var activeNative = 0
    private var readSize = 0

    // Charge both read and decoded representations, including while a row
    // is added. Reserve another copy of the path batch for processing. A walk's
    // partial path and read buffer move into walker while a batch executes.
    func observe(chunk: Int? = nil, record: Int? = nil, native: Int? = nil) throws {
        if let chunk { readSize = chunk }
        if let record { activeRecord = record }
        if let native { activeNative = native }
        let subjects = 2 * (activeRecord + activeNative)
        let payload = rows + context + 2 * paths + walker + stderr + readSize + subjects
        guard payload <= Self.aggregate else {
            throw DiscoverySearch.Failure.partial("Search buffer limit reached.")
        }
        DiscoveryTools.testing?.observe(chunk: readSize, record: activeRecord, native: activeNative,
                                        stderr: stderr, payload: payload)
    }
}

struct DiscoveryResults {
    struct File {
        let path: String
        let display: String
        let date: Date
        let order: Int

        init(_ path: String, display: String, order: Int, inputDate: Date?) {
            self.path = path
            self.display = display
            self.order = order
            if let inputDate { date = inputDate; return }
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            date = attributes?[.modificationDate] as? Date ?? .distantPast
        }
    }

    struct Row {
        let file: File
        var line = 0
        var text = ""
        var match = true
        var count = 0
        // Also bound the later JSON representation. Quotes and control
        // bytes can expand substantially when serialized.
        var cost: Int {
            func bytes(_ value: String) -> Int {
                var size = value.utf8.count
                for byte in value.utf8 {
                    if byte < 32 { size += 5 }
                    else if byte == 34 || byte == 92 { size += 1 }
                }
                return size
            }
            let original = file.display.utf8.elementsEqual(file.path.utf8) ? 0 : file.path.utf8.count
            return original + bytes(file.display) + bytes(text) + 96
        }
    }

    var rows: [Row] = []
    var total = 0
    var parsed = 0
    var matches = 0
    var clipped = false
    var last: File?
}

extension DiscoverySearch {
    func file(_ path: String) -> DiscoveryResults.File {
        if let last = results.last, last.path.utf8.elementsEqual(path.utf8) { return last }
        let file = DiscoveryResults.File(path, display: MarkerNeutralizer.escape(redactor.redact(path)),
                                         order: results.parsed, inputDate: inputDate)
        results.last = file
        return file
    }

    /// Keep a stable newest-first slice as results arrive. Equal timestamps
    /// retain discovery order, and rows of one file retain their line order.
    func add(_ row: DiscoveryResults.Row) throws {
        guard results.parsed < DiscoveryTools.parseBound else {
            results.clipped = true
            throw Failure.partial("Search result limit reached. Narrow the path or pattern.")
        }
        results.parsed += 1
        if row.match { results.total += 1 }
        var lo = 0, hi = results.rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let other = results.rows[mid].file
            if other.date > row.file.date || (other.date == row.file.date && other.order <= row.file.order) {
                lo = mid + 1
            } else { hi = mid }
        }
        if results.matches == limit, let cut = results.rows.lastIndex(where: \.match) {
            if lo > cut {
                if row.match { results.clipped = true; return }
                let last = results.rows[cut]
                guard last.file.order == row.file.order, row.line - last.line <= after else { return }
            } else if row.match {
                for dropped in results.rows[cut...] { buffers.rows -= dropped.cost }
                results.rows.removeSubrange(cut...)
                results.matches -= 1
                results.clipped = true
            }
        }
        let cost = row.cost
        guard buffers.rows + cost <= DiscoveryBuffers.retained else {
            results.clipped = true
            throw Failure.partial("Search buffer limit reached. Request fewer results or context lines.")
        }
        buffers.rows += cost
        try buffers.observe()
        results.rows.insert(row, at: lo)
        if row.match { results.matches += 1 }
    }

    func response() throws -> Result {
        let content = mode == .content
        let key = content ? "matches" : "files"
        let countKey = content ? "match_count" : mode == .count ? "file_count" : "count"
        let totalKey = content ? "total_matches" : "total_files"
        var metadata: [String: Any] = [
            "success": true, "backend": engine, "pattern": redactor.redact(pattern), "path": redactor.redact(root),
            "project_ignores": !direct && engine == "ripgrep", "complete": reason == nil,
            "truncated": results.clipped, totalKey: results.total, countKey: results.matches
        ]
        if let mode { metadata["mode"] = mode.rawValue }
        if mode == .count { metadata["count_unit"] = multiline ? "matches" : "matching_lines" }
        var notices: [String] = []
        if let fallback { notices.append(fallback) }
        if !direct && engine == "native" { notices.append("Native search skips project ignore rules.") }
        if let reason {
            notices.append(reason)
            metadata["reason"] = reason
            metadata["total_is_lower_bound"] = true
        }
        if !notices.isEmpty { metadata["warnings"] = [notices.joined(separator: " ")] }

        // Discard context whose only match fell outside the newest slice.
        var distance = [Int](repeating: Int.max, count: results.rows.count)
        for (i, row) in results.rows.enumerated() where row.match {
            distance[i] = 0
            if !context { continue }
            var j = i
            while j > 0 {
                j -= 1
                let prior = results.rows[j]
                if prior.file.order != row.file.order || prior.match || row.line - prior.line > before { break }
                distance[j] = min(distance[j], row.line - prior.line)
            }
            j = i + 1
            while j < results.rows.count {
                let next = results.rows[j]
                if next.file.order != row.file.order || next.match || next.line - row.line > after { break }
                distance[j] = min(distance[j], next.line - row.line)
                j += 1
            }
        }
        let included = distance.indices.filter { distance[$0] != Int.max }
        func item(_ i: Int) -> Any {
            let row = results.rows[i]
            switch mode {
            case .content:
                var item: [String: Any] = ["file": row.file.display, "line": row.line, "text": row.text]
                if context { item["kind"] = row.match ? "match" : "context" }
                return item
            case .count: return ["file": row.file.display, "count": row.count]
            default: return row.file.display
            }
        }

        // Fit whole, unmodified entries around mandatory coverage fields.
        // Generic JSON compaction can shorten an excerpt or evict warnings.
        func encode(_ indices: [Int]) throws -> String {
            var object = metadata
            object[key] = indices.map(item)
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            return MarkerNeutralizer.escape(String(decoding: data, as: UTF8.self))
        }
        let full = try encode(included)
        guard case .truncated(_, let path) = TruncationService.process(full) else {
            return Result(content: full)
        }
        metadata["tool_output_truncated"] = true
        metadata["tool_output_original_bytes"] = full.utf8.count
        metadata["tool_output_truncated_keys"] = [key]
        metadata["\(key)_tool_output_truncated"] = true
        metadata["\(key)_total"] = included.count
        if !path.isEmpty { metadata["full_output_path"] = redactor.redact(path) }
        // Select hits first, then nearest context. Restore file and line
        // order for the wire, even when only some of the hits fit.
        let priority = included.sorted { (distance[$0], $0) < (distance[$1], $1) }
        func compacted(_ n: Int) throws -> String {
            metadata["\(key)_returned"] = n
            return try encode(priority.prefix(n).sorted())
        }
        var lo = 0, hi = included.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if try compacted(mid).utf8.count <= TruncationService.maxBytes { lo = mid }
            else { hi = mid - 1 }
        }
        let compact = try compacted(lo)
        guard (lo > 0 || included.isEmpty), compact.utf8.count <= TruncationService.maxBytes else {
            throw Failure.invalid("Search metadata exceeds the reply limit. Shorten the pattern.")
        }
        return Result(content: compact)
    }
}
