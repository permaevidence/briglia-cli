import Foundation

/// Discovery tools: grep, glob, list_dir, list_recent_files.
/// Search and listing leave the inspected files untouched.
enum DiscoveryTools {
    @TaskLocal static var testing: DiscoveryTestDependencies?

    static let maxResults = 100
    static let maxResultsHardCap = 500
    static let maxLineLength = 2000
    /// Upper bound on parsed output lines when computing totals — keeps a
    /// pathological match-everything grep from ballooning memory.
    static let parseBound = 5000

    static let bakedInIgnores: Set<String> = [
        ".git", "node_modules", "__pycache__", ".venv", "venv",
        "dist", "build", ".build", ".swiftpm", "DerivedData",
        ".next", ".nuxt", ".turbo", ".cache", ".DS_Store",
        "target", "out", "coverage", ".pytest_cache", ".mypy_cache",
        ".idea", ".vscode"
    ]

    struct OpResult {
        let content: String
    }

    // MARK: - grep

    enum GrepOutputMode: String {
        case content
        case filesWithMatches = "files_with_matches"
        case count
    }

    /// Search file contents for a pattern.
    /// - Parameters:
    ///   - pattern: regex pattern
    ///   - searchPath: directory root (absolute path)
    ///   - include: optional glob filter (e.g. "*.swift")
    ///   - type: optional ripgrep type filter (e.g. "swift", "ts"); requires ripgrep
    ///   - outputMode: .content (default, match lines), .filesWithMatches (paths only), .count (matches-per-file)
    ///   - caseInsensitive: case-insensitive matching (-i)
    ///   - multiline: allow patterns to span newlines. Content mode requires ripgrep.
    ///   - contextBefore/contextAfter: number of lines of surrounding context (content mode only)
    ///   - maxResults: cap on returned lines/files (default 100)
    ///   - registerProcess/unregisterProcess: hooks into ToolExecutor's running-process
    ///     registry so turn-cancel and app-shutdown sweeps can kill the rg subprocess
    static func grep(
        pattern: String,
        searchPath: String,
        include: String? = nil,
        type: String? = nil,
        outputMode: GrepOutputMode = .content,
        caseInsensitive: Bool = false,
        multiline: Bool = false,
        contextBefore: Int = 0,
        contextAfter: Int = 0,
        maxResults: Int = DiscoveryTools.maxResults,
        registerProcess: ((Process) -> Void)? = nil,
        unregisterProcess: ((Process) -> Void)? = nil
    ) async -> OpResult {
        let path = FilesystemTools.normalizePath(searchPath)
        guard path.utf8.count <= DiscoveryBuffers.path else { return DiscoverySearch.error("Search path too long") }
        guard FilesystemTools.isAbsolute(path) else {
            return DiscoverySearch.error("search path must be absolute: \(path)")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return DiscoverySearch.error("search path does not exist: \(path)")
        }
        return await DiscoverySearch.run(
            root: path, direct: !isDir.boolValue, pattern: pattern, mode: outputMode,
            include: include, type: type, insensitive: caseInsensitive, multiline: multiline,
            before: contextBefore, after: contextAfter, limit: maxResults,
            register: registerProcess, unregister: unregisterProcess
        )
    }

    // MARK: - glob

    /// Find files by glob pattern. Basename-only patterns match immediate children;
    /// path-qualified or ** patterns match relative paths under the search root.
    static func glob(
        pattern: String,
        searchPath: String? = nil,
        maxResults: Int = DiscoveryTools.maxResults,
        registerProcess: ((Process) -> Void)? = nil,
        unregisterProcess: ((Process) -> Void)? = nil
    ) async -> OpResult {
        let root: String
        if let searchPath {
            root = FilesystemTools.normalizePath(searchPath)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser.path
        }
        guard root.utf8.count <= DiscoveryBuffers.path else { return DiscoverySearch.error("Search path too long") }
        guard FilesystemTools.isAbsolute(root) else {
            return DiscoverySearch.error("search path must be absolute: \(root)")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
            return DiscoverySearch.error("search path does not exist or is not a directory: \(root)")
        }

        return await DiscoverySearch.run(
            root: root, direct: false, pattern: pattern, mode: nil, include: pattern,
            limit: maxResults, register: registerProcess, unregister: unregisterProcess
        )
    }

