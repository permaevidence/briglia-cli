import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Additional wire checks with generated inputs and in-flight faults.
struct DiscoveryRegressions {
    let mode: String
    let fixtures: DiscoveryFixtures
    let executor: ToolExecutor
    let checks: DiscoveryChecks
    private typealias JSON = [String: Any]
    private var pinned: String { fixtures.url("pinned-rg").path }

    func run() async throws {
        switch mode {
        case "native", "ripgrep":
            try await scope()
            try await encoding()
            if mode == "ripgrep" { try await utf16Includes() }
            try await replies()
            try await cancellation()
        case "reader":
            try await replacement()
            try await rootReplacement()
            try await shortWalkRecords()
            try await cleanup()
        default: return
        }
    }

    private func request(_ id: String, _ path: String, _ pattern: String, _ args: JSON = [:],
                         glob: Bool = false, fault: String = "", script: String? = nil,
                         walkDirectory: URL? = nil) async throws -> JSON {
        checks.current = "\(mode)/\(id)"
        let deps = DiscoveryTestDependencies(fixtures: fixtures, fault: fault)
        deps.walkDirectory = walkDirectory
        if let script {
            try fixtures.write("probe", Data(("#!/bin/sh\nset -e\n" + script + "\n").utf8), executable: true)
            deps.executable = fixtures.url("probe").path
        } else if mode != "native" { deps.executable = pinned }
        var arguments = args
        arguments["path"] = path
        arguments["pattern"] = pattern
        let data = try JSONSerialization.data(withJSONObject: arguments)
        let call = ToolCall(id: id, type: "function", function: FunctionCall(
            name: glob ? "glob" : "grep", arguments: String(decoding: data, as: UTF8.self)))
        let start = ProcessInfo.processInfo.systemUptime
        let task = Task {
            await DiscoveryTools.$testing.withValue(deps) {
                if glob { return await executor.executeGlob(call) }
                return await executor.executeGrep(call)
            }
        }
        let message = ToolResultMessage(toolCallId: id, content: await task.value)
        let wire = try ProviderToolResultRenderer.wireText(for: message)
        checks.check(wire.utf8.count <= TruncationService.maxBytes, "reply exceeded budget")
        checkSafe(wire)
        guard let json = try JSONSerialization.jsonObject(with: Data(wire.utf8)) as? JSON else {
            throw PackStoreError("expected discovery response")
        }
        if fault.hasPrefix("cancel-") {
            checks.check(deps.interrupted && (json["error"] as? String)?.contains("cancel") == true,
                         "missing in-flight cancellation")
        }
        if !fault.isEmpty {
            checks.check(ProcessInfo.processInfo.systemUptime - start < 5, "slow interruption")
        }
        if json["success"] as? Bool == true {
            checks.check(json["backend"] as? String == (mode == "reader" ? "ripgrep" : mode),
                         "unexpected search engine")
        }
        let children = deps.processes
        checks.check(children.allSatisfy {
            !$0.isRunning && kill($0.processIdentifier, 0) == -1 && errno == ESRCH
        }, "unreaped search process")
        if let walkDirectory {
            checks.check(children.count == 1 && children[0].currentDirectoryURL?.path == walkDirectory.path &&
                         children[0].terminationReason == .exit && children[0].terminationStatus == 125 &&
                         deps.screenedInputs == 0, "wrong launch directory reached file screening or search")
        }
        if id == "short-walk-records" {
            checks.check(deps.peaks.chunk == 4_000 && deps.screenedInputs == 500 && children.count == 2,
                         "expected one walk chunk, all inputs screened and one text search " +
                         "(peak chunk \(deps.peaks.chunk), screened \(deps.screenedInputs), children \(children.count))")
        }
        if fault == "cancel-batch" {
            checks.check(children.count == 2 && children.first?.arguments?.contains("--files") == true &&
                         children.last?.arguments?.last == "-", "walker was not suspended during search")
        }
        if id == "inherited-pipe" {
            checks.check(children.count == 1 && children[0].terminationReason == .exit &&
                         children[0].terminationStatus == 0, "pipe owner did not exit independently")
        }
        if mode == "ripgrep", id.hasPrefix("binary-"), args["include"] as? String != "sub/*.swift" {
            checks.check(children.count == 1, "simple include launched multiple processes")
        }
        if id == "dense" && mode == "ripgrep" {
            checks.check((3_500_000...DiscoveryBuffers.record).contains(deps.peaks.record), "dense record size")
        }
        return json
    }

