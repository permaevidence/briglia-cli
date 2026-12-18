import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension DiscoverySearch {
    func native() throws {
        engine = "native"
        testing?.enteredNative()
        try checkTime()
        guard type == nil else { throw Failure.invalid("Type filters require ripgrep. Use an include glob.") }
        guard !multiline || mode != .content else {
            throw Failure.invalid("Native multiline content requires ripgrep. Use count or files_with_matches.")
        }
        let regex: NSRegularExpression?
        if mode != nil {
            var options: NSRegularExpression.Options = insensitive ? [.caseInsensitive] : []
            if multiline { options.insert(.dotMatchesLineSeparators) }
            regex = try? NSRegularExpression(pattern: pattern, options: options)
            guard regex != nil else { throw Failure.invalid("Invalid regex pattern") }
        } else { regex = nil }

        // ICU can call back at every candidate position. A short exact
        // literal has no backtracking and stops at the first hit in a bounded
        // line. Keep progress callbacks for all other regex work.
        let literal = regex != nil && !multiline && !insensitive && pattern.utf8.count <= 64 &&
            NSRegularExpression.escapedPattern(for: pattern) == pattern
        let options: NSRegularExpression.MatchingOptions = literal ? [] : .reportProgress
        var rootInfo = stat()
        guard lstat(resolved, &rootInfo) == 0 else { throw Failure.partial("Cannot read the search root.") }
        if direct {
            try candidate(resolved, expected: rootInfo, regex: regex, options: options)
            return
        }
        let walkError = "Could not read part of the directory walk."
        if testing?.canEnumerate(URL(fileURLWithPath: resolved), errorHandler: { _, _ in
            self.incomplete(walkError)
            return true
        }) == false { throw Failure.partial(walkError) }

        func walk(_ path: String, expected: stat, depth: Int) throws {
            guard depth < 256 else { incomplete("Directory depth limit reached."); return }
            let fd = openVerified(path, expected: expected, directory: true)
            guard fd >= 0 else { incomplete(walkError); return }
            guard let dir = fdopendir(fd) else { close(fd); incomplete(walkError); return }
            defer { closedir(dir) }
            while true {
                try checkTime()
                errno = 0
                guard let entry = readdir(dir) else {
                    if errno != 0 { incomplete(walkError) }
                    return
                }
                let size = MemoryLayout.size(ofValue: entry.pointee.d_name)
                let child = withUnsafePointer(to: entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: size) { String(validatingUTF8: $0) }
                }
                guard let child else { incomplete("Invalid filename encoding."); continue }
                if child.hasPrefix(".") { continue }
                var info = stat()
                guard fstatat(fd, child, &info, AT_SYMLINK_NOFOLLOW) == 0 else { incomplete(walkError); continue }
                #if os(macOS)
                if info.st_flags & UInt32(UF_HIDDEN) != 0 { continue }
                #endif
                let full = path == "/" ? "/" + child : path + "/" + child
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    if !shallow && !DiscoveryTools.bakedInIgnores.contains(child) {
                        try walk(full, expected: info, depth: depth + 1)
                    }
                case S_IFREG: try candidate(full, expected: info, regex: regex, options: options)
                default: continue
                }
            }
        }
        try walk(resolved, expected: rootInfo, depth: 0)
    }

    // Compare the opened object with the no-follow stat relative to the
    // parent we enumerated. A changed ancestor cannot redirect the read.
    private func openVerified(_ path: String, expected: stat, directory: Bool) -> Int32 {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : O_NONBLOCK)
        let fd = open(path, flags)
        guard fd >= 0 else { return -1 }
        var actual = stat()
        guard fstat(fd, &actual) == 0, actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino,
              actual.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else {
            close(fd)
            return -1
        }
        return fd
    }

    private func candidate(_ path: String, expected: stat, regex: NSRegularExpression?,
                           options: NSRegularExpression.MatchingOptions) throws {
        guard let display = try displayPath(path) else { return }
        guard let regex else { try add(.init(file: file(display))); return }
        let failure = "Could not read all eligible files."
        do { try testing?.beforeRead(URL(fileURLWithPath: path)) }
        catch { incomplete(failure); return }
        let fd = openVerified(path, expected: expected, directory: false)
        guard fd >= 0 else { incomplete(failure); return }
        defer { close(fd); buffers.context = 0 }

        var pending: [DiscoveryResults.Row] = []
        var oldest = 0
        var number = 0, hits = 0, following = 0
        var record = Data()
        var skipping = false
        let tooLong = "Native record exceeds the buffer limit."
        func consume(terminated: Bool) throws {
            #if canImport(ObjectiveC)
            try autoreleasepool { try matchRecord(terminated: terminated) }
            #else
            try matchRecord(terminated: terminated)
            #endif
        }
        func matchRecord(terminated: Bool) throws {
            number += 1
            defer { record.removeAll(keepingCapacity: true); skipping = false }
            if skipping { following = max(0, following - 1); return }
            if terminated && record.last == 13 { record.removeLast() }
            let text = String(data: record, encoding: .utf8)
            var matched = false
            var hit: Range<String.Index>?
            if let text {
                let range = NSRange(location: 0, length: text.utf16.count)
                regex.enumerateMatches(in: text, options: options, range: range) { result, flags, stop in
                    if flags.contains(.progress) { self.testing?.matching(.native) }
                    if flags.contains(.internalError) {
                        self.incomplete("Regex engine error.")
                        stop.pointee = true
                    } else if let result {
                        matched = true
                        hits += 1
                        if self.mode == .content { hit = Range(result.range, in: text) }
                        if !self.multiline || self.mode == .filesWithMatches { stop.pointee = true }
                    }
                    if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= self.deadline { stop.pointee = true }
                }
            } else if !multiline && !insensitive && !pattern.isEmpty &&
                        NSRegularExpression.escapedPattern(for: pattern) == pattern {
                // A literal can be verified in the original bytes. Repairing
                // UTF-8 before running ICU could manufacture a regex match.
                matched = record.range(of: Data(pattern.utf8)) != nil
                if matched { hits += 1 }
            } else {
                incomplete("Invalid UTF-8 prevented native regex matching. Try a literal or ripgrep.")
            }
            try checkTime()
            guard mode == .content, matched || following > 0 || before > 0 else { return }
            var preview = DiscoveryPreview.unavailable
            if let text, !matched || hit != nil { preview = previews.text(text[...], hit: hit) }
            let item = DiscoveryResults.Row(file: file(display), line: number, text: preview, match: matched)
            if matched {
                for i in pending.indices {
                    let prior = pending[(oldest + i) % pending.count]
                    if number - prior.line <= before { try add(prior) }
                }
                pending.removeAll(keepingCapacity: true)
                oldest = 0
                buffers.context = 0
                try add(item)
                following = after
            } else if following > 0 {
                try add(item)
                following -= 1
            } else {
                if pending.count == before { buffers.context -= pending[oldest].cost }
                guard buffers.context + item.cost <= DiscoveryBuffers.pending else {
                    throw Failure.partial("Context buffer limit reached. Request fewer lines.")
                }
                if pending.count == before {
                    pending[oldest] = item
                    oldest = (oldest + 1) % before
                } else {
                    pending.append(item)
                }
                buffers.context += item.cost
                try buffers.observe()
            }
        }

        // Split bytes, never Characters (Swift treats CRLF as one Character).
        // Multiline count/files use one bounded whole-file regex subject.
        var chunk = [UInt8](repeating: 0, count: DiscoveryBuffers.chunk)
        try chunk.withUnsafeMutableBufferPointer { buffer in
            let bytes = buffer.baseAddress!
            var first = true
            while true {
                try checkTime()
                let n = read(fd, bytes, buffer.count)
                if n < 0 && errno == EINTR { continue }
                if n < 0 { incomplete(failure); return }
                if n == 0 {
                    if !record.isEmpty || skipping { try consume(terminated: false) }
                    break
                }
                if first && memchr(bytes, 0, min(4096, n)) != nil { return }
                first = false
                var pos = 0
                while pos < n {
                    let length = multiline ? n - pos :
                        DiscoveryBuffers.prefixLength(bytes + pos, count: n - pos, until: 10)
                    if !skipping {
                        if record.count + length > DiscoveryBuffers.native {
                            incomplete(tooLong)
                            if multiline { return }
                            skipping = true
                            record.removeAll()
                        } else {
                            record.append(bytes + pos, count: length)
                            try buffers.observe(chunk: n, native: record.count)
                        }
                    }
                    pos += length
                    if pos == n { break }
                    try consume(terminated: true)
                    pos += 1
                    if mode == .filesWithMatches && hits > 0 { break }
                }
                if mode == .filesWithMatches && hits > 0 { break }
            }
            if mode != .content && hits > 0 { try add(.init(file: file(display), count: hits)) }
        }
    }
}