    // MARK: - list_dir

    /// Flat listing of a directory's immediate contents (non-recursive).
    /// Collects all visible entries (bounded by parseBound and a 30s budget),
    /// sorts by name, then applies offset + cap — so pagination is deterministic
    /// and total_entries reflects the real visible count.
    static func listDir(
        path rawPath: String,
        ignore extraIgnores: [String]? = nil,
        includeHidden: Bool = false,
        includeIgnored: Bool = false,
        maxResults requestedMax: Int = DiscoveryTools.maxResults,
        offset: Int = 0
    ) async -> OpResult {
        let path = FilesystemTools.normalizePath(rawPath)
        guard FilesystemTools.isAbsolute(path) else {
            return OpResult(content: jsonError("path must be absolute: \(rawPath)"))
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            var message = "path does not exist: \(path)"
            let suggestions = didYouMean(for: path)
            if !suggestions.isEmpty {
                message += ". Did you mean: \(suggestions.joined(separator: ", "))"
            }
            return OpResult(content: jsonError(message))
        }
        guard isDir.boolValue else {
            return OpResult(content: jsonError("path is a file, not a directory: \(path) — use read_file for file contents"))
        }

        var ignores = bakedInIgnores
        if let extraIgnores { ignores.formUnion(extraIgnores) }
        let maxEntries = min(max(1, requestedMax), maxResultsHardCap)
        let startIndex = max(0, offset)

        let rootURL = URL(fileURLWithPath: path, isDirectory: true)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants]
        if !includeHidden { options.insert(.skipsHiddenFiles) }

        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(keys),
            options: options,
            errorHandler: { _, error in enumerationError = error; return true }
        ) else {
            return OpResult(content: jsonError("failed to list \(path)"))
        }

        let deadline = Date().addingTimeInterval(30)
        var collected: [(name: String, sortKey: String, url: URL)] = []
        var ignoredNames: Set<String> = []
        var totalIsLowerBound = false
        var warnings: [String] = []
        var scanned = 0

        for case let url as URL in enumerator {
            scanned += 1
            if scanned % 256 == 0 {
                if Task.isCancelled {
                    return OpResult(content: jsonError("list_dir was cancelled"))
                }
                if Date() > deadline {
                    totalIsLowerBound = true
                    warnings.append("directory walk exceeded the 30s budget — listing is partial")
                    break
                }
            }
            let name = url.lastPathComponent
            if ignores.contains(name) {
                ignoredNames.insert(name)
                if !includeIgnored { continue }
            }
            if collected.count >= parseBound {
                totalIsLowerBound = true
                warnings.append("directory has more than \(parseBound) visible entries — totals are a lower bound")
                break
            }
            collected.append((name, name.lowercased(), url))
        }

        if collected.isEmpty, let error = enumerationError {
            return OpResult(content: jsonError("failed to list \(path): \(error.localizedDescription)"))
        }
        if let error = enumerationError {
            warnings.append("some entries could not be read: \(error.localizedDescription)")
        }

        collected.sort { $0.sortKey < $1.sortKey }
        let total = collected.count
        let slice = collected.dropFirst(startIndex).prefix(maxEntries)
        let truncated = totalIsLowerBound || startIndex + slice.count < total

        let iso = ISO8601DateFormatter()
        var entries: [[String: Any]] = []
        entries.reserveCapacity(slice.count)
        for item in slice {
            var entry: [String: Any] = ["name": item.name, "path": item.url.path]
            if let rv = try? item.url.resourceValues(forKeys: keys) {
                if rv.isSymbolicLink == true {
                    entry["type"] = "symlink"
                    if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: item.url.path) {
                        entry["target"] = target
                        var targetIsDir: ObjCBool = false
                        let resolved = item.url.resolvingSymlinksInPath().path
                        if FileManager.default.fileExists(atPath: resolved, isDirectory: &targetIsDir) {
                            entry["target_type"] = targetIsDir.boolValue ? "dir" : "file"
                        } else {
                            entry["target_type"] = "missing"
                        }
                    }
                } else if rv.isDirectory == true {
                    entry["type"] = "dir"
                } else if rv.isRegularFile == true {
                    entry["type"] = "file"
                    if let size = rv.fileSize { entry["size_bytes"] = size }
                } else {
                    entry["type"] = "other"
                }
                if let mtime = rv.contentModificationDate {
                    entry["mtime"] = iso.string(from: mtime)
                }
            } else {
                entry["type"] = "unknown"
                entry["stat_failed"] = true
            }
            entries.append(entry)
        }

        var payload: [String: Any] = [
            "success": true,
            "path": path,
            "entries": entries,
            "count": entries.count,
            "offset": startIndex,
            "total_entries": total,
            "truncated": truncated
        ]
        if totalIsLowerBound { payload["total_is_lower_bound"] = true }
        if !ignoredNames.isEmpty {
            payload[includeIgnored ? "ignored_included" : "ignored"] = ignoredNames.sorted()
        }
        if !includeHidden { payload["hidden_skipped"] = true }
        if !warnings.isEmpty { payload["warnings"] = warnings }
        return OpResult(content: jsonString(payload))
    }

    /// Up to 3 fuzzy name suggestions from the parent directory of a nonexistent path.
    /// Fuzzy "Did you mean" suggestions for a missing path: case-insensitive bidirectional
    /// substring match against the parent directory, up to 3 results. Shared with read_file.
    static func didYouMean(for path: String) -> [String] {
        let parent = (path as NSString).deletingLastPathComponent
        let base = (path as NSString).lastPathComponent.lowercased()
        guard !base.isEmpty,
              let names = try? FileManager.default.contentsOfDirectory(atPath: parent) else { return [] }
        return names.filter {
            let n = $0.lowercased()
            return n.contains(base) || (n.count >= 3 && base.contains(n))
        }.sorted().prefix(3).map { (parent as NSString).appendingPathComponent($0) }
    }

    // MARK: - list_recent_files

    static func listRecentFiles(limit: Int = 20, offset: Int = 0, filterOrigin: String? = nil) async -> OpResult {
        let origin: FilesLedger.Origin? = filterOrigin.flatMap { FilesLedger.Origin(rawValue: $0) }
        if let filterOrigin, origin == nil {
            return OpResult(content: jsonError("invalid filter_origin '\(filterOrigin)'. Valid values: edited, generated, telegram, email, download"))
        }
        let entries = await FilesLedger.shared.recentFiles(limit: limit, offset: offset, filterOrigin: origin)
        let total = await FilesLedger.shared.totalCount(filterOrigin: origin)
        let iso = ISO8601DateFormatter()
        let payload: [[String: Any]] = entries.map { e in
            var d: [String: Any] = [
                "path": e.path,
                "last_touched": iso.string(from: e.last_touched),
                "origin": e.origin.rawValue,
                "touch_count": e.touch_count
            ]
            if let desc = e.description { d["description"] = desc }
            return d
        }
        return OpResult(content: jsonString([
            "success": true,
            "files": payload,
            "returned": entries.count,
            "offset": offset,
            "total": total
        ]))
    }

    // MARK: - Helpers

    static func searchProcess(_ executable: String, arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        testing?.configure(process)
        return process
    }

    private static func jsonError(_ message: String) -> String {
        jsonString(["error": message])
    }

    private static func jsonString(_ dict: [String: Any]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{\"error\": \"failed to encode response\"}"
    }
}