    private func checkSafe(_ text: String) {
        for token in ["SynthLeft", "SynthRight", MarkerNeutralizer.reservedPrefix] {
            checks.check(!text.contains(token), "unredacted value or reserved marker")
        }
    }

    private func scope() async throws {
        let path = fixtures.url("binary").path
        try fixtures.text("binary/sub/text.swift", "HIT\n")
        try fixtures.write("binary/sub/data.swift", Data([65, 0, 10]) + Data("HIT\n".utf8))
        let file = path + "/sub/text.swift"
        for output in ["content", "count", "files_with_matches"] {
            for include in ["", "*.swift", "**/*.swift", "sub/*.swift"] {
                var args = ["output_mode": output]
                if !include.isEmpty { args["include"] = include }
                let json = try await request("binary-\(output)-\(include)", path, "HIT", args)
                checks.check(json["complete"] as? Bool == true, "binary search incomplete")
                if output == "files_with_matches" {
                    checks.check(json["files"] as? [String] == [file], "binary file returned")
                } else {
                    let rows = json[output == "content" ? "matches" : "files"] as? [JSON]
                    checks.check(rows?.count == 1 && rows?.first?["file"] as? String == file &&
                                 rows?.first?[output == "content" ? "line" : "count"] as? Int == 1,
                                 "binary hit or lost text file")
                }
            }
        }
        if mode == "ripgrep" {
            let json = try await request("type-intersection", fixtures.url("repo").path, "HIT",
                                         ["type": "swift", "include": "sub/*", "output_mode": "files_with_matches"])
            checks.check(json["complete"] as? Bool == true &&
                         json["files"] as? [String] == [fixtures.url("repo/sub/Reopen.swift").path],
                         "type intersection reopened a hidden or ignored file")
        }
    }

    private func encoding() async throws {
        let path = fixtures.url("invalid").path
        try fixtures.write("invalid/mixed", Data([0xff]) + Data("HIT\n".utf8))
        let hit = try await request("invalid-hit", path, "HIT")
        let rows = hit["matches"] as? [JSON]
        checks.check(hit["complete"] as? Bool == true && rows?.count == 1 &&
                     rows?.first?["line"] as? Int == 1 && rows?.first?["text"] as? String == DiscoveryPreview.unavailable,
                     "unverified preview or lost valid hit")
        for output in ["content", "count", "files_with_matches"] {
            let json = try await request("invalid-\(output)", path, "\u{fffd}", ["output_mode": output])
            checks.check(json["complete"] as? Bool == true &&
                         json[output == "content" ? "total_matches" : "total_files"] as? Int == 0,
                         "invalid byte manufactured a match")
        }
        try fixtures.text("replacement/real", "\u{fffd}\n")
        let real = try await request("real-replacement", fixtures.url("replacement").path, "\u{fffd}")
        checks.check(real["total_matches"] as? Int == 1, "lost a genuine replacement character")
        if mode == "native" {
            let regex = try await request("invalid-regex-subject", path, ".HIT")
            checks.check((regex["error"] as? String)?.contains("UTF-8") == true, "unverified regex match")
        }
    }

