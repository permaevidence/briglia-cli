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
            try await replies()
            try await cancellation()
        case "reader":
            try await replacement()
            try await cleanup()
        default: return
        }
    }

    private func request(_ id: String, _ path: String, _ pattern: String, _ args: JSON = [:],
                         glob: Bool = false, fault: String = "", script: String? = nil) async throws -> JSON {
        checks.current = "\(mode)/\(id)"
        let deps = DiscoveryTestDependencies(fixtures: fixtures, fault: fault)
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
