import Foundation

struct DiscoveryCase: Decodable {
    struct Arguments: Codable {
        var path: String
        let pattern: String
        let include, type, output_mode: String?
        let multiline: Bool?
        let context, max_results: Int?
    }
    struct Line: Decodable {
        let file: String
        let line: Int
        let text, kind, contains, edges: String?
    }
    struct Series: Decodable {
        let file, text: String
        let first, returned: Int
    }
    struct Answer: Decodable {
        let complete, truncated, compact: Bool?
        let total: Int?
        let files, order: [String]?
        let counts: [String: Int]?
        let lines: [Line]?
        let series: Series?
        let error, reason, warning, backend, unit: String?
    }
    let id, tool: String
    let args: Arguments
    let expect: Answer
    let native: Answer?
    let suite, fault, spelling: String?
    let size, bytes: Int?
    let direct: Bool?

    func call(in fixtures: DiscoveryFixtures) throws -> ToolCall {
        var actual = args
        actual.path = path(in: fixtures)
        let json = try JSONEncoder().encode(actual)
        return ToolCall(id: id, type: "function", function: FunctionCall(
            name: tool, arguments: String(decoding: json, as: UTF8.self)))
    }

    func path(in fixtures: DiscoveryFixtures) -> String {
        if let spelling {
            let prefix = spelling == "private" ? "/private/tmp/" : "/tmp/"
            return prefix + fixtures.base.lastPathComponent + "/" + args.path
        }
        return fixtures.url(args.path).path
    }
}

/// Report data checks separately from coverage metadata. A missing new field
/// must neither obscure a passing control nor hide a second, independent bug.
final class DiscoveryChecks {
    var failed = 0
    var checked = 0
    var current = ""

    func check(_ condition: Bool, _ label: String) {
        checked += 1
        if !condition {
            failed += 1
            print("✖ \(current) \(label)")
        }
    }