    private func utf16Includes() async throws {
        let path = fixtures.url("utf16").path
        let line = "HIT AĀA 🌿"
        let files = ["le", "be"].map { path + "/sub/" + $0 + ".txt" }
        for order in ["le", "be"] {
            func encoded(_ text: String) -> Data {
                var bytes = Data()
                for unit in ("\u{feff}" + text).utf16 {
                    let hi = UInt8(unit >> 8), lo = UInt8(truncatingIfNeeded: unit)
                    bytes.append(order == "le" ? lo : hi)
                    bytes.append(order == "le" ? hi : lo)
                }
                return bytes
            }
            // Split a surrogate pair across reads. The second line also has
            // adjacent zero bytes that belong to different code units.
            let prefix = String(repeating: "a", count: DiscoveryBuffers.chunk / 2 - 2)
            try fixtures.write("utf16/sub/\(order).txt", encoded(prefix + "🌿\r\n" + line + "\r\n"))
            try fixtures.write("utf16/sub/binary-\(order).txt", encoded("HIT\n\0tail"))
            let broken = encoded("HIT\n🌿")
            try fixtures.write("broken/sub/odd-\(order).txt", broken.dropLast())
            try fixtures.write("broken/sub/high-\(order).txt", broken.dropLast(2))
        }
        for output in ["content", "count", "files_with_matches"] {
            let args = ["include": "sub/*.txt", "output_mode": output]
            let json = try await request("utf16-" + output, path, "HIT", args)
            let content = output == "content"
            checks.check(json["complete"] as? Bool == true &&
                         json[content ? "total_matches" : "total_files"] as? Int == 2, "UTF-16 coverage")
            if output == "files_with_matches" {
                checks.check(json["files"] as? [String] == files, "UTF-16 file identities")
            } else {
                let rows = json[content ? "matches" : "files"] as? [JSON] ?? []
                checks.check(rows.compactMap { $0["file"] as? String } == files && rows.allSatisfy {
                    content ? ($0["line"] as? Int == 2 && $0["text"] as? String == line) : $0["count"] as? Int == 1
                }, "UTF-16 lines or counts")
            }
            let bad = try await request("broken-" + output, fixtures.url("broken").path, "HIT", args)
            checks.check((bad["error"] as? String)?.contains("UTF-16") == true &&
                         bad["matches"] == nil && bad["files"] == nil, "malformed UTF-16 searched or silently skipped")
        }
    }

    private func replies() async throws {
        let name = "reply-" + fixtures.secret
        let path = fixtures.url(name).path
        let file = name + "/" + fixtures.secret + ".txt"
        let context = String(repeating: String(repeating: "a", count: 2000) + "\n", count: 30)
        try fixtures.text(file, context + fixtures.secret + " " + MarkerNeutralizer.reservedPrefix + "\n")
        let json = try await request("compact-hit", path, fixtures.secret, ["context_before": 30])
        let rows = json["matches"] as? [JSON] ?? []
        let placeholder = "[REDACTED:FIXTURE]"
        let safeRoot = fixtures.url("reply-" + placeholder).path
        let safeFile = safeRoot + "/" + placeholder + ".txt"
        checks.check(json["complete"] as? Bool == true && json["match_count"] as? Int == 1 &&
                     json["tool_output_truncated"] as? Bool == true && json["path"] as? String == safeRoot &&
                     json["pattern"] as? String == placeholder, "compacted response metadata")
        checks.check(rows.count > 1 && rows.count < 31 && rows.last?["file"] as? String == safeFile &&
                     rows.last?["kind"] as? String == "match" && rows.last?["line"] as? Int == 31 &&
                     rows.last?["text"] as? String == placeholder + " " + MarkerNeutralizer.neutralizedForm &&
                     rows.dropLast().last?["line"] as? Int == 30, "context displaced the match or nearest line")
        guard let spill = json["full_output_path"] as? String, spill.hasPrefix(fixtures.base.path + "/") else {
            throw PackStoreError("missing private full output")
        }
        let saved = try String(contentsOfFile: spill, encoding: .utf8)
        checkSafe(saved)
        checks.check(saved.contains(safeFile) && saved.utf8.count > TruncationService.maxBytes, "saved full result")
        let glob = try await request("redacted-glob", path, "*.txt", glob: true)
        checks.check(glob["files"] as? [String] == [safeFile], "unredacted glob filename")
        let counts = try await request("redacted-count", path, fixtures.secret, ["output_mode": "count"])
        checks.check((counts["files"] as? [JSON])?.first?["file"] as? String == safeFile, "unredacted count filename")
        for tool in ["grep", "glob"] {
            for extra in ["", String(repeating: "z", count: 60_000)] {
                let error = try await request("path-error-" + tool, path + "/missing" + extra, "x", glob: tool == "glob")
                checks.check(error["error"] is String, "missing path error")
            }
        }
        try fixtures.text("dense/line", String(repeating: "x", count: 74_000) + "\n")
        let dense = try await request("dense", fixtures.url("dense").path, "x")
        checks.check(dense["complete"] as? Bool == true && dense["total_matches"] as? Int == 1, "dense submatches")
    }

