import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension DiscoverySearch {
    // The pathname can be swapped just for Process.run(). Check the cwd
    // actually acquired by the child, then exec in that same directory.
    #if canImport(Glibc)
    private static let statCWD = "actual=$(/usr/bin/stat -c '%d:%i' .) || exit 125\n"
    #else
    private static let statCWD = "actual=$(/usr/bin/stat -f '%Ud:%Ui' .) || exit 125\n"
    #endif
    static let walkScript = statCWD + """
    [ "$actual" = "$1" ] || exit 125
    shift
    exec "$@"
    """

    static func walkIdentity(_ pinned: stat) -> String {
        #if canImport(Glibc)
        return "\(pinned.st_dev):\(pinned.st_ino)"
        #else
        return "\(UInt32(bitPattern: pinned.st_dev)):\(pinned.st_ino)"
        #endif
    }

    /// Multiplex both pipes with one reusable buffer. Each ready descriptor
    /// gets at most one read per poll, including when stderr is already full.
    func runChild(_ executable: String, managed: Bool, args: [String], format: DiscoveryStream.Format,
                  input: (handle: FileHandle, path: String)? = nil,
                  walkRoot: stat? = nil,
                  verifyRoot: (() throws -> Void)? = nil,
                  batch: (([String]) async throws -> Void)? = nil) async throws {
        try checkTime()
        let child = DiscoveryTools.searchProcess(executable, arguments: args)
        if format == .walk {
            guard let walkRoot, verifyRoot != nil, batch != nil else {
                throw Failure.invalid("Cannot verify the search root.")
            }
            child.currentDirectoryURL = testing?.walkDirectory ?? URL(fileURLWithPath: resolved, isDirectory: true)
            child.executableURL = URL(fileURLWithPath: "/bin/sh")
            child.arguments = ["-p", "-c", Self.walkScript, "briglia-walk", Self.walkIdentity(walkRoot), executable] + args
        }
        if let input { child.standardInput = input.handle }
        let out = Pipe(), err = Pipe()
        child.standardOutput = out
        child.standardError = err
        try verifyRoot?()
        do { try child.run() } catch {
            if startedSearch { throw Failure.partial("Could not launch the next search batch.") }
            throw Failure.unavailable("Ripgrep launch failed.")
        }
        // A launcher can exit while a descendant still holds our pipes.
        // Only remember a distinct child-led group observed while live.
        let pid = child.processIdentifier
        let ownsGroup = pid > 1 && pid != getpgrp() && getpgid(pid) == pid
        let first = !startedSearch
        let initialTotal = results.total
        startedSearch = true
        register?(child)
        testing?.didStart(child)
        let priorStderr = buffers.stderr
        defer {
            try? out.fileHandleForReading.close()
            try? err.fileHandleForReading.close()
            buffers.stderr = priorStderr
            unregister?(child)
        }

        let stream = DiscoveryStream(format, self, inputPath: input?.path)
        var diagnostic = Data()
        var sawOutput = false
        var sawError = false
        var chunk = [UInt8](repeating: 0, count: DiscoveryBuffers.chunk)
        var fds = [out, err].map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        let readFailure = Failure.partial("Could not read the search engine output.")
        do {
            try verifyRoot?()
            while fds[0].fd >= 0 || fds[1].fd >= 0 {
                try checkTime()
                let ready = poll(&fds, 2, 10)
                if ready < 0 && errno == EINTR { continue }
                if ready < 0 { throw readFailure }
                if ready == 0 {
                    await Task.yield()
                    continue
                }
                for i in fds.indices where fds[i].fd >= 0 && fds[i].revents != 0 {
                    let n = read(fds[i].fd, &chunk, DiscoveryBuffers.chunk)
                    if n < 0 && errno == EINTR { continue }
                    guard n >= 0 else { throw readFailure }
                    if n == 0 { fds[i].fd = -1; continue }
                    if i == 1 {
                        sawError = true
                        let keep = min(n, DiscoveryBuffers.chunk - buffers.stderr)
                        if keep > 0 {
                            chunk.withUnsafeBufferPointer { diagnostic.append($0.baseAddress!, count: keep) }
                        }
                        buffers.stderr += keep
                        try buffers.observe(chunk: n, record: stream.record.count)
                    } else {
                        sawOutput = true
                        try verifyRoot?()
                        var offset = 0
                        while offset < n {
                            offset = try chunk.withUnsafeBufferPointer {
                                try stream.consume($0.baseAddress!, from: offset, count: n)
                            }
                            if let batch, stream.batchReady {
                                buffers.walker = chunk.count + stream.record.count
                                try await batch(stream.paths)
                                stream.paths.removeAll(keepingCapacity: true)
                                buffers.paths = 0
                                buffers.walker = 0
                            }
                        }
                    }
                }
            }
            while child.isRunning {
                try checkTime()
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            try checkTime()
            try verifyRoot?()
        } catch {
            if child.isRunning { await ProcessTree.terminate(child, graceNanos: 100_000_000) }
            if ownsGroup && !child.isRunning && kill(pid, 0) == -1 && errno == ESRCH {
                _ = kill(-pid, SIGKILL)
            }
            // Bound the wait for Foundation's reaper after escalation. A
            // cancelled task's sleep throws immediately, so yield instead.
            let reapUntil = ProcessInfo.processInfo.systemUptime + 1
            while child.isRunning && ProcessInfo.processInfo.systemUptime < reapUntil {
                await Task.yield()
            }
            throw error
        }

        stream.finish()
        guard child.terminationReason == .exit else { throw Failure.partial("Search engine interrupted.") }
        let code = child.terminationStatus
        if format == .walk && code == 125 {
            throw Failure.invalid("Search root changed. Retry the search.")
        }
        if managed && first && !sawOutput {
            if code == PackRun.exitInstalling || code == PackRun.exitFailure {
                startedSearch = false
                let state = code == PackRun.exitInstalling ? "installing" : "unavailable or refused"
                throw Failure.unavailable("Managed ripgrep \(state).")
            }
        }
        if code != 0 && code != 1 || sawError {
            // Diagnostics may include arbitrary file contents, args and
            // secrets. Only report a classification, never the raw bytes.
            let diagnosticText = String(decoding: diagnostic, as: UTF8.self).lowercased()
            if diagnosticText.contains("regex parse error") || diagnosticText.contains("regex error") {
                throw Failure.invalid("Invalid regex pattern. Check ripgrep syntax.")
            }
            if type != nil && (diagnosticText.contains("file type") || diagnosticText.contains("unknown type")) {
                throw Failure.invalid("Unsupported ripgrep type. Use an include glob.")
            }
            let emptyWalk = first && !direct && code == 1 && results.total == initialTotal &&
                buffers.stderr < DiscoveryBuffers.chunk && Self.emptyScopeNotice(diagnosticText)
            if !emptyWalk {
                incomplete("Ripgrep search error reading files or walking directories.")
            }
        }
        if code == 0 && (!stream.validOutput || (format == .json && results.total == initialTotal)) {
            incomplete("Missing or malformed search engine records.")
        }
        if let batch, !stream.paths.isEmpty {
            try await batch(stream.paths)
            buffers.paths = 0
        }
    }

    // Some rg versions warn on an empty walk. Accept only the standalone
    // notice so a read error alongside it still makes the search incomplete.
    private static func emptyScopeNotice(_ diagnostic: String) -> Bool {
        let notice = "no files were searched, which means ripgrep probably applied a filter you didn't expect."
        let hint = "\nrunning with --debug will show why files are being skipped."
        var text = diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("rg: ") { text.removeFirst(4) }
        return text == notice || text == notice + hint
    }
}

/// Paths are NUL-terminated. A count is path NUL decimal LF. Only JSON
/// records use LF on its own, so file names can contain arbitrary newlines.
final class DiscoveryStream {
    enum Format { case walk, paths, counts, json }
    let format: Format
    let search: DiscoverySearch
    let inputPath: String?
    private(set) var record = Data()
    private var skipping = false
    private var countPath: String?
    private var delimiter: UInt8
    private(set) var validOutput = false
    var paths: [String] = []

    init(_ format: Format, _ search: DiscoverySearch, inputPath: String?) {
        self.format = format
        self.search = search
        self.inputPath = inputPath
        delimiter = format == .json ? 10 : 0
    }

    var batchReady: Bool { format == .walk && search.buffers.paths >= 32 * 1024 }

    func consume(_ bytes: UnsafePointer<UInt8>, from start: Int, count: Int) throws -> Int {
        var pos = start
        let capacity = format == .json ? DiscoveryBuffers.record : DiscoveryBuffers.path
        try search.buffers.observe(chunk: count, record: record.count)
        while pos < count {
            let length = DiscoveryBuffers.prefixLength(bytes + pos, count: count - pos, until: delimiter)
            if !skipping {
                if record.count + length > capacity {
                    skipping = true
                    search.incomplete("Oversized search record skipped.")
                    record.removeAll()
                } else {
                    record.append(bytes + pos, count: length)
                    try search.buffers.observe(chunk: count, record: record.count)
                }
            }
            pos += length
            if pos == count { break }
            try search.checkTime()
            if format == .counts && delimiter == 0 {
                countPath = skipping ? nil : path()
                delimiter = 10
            } else {
                if !skipping {
                    #if canImport(ObjectiveC)
                    try autoreleasepool { try emit() }
                    #else
                    try emit()
                    #endif
                }
                if format == .counts { delimiter = 0; countPath = nil }
            }
            record.removeAll(keepingCapacity: true)
            skipping = false
            pos += 1
            // A short relative record can expand to a full absolute path.
            // Yield at a delimiter so only one path can overshoot the threshold.
            if batchReady { break }
        }
        return pos
    }

    func finish() {
        if skipping || !record.isEmpty || (format == .counts && delimiter != 0) {
            search.incomplete("Incomplete search record.")
        }
    }

    private func path() -> String? {
        guard let value = String(data: record, encoding: .utf8),
              let raw = sourcePath(value),
              search.direct ? raw.utf8.elementsEqual(search.resolved.utf8) : search.relativePath(raw) != nil else {
            search.incomplete("Invalid path record.")
            return nil
        }
        return raw
    }

    private func sourcePath(_ raw: String) -> String? {
        if format == .walk && raw.utf8.first != 47 {
            let relative = raw.utf8.starts(with: [46, 47]) ? String(decoding: raw.utf8.dropFirst(2), as: UTF8.self) : raw
            return (search.resolved == "/" ? "/" : search.resolved + "/") + relative
        }
        guard let inputPath else { return raw }
        return raw == "<stdin>" ? inputPath : nil
    }

    private func emit() throws {
        switch format {
        case .json:
            if try search.jsonRecord(record, sourcePath: sourcePath) { validOutput = true }
            else { search.incomplete("Malformed search record.") }
        case .counts:
            if record.last == 13 { record.removeLast() }
            guard let path = countPath, let display = try search.displayPath(path),
                  let n = Int(String(decoding: record, as: UTF8.self)), n > 0 else {
                search.incomplete("Malformed count record.")
                return
            }
            validOutput = true
            try search.add(.init(file: search.file(display), count: n))
        case .walk, .paths:
            guard let path = path() else { return }
            validOutput = true
            guard let display = try search.displayPath(path) else { return }
            if format == .walk {
                let cost = path.utf8.count + 1
                guard search.buffers.paths + cost <= DiscoveryBuffers.batch else {
                    throw DiscoverySearch.Failure.partial("Path batch limit reached.")
                }
                search.buffers.paths += cost
                try search.buffers.observe(record: record.count)
                paths.append(path)
            } else {
                try search.add(.init(file: search.file(display)))
            }
        }
    }
}