    func verify(_ wire: String, row: DiscoveryCase, engine: String, path: String) throws {
        let expected = engine == "native" ? row.native ?? row.expect : row.expect
        let backend = expected.backend ?? (engine == "reader" ? "ripgrep" : engine)
        let root = row.direct == true ? (path as NSString).deletingLastPathComponent : path
        func absolute(_ file: String) -> String { root + "/" + file }
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        check(wire.utf8.count <= 50 * 1024, "final JSON exceeds 50 KiB")
        for forbidden in ["SynthLeft", "SynthRight", "RAW_STDERR", "RAW_RECORD", MarkerNeutralizer.reservedPrefix] {
            check(!wire.contains(forbidden), "unsafe text reached the wire")
        }
        guard let json = try JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any] else {
            check(false, "expected JSON object")
            return
        }
        if let pattern = expected.error {
            let error = json["error"] as? String ?? ""
            check(matches(error, pattern), "expected error matching \(pattern)")
            check(json["success"] as? Bool != true && json["complete"] as? Bool != true &&
                  json["matches"] == nil && json["files"] == nil, "error presented as results")
            return
        }
        guard json["success"] as? Bool == true, json["error"] == nil else {
            check(false, "expected successful \(backend) response")
            return
        }
        let start = failed
        check(json["backend"] as? String == backend, "expected backend \(backend)")
        check(json["path"] as? String == path, "caller root spelling changed")
        check(json["pattern"] as? String == row.args.pattern, "pattern changed")
        if row.tool == "grep" {
            check(json["mode"] as? String == (row.args.output_mode ?? "content"), "mode")
        }
        let isContent = expected.lines != nil || expected.series != nil
        let totalKey = isContent ? "total_matches" : "total_files"
        check(expected.total != nil && json[totalKey] as? Int == expected.total, "\(totalKey) expected \(expected.total ?? -1), got \(json[totalKey] as? Int ?? -1)")
        if let files = expected.files {
            check(json["files"] as? [String] == files.map(absolute), "file identities or order")
            check(json["count"] as? Int == files.count, "returned file count")
        } else if let counts = expected.counts {
            let entries = json["files"] as? [[String: Any]] ?? []
            check(json["files"] is [[String: Any]] && entries.count == counts.count &&
                  json["file_count"] as? Int == counts.count, "count entries")
            for (file, n) in counts {
                let hits = entries.filter { $0["file"] as? String == absolute(file) }
                check(hits.count == 1 && hits.first?["count"] as? Int == n, "expected \(n) in \(file.debugDescription)")
            }
            check(entries.allSatisfy { $0["text"] == nil }, "excerpt in count mode")
            if counts.count > 1 {
                let paths = entries.compactMap { $0["file"] as? String }
                check(paths == expected.order?.map(absolute), "count order")
            }
        } else if let entries = json["matches"] as? [[String: Any]] {
            let returned = expected.series?.returned ?? expected.lines?.filter { $0.kind != "context" }.count
            check(returned != nil && json["match_count"] as? Int == returned, "match_count excludes context")
            if let lines = expected.lines {
                check(entries.count == lines.count, "expected \(lines.count) entries, got \(entries.count)")
                for (entry, line) in zip(entries, lines) {
                    check(entry["file"] as? String == absolute(line.file) && entry["line"] as? Int == line.line,
                          "location \(line.file.debugDescription) line \(line.line)")
                    if let kind = line.kind { check(entry["kind"] as? String == kind, "kind at \(line.line)") }
                    guard let text = entry["text"] as? String else { check(false, "missing preview"); continue }
                    if let exact = line.text {
                        check(text == exact.replacingOccurrences(of: "$escaped", with: MarkerNeutralizer.neutralizedForm),
                              "line \(line.line) text or ending")
                    } else if let hit = line.contains, let edges = line.edges {
                        check(text.contains(hit), "first match and neighbors at \(line.line)")
                        check(text.hasPrefix("…") == (edges != "end") && text.hasSuffix("…") == (edges != "start"),
                              "omission markers (\(edges))")
                    } else { check(false, "missing expected text") }
                }
            } else if let series = expected.series {
                if expected.compact == true {
                    check(!entries.isEmpty && entries.count < series.returned &&
                          json["tool_output_truncated"] as? Bool == true &&
                          json["matches_returned"] as? Int == entries.count &&
                          json["matches_total"] as? Int == series.returned, "final JSON did not retain a valid slice")
                } else {
                    check(entries.count == series.returned, "expected \(series.returned) returned lines")
                }
                check(entries.enumerated().allSatisfy { i, entry in
                    let file = series.file.replacingOccurrences(of: "#", with: String(i))
                    let line = series.first + (series.file.contains("#") ? 0 : i)
                    return entry["file"] as? String == absolute(file) && entry["line"] as? Int == line &&
                        (entry["text"] as? String)?.hasPrefix(series.text) == true
                }, "series identity, order or text")
            } else { check(false, "missing expected entries") }
            check(entries.allSatisfy {
                guard let text = $0["text"] as? String else { return false }
                return text.count <= 2000 && !text.contains("\r") && !text.contains("\u{fffd}")
            }, "preview length or encoding")
        } else { check(false, "missing matches array") }
        if !isContent {
            check(json["matches"] == nil && json["text"] == nil && !wire.contains("left-NEEDLE-right"),
                  "unexpected content preview")
        }
        if start == failed { print("✔ \(current) data (\(wire.utf8.count) bytes)") }

        if let unit = expected.unit { check(json["count_unit"] as? String == unit, "expected count_unit \(unit)") }
        check(expected.complete != nil && json["complete"] as? Bool == expected.complete, "complete")
        check(json["truncated"] as? Bool == (expected.truncated ?? false), "result clipping")
        check((json["total_is_lower_bound"] as? Bool ?? false) == (expected.complete == false), "lower bound")
        let folder = row.direct != true
        check(json["project_ignores"] as? Bool == (folder && backend == "ripgrep"), "project_ignores")
        let warnings = json["warnings"] as? [String] ?? []
        let nativeScope = folder && backend == "native"
        let needsWarning = nativeScope || expected.warning != nil || expected.reason != nil
        check(warnings.count == (needsWarning ? 1 : 0) && warnings.allSatisfy { !$0.isEmpty && $0.count <= 400 },
              "expected \(needsWarning ? 1 : 0) compact warnings")
        let warning = warnings.joined()
        if nativeScope { check(matches(warning, "ignore"), "native scope disclosure") }
        if let why = expected.warning { check(matches(warning, why), "launcher warning \(why)") }
        if let why = expected.reason {
            check(matches(json["reason"] as? String ?? "", why) && matches(warning, why), "incomplete reason \(why)")
        }
    }
}