    private func cancellation() async throws {
        let path = fixtures.url("backtrack").path
        let a = String(repeating: "a", count: 160)
        try fixtures.text("backtrack/" + a, a + "\n")
        try fixtures.text("backtrack/sub/" + a, a + "\n")
        let pattern = String(repeating: "*a", count: 24) + "b"
        _ = try await request("glob-progress", path, pattern, glob: true, fault: "cancel-glob")
        _ = try await request("include-progress", path, "HIT", ["include": "sub/" + pattern],
                              fault: "cancel-glob")
        if mode == "native" {
            _ = try await request("native-progress", path, "^(a+)+b$", fault: "cancel-native")
        }
    }

    private func replacement() async throws {
        let quote = PackLaunchers.shQuote
        for parent in [false, true] {
            let folder = parent ? "parent" : "leaf"
            let path = fixtures.url(folder).path
            try fixtures.text(folder + "/sub/input", "HIT original\n")
            try fixtures.text("redirect/input", "HIT outside\n")
            let from = parent ? path + "/sub" : path + "/sub/input"
            let to = fixtures.url(parent ? "redirect" : "redirect/input").path
            // Replace the name only after the actual search process starts.
            let script = """
            case " $* " in
              *" --files "*) exec \(quote(pinned)) "$@" ;;
            esac
            /bin/mv \(quote(from)) \(quote(from + ".old"))
            /bin/ln -s \(quote(to)) \(quote(from))
            exec \(quote(pinned)) "$@"
            """
            let json = try await request("replace-" + folder, path, "HIT", ["include": "sub/*"], script: script)
            let rows = json["matches"] as? [JSON]
            checks.check(RuntimeFS.kind(from) == .symlink && rows?.count == 1 &&
                         rows?.first?["text"] as? String == "HIT original" &&
                         rows?.first?["file"] as? String == path + "/sub/input", "late symlink redirected search")

            // Replay the walk's stale record with the symlink already in
            // place. Neither an intermediate link nor a leaf may be opened.
            let stale = """
            case " $* " in
              *" --files "*) printf '%s\\0' \(quote(path + "/sub/input")) ;;
              *) exec \(quote(pinned)) "$@" ;;
            esac
            """
            let rejected = try await request("stale-" + folder, path, "HIT", ["include": "sub/*"], script: stale)
            checks.check((rejected["error"] as? String)?.contains("changed") == true && rejected["matches"] == nil,
                         "opened a symlink from a stale walk")
        }
    }

    private func rootReplacement() async throws {
        let quote = PackLaunchers.shQuote
        for phase in ["walk", "empty", "restored", "input", "launch"] {
            let name = "root-" + phase
            let path = fixtures.url(name).path
            let other = fixtures.url(name + "-other").path
            let old = path + "-old"
            for folder in [name, name + "-other"] {
                try fixtures.text(folder + "/.ignore", folder == name ? "private.txt\n" : "public.txt\n")
                try fixtures.text(folder + "/sub/private.txt", "HIT private\n")
                try fixtures.text(folder + "/sub/public.txt", "HIT public\n")
            }
            if phase == "input" { try fixtures.text(name + "/sub/second.txt", "HIT second\n") }
            let swap = """
            /bin/mv \(quote(path)) \(quote(old))
            /bin/mv \(quote(other)) \(quote(path))
            """
            let walk: String
            switch phase {
            case "launch":
                // Only the child gets the other cwd. Both parent path checks
                // still see the pinned tree, with the opposite ignore rules.
                walk = """
                echo walk >> \(quote(fixtures.url(name + "-reads").path))
                exec \(quote(pinned)) "$@"
                """
            case "restored":
                // Withhold all output until the original name is back.
                let saved = quote(fixtures.url(name + "-paths").path)
                walk = """
                \(swap)
                \(quote(pinned)) "$@" > \(saved)
                /bin/mv \(quote(path)) \(quote(other))
                /bin/mv \(quote(old)) \(quote(path))
                /bin/cat \(saved)
                """
            case "empty": walk = swap + "\nexit 1"
            case "input": walk = "exec \(quote(pinned)) \"$@\""
            default:
                // Force the replacement's real ignore rules even if the
                // ordinary walker is anchored to its working directory.
                walk = """
                \(swap)
                exec \(quote(pinned)) --files -0 -- \(quote(path))
                """
            }
            let trace = name + "-reads"
            try fixtures.text(trace, "")
            let script = """
            case " $* " in
              *" --files "*)
                \(walk)
                exit 0 ;;
            esac
            echo read >> \(quote(fixtures.url(trace).path))
            \(phase == "input" ? swap : "")
            exec \(quote(pinned)) "$@"
            """
            let json = try await request(name, path, "HIT", ["include": "sub/*.txt"], script: script,
                                         walkDirectory: phase == "launch" ? fixtures.url(name + "-other") : nil)
            let reads = try String(contentsOf: fixtures.url(trace), encoding: .utf8)
            if phase == "restored" && json["error"] == nil {
                // An early identity check can also reject the swap at launch.
                let rows = json["matches"] as? [JSON]
                checks.check(reads == "read\n" && json["complete"] as? Bool == true && rows?.count == 1 &&
                             rows?.first?["text"] as? String == "HIT public" &&
                             rows?.first?["file"] as? String == path + "/sub/public.txt", "walk switched roots")
            } else {
                checks.check((json["error"] as? String)?.contains("root changed") == true &&
                             json["matches"] == nil && json["files"] == nil, "accepted a replaced root")
                checks.check(reads == (phase == "input" ? "read\n" : ""), "searched a stale path")
            }
        }
    }

    private func shortWalkRecords() async throws {
        // 500 eight-byte records fit in one small pipe write. Expanded paths
        // exceed the batch cap, but only the last file needs a search child.
        let name = String(repeating: "w", count: 220)
        let path = fixtures.url(name).path
        var records = ""
        var expandedBytes = 0
        for i in 100...599 {
            try fixtures.text("\(name)/d/\(i)", i == 599 ? "HIT last\n" : "\0")
            records += "./d/\(i)\0"
            expandedBytes += "\(path)/d/\(i)\0".utf8.count
        }
        guard expandedBytes > 131_072 else {
            throw PackStoreError("short walk records expanded to only \(expandedBytes) bytes")
        }
        try fixtures.text("short-list", records)
        let quote = PackLaunchers.shQuote
        let script = """
        case " $* " in
          *" --files "*) exec /bin/cat \(quote(fixtures.url("short-list").path)) ;;
        esac
        exec \(quote(pinned)) "$@"
        """
        let json = try await request("short-walk-records", path, "HIT", ["include": "d/*"], script: script)
        let rows = json["matches"] as? [JSON]
        checks.check(json["complete"] as? Bool == true && rows?.count == 1 &&
                     rows?.first?["file"] as? String == path + "/d/599" &&
                     rows?.first?["text"] as? String == "HIT last", "short walk records lost a batch")
    }

    private func cleanup() async throws {
        let quote = PackLaunchers.shQuote
        let path = fixtures.url("paused").path
        try fixtures.text("paused/sub/input", "HIT\n")
        try fixtures.write("walk-list", Data(String(repeating: path + "/sub/input\0", count: 2048).utf8))
        let batch = """
        case " $* " in
          *" --files "*) /bin/cat \(quote(fixtures.url("walk-list").path)) ;;
        esac
        exec /bin/sleep 15
        """
        _ = try await request("suspended-walk", path, "HIT", ["include": "sub/*"],
                              fault: "cancel-batch", script: batch)

        let pidFile = fixtures.url("pipe-holder").path
        let orphan = """
        /bin/sleep 15 &
        echo "$!" > \(quote(pidFile))
        /bin/sleep 0.05
        exit 0
        """
        let json = try await request("inherited-pipe", path, "HIT", fault: "timeout", script: orphan)
        checks.check((json["error"] as? String)?.contains("timed out") == true, "lost pipe deadline")
        let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
        guard let pid = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else {
            throw PackStoreError("missing pipe holder")
        }
        let until = ProcessInfo.processInfo.systemUptime + 1
        while kill(pid, 0) == 0 && !PackProcessTable.isZombie(pid) && ProcessInfo.processInfo.systemUptime < until {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        checks.check((kill(pid, 0) == -1 && errno == ESRCH) || PackProcessTable.isZombie(pid), "live pipe holder")
    }
}
