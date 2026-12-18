import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension DiscoverySearch {
    func selectEngine() async throws {
        if let testing, testing.systemDirectories == nil {
            if let executable = testing.executable {
                try await ripgrep(executable, managed: false)
            } else { try native() }
            return
        }

        do {
            try await managedSearch()
            return
        } catch Failure.unavailable(let why) {
            fallback = why
        }
        let directories = testing?.systemDirectories ?? ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let store = PackStore.realPath(PackStorePaths.root.path) ?? PackStorePaths.root.path
        for directory in directories {
            let path = directory + "/rg"
            guard FileManager.default.isExecutableFile(atPath: path),
                  let real = PackStore.realPath(path), RuntimeFS.kind(real) == .regular,
                  !real.hasPrefix(store + "/"), PackLaunchers.header(of: real) == nil else { continue }
            do {
                try await ripgrep(path, managed: false)
                return
            } catch Failure.unavailable {
                continue
            }
        }
        try native()
    }

    private func managedSearch() async throws {
        let path = RuntimePaths.binDir.appendingPathComponent("rg").path
        guard RuntimeFS.kind(path) == .regular, FileManager.default.isExecutableFile(atPath: path) else {
            throw Failure.unavailable("Managed ripgrep absent.")
        }
        let table = PackPinTable.compiled
        func launcher(_ binary: String) -> Data {
            Data(PackLaunchers.packLauncher(binary: binary, pack: "ripgrep", command: "rg",
                                            profile: AssistantProfile.selectedName, pins: table.digest).utf8)
        }
        let binary = PackInstaller.selfPath
        let invoked = URL(fileURLWithPath: CommandLine.arguments[0]).path
        var expected = [launcher(binary)]
        if invoked != binary && PackStore.realPath(invoked) == PackStore.realPath(binary) {
            expected.append(launcher(invoked))
        }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw Failure.unavailable("Managed ripgrep launcher unavailable.")
        }
        defer { try? handle.close() }
        guard let script = try? handle.read(upToCount: 1 + (expected.map(\.count).max() ?? 0)) else {
            throw Failure.unavailable("Managed ripgrep launcher unreadable.")
        }
        // The automatic-selection harness also installs stand-in launchers
        // for post-admission failures. Never admit a stale pack invocation.
        let standIn = testing?.systemDirectories != nil && script.range(of: Data("__pack-run".utf8)) == nil
        guard expected.contains(script) || standIn else {
            throw Failure.unavailable("Managed ripgrep launcher version mismatch.")
        }

        // Lock order is pin then generation. Keep the selection published
        // across the launcher's own admission (and every batch). A readiness
        // snapshot alone could race removal and make __pack-run ask to install.
        guard let selected = PackStore.select("ripgrep", table: table) else {
            throw Failure.unavailable("Managed ripgrep unavailable or not installed.")
        }
        let pin = selected.gen.pin
        let lock = PackFlock.take(PackStorePaths.pinFile(pin, "lock"), mode: .shared, create: false)
        guard case .locked(let publication) = lock else {
            if case .busy = lock { throw Failure.unavailable("Managed ripgrep installing or busy.") }
            throw Failure.unavailable("Managed ripgrep admission unavailable.")
        }
        defer { publication.release() }
        switch PackStore.admit("ripgrep", table: table) {
        case .admitted(let lease):
            defer { lease.release() }
            guard lease.selections["ripgrep"]?.gen.pin == pin else {
                throw Failure.unavailable("Managed ripgrep version changed.")
            }
            try await ripgrep(path, managed: true)
        case .notReady(_, .damaged), .notReady(_, .refused):
            throw Failure.unavailable("Managed ripgrep damaged or refused.")
        default:
            throw Failure.unavailable("Managed ripgrep admission unavailable.")
        }
    }

    private var baseArguments: [String] {
        var args = ["--no-config", "--crlf", "--color=never"]
        if !direct {
            // A positive type match can override rg's default hidden check.
            // Negative overrides prune both dotfiles and dot directories,
            // even for a type match or a project ignore re-inclusion.
            args += ["--glob", "!.*"]
            for name in DiscoveryTools.bakedInIgnores.sorted() {
                args += ["--glob", "!\(name)/"]
            }
        }
        if let type { args += ["--type", type] }
        return args
    }

    private var searchArguments: [String] {
        var args = ["--with-filename"]
        if insensitive { args.append("-i") }
        if multiline { args += ["-U", "--multiline-dotall"] }
        switch mode {
        case .content:
            args += ["--json", "--line-number"]
            if before > 0 { args += ["-B", String(before)] }
            if after > 0 { args += ["-A", String(after)] }
        case .count: args += ["-0", multiline ? "--count-matches" : "--count"]
        case .filesWithMatches: args += ["-0", "--files-with-matches"]
        case nil: break
        }
        return args + ["--", pattern]
    }

    private func ripgrep(_ executable: String, managed: Bool) async throws {
        let base = baseArguments
        let search = searchArguments
        let format: DiscoveryStream.Format = mode == .count ? .counts : mode == .content ? .json : .paths
        if mode != nil {
            if direct || filter == nil {
                try await runChild(executable, managed: managed, args: base + search + [resolved], format: format)
                return
            }
            // Simple basename globs (including **/ followed by a basename)
            // are rg types. Keep these searches on a single directory walk.
            // Multiple --type selectors would form a union, not an intersection.
            if let name = filter?.ripgrepBasename, type == nil {
                let selector = ["--type-add", "briglia:\(name)", "--type", "briglia"]
                try await runChild(executable, managed: managed, args: base + selector + search + [resolved], format: format)
                return
            }
        }

        var walk = base + ["--files", "-0"]
        if shallow { walk += ["--max-depth", "1"] }
        if mode == nil {
            try await runChild(executable, managed: managed, args: walk + ["--", resolved], format: .paths)
            return
        }

        // Walk "." from the child's working directory so a rename after
        // launch cannot redirect its ignore lookups to another tree.
        let directory = open(resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.partial("Cannot read the search root.") }
        defer { close(directory) }
        var pinned = stat()
        guard fstat(directory, &pinned) == 0 else { throw Failure.partial("Cannot verify the search root.") }
        let sameSpelling = root.utf8.elementsEqual(resolved.utf8)
        func verifyRoot() throws {
            var current = stat()
            func matches() -> Bool {
                current.st_mode & S_IFMT == S_IFDIR &&
                    current.st_dev == pinned.st_dev && current.st_ino == pinned.st_ino
            }
            guard lstat(resolved, &current) == 0, matches(),
                  sameSpelling || (fstatat(AT_FDCWD, root, &current, 0) == 0 && matches()) else {
                // Even earlier rows would now identify files in a different tree.
                throw Failure.invalid("Search root changed. Retry the search.")
            }
        }
        var searched = false
        func searchFiles(_ paths: [String]) async throws {
            for path in paths {
                try self.checkTime()
                guard let input = try self.openInput(path, under: directory, verifyRoot: verifyRoot) else {
                    self.incomplete("An eligible file changed or could not be read.")
                    continue
                }
                defer { try? input.handle.close() }
                try verifyRoot()
                guard try self.isText(input.handle.fileDescriptor) else { continue }
                try verifyRoot()
                // Sort by the opened object too. A later attributes lookup
                // through the original name could follow a replaced parent.
                self.inputDate = input.date
                defer { self.inputDate = nil }
                try await self.runChild(executable, managed: managed, args: base + search + ["-"],
                                        format: format, input: (input.handle, path))
                searched = true
            }
        }
        do {
            try await runChild(executable, managed: managed, args: walk + ["--", "."], format: .walk,
                               walkRoot: pinned, verifyRoot: verifyRoot, batch: searchFiles)
            // Even an empty eligible set must reject a bad regex. The child
            // receives closed stdin, never the caller's terminal.
            if !searched && reason == nil {
                try verifyRoot()
                try await runChild(executable, managed: managed, args: base + search + ["-"], format: format)
            }
        } catch {
            // A timeout or read failure can otherwise return earlier rows.
            if !Task.isCancelled { try verifyRoot() }
            throw error
        }
        try verifyRoot()
    }

    private func openInput(_ path: String, under rootFD: Int32,
                           verifyRoot: () throws -> Void) throws -> (handle: FileHandle, date: Date)? {
        guard let relative = relativePath(path) else { return nil }
        let parts = relative.utf8.split(separator: 47, omittingEmptySubsequences: false)
        guard let leaf = parts.last, !parts.contains(where: { $0.isEmpty || $0.first == 46 }) else { return nil }
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        var parent = rootFD
        defer { if parent != rootFD { close(parent) } }
        for component in parts.dropLast() {
            let name = String(decoding: component, as: UTF8.self)
            guard !DiscoveryTools.bakedInIgnores.contains(name) else { return nil }
            try verifyRoot()
            let next = openat(parent, name, flags | O_DIRECTORY)
            guard next >= 0 else { return nil }
            if parent != rootFD { close(parent) }
            parent = next
        }
        let name = String(decoding: leaf, as: UTF8.self)
        var prior = stat(), actual = stat()
        try verifyRoot()
        guard fstatat(parent, name, &prior, AT_SYMLINK_NOFOLLOW) == 0,
              prior.st_mode & S_IFMT == S_IFREG else { return nil }
        let fd = openat(parent, name, flags | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        guard fstat(fd, &actual) == 0, actual.st_mode & S_IFMT == S_IFREG,
              actual.st_dev == prior.st_dev, actual.st_ino == prior.st_ino else {
            close(fd)
            return nil
        }
        #if canImport(Glibc)
        let time = actual.st_mtim
        #else
        let time = actual.st_mtimespec
        #endif
        let date = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), date)
    }

    // Explicit inputs, including stdin, bypass rg's directory binary
    // detection. Screen the same descriptor without advancing its offset.
    private func isText(_ fd: Int32) throws -> Bool {
        testing?.screenedInputs += 1
        var chunk = [UInt8](repeating: 0, count: DiscoveryBuffers.chunk)
        var offset: off_t = 0
        var littleEndian: Bool?
        var expectingLowSurrogate = false
        func malformed() -> Bool {
            incomplete("Skipped malformed UTF-16 text.")
            return false
        }
        while true {
            // Fill the even-sized chunk across short reads so neither the
            // BOM nor a code unit can straddle two screening passes.
            var count = 0
            while count < chunk.count {
                try checkTime()
                let n = chunk.withUnsafeMutableBufferPointer {
                    pread(fd, $0.baseAddress! + count, $0.count - count, offset + off_t(count))
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 { incomplete("Could not read all eligible files."); return false }
                if n == 0 { break }
                count += n
            }
            try buffers.observe(chunk: count)
            if offset == 0 && count >= 2 {
                if chunk[0] == 0xff && chunk[1] == 0xfe { littleEndian = true }
                if chunk[0] == 0xfe && chunk[1] == 0xff { littleEndian = false }
            }
            if let littleEndian {
                // rg decodes the original BOM-bearing stdin. Screen for
                // decoded NUL and validate pairs, including across chunks.
                guard count.isMultiple(of: 2) else { return malformed() }
                var i = offset == 0 ? 2 : 0
                while i < count {
                    let hi = chunk[littleEndian ? i + 1 : i]
                    let lo = chunk[littleEndian ? i : i + 1]
                    guard expectingLowSurrogate == (0xdc...0xdf).contains(hi) else { return malformed() }
                    if hi == 0 && lo == 0 { return false }
                    expectingLowSurrogate = (0xd8...0xdb).contains(hi)
                    i += 2
                }
            } else if memchr(&chunk, 0, count) != nil { return false }
            if count < chunk.count { return expectingLowSurrogate ? malformed() : true }
            offset += off_t(count)
        }
    }
}

private extension DiscoveryFilter {
    var ripgrepBasename: String? {
        let name = source.hasPrefix("**/") ? String(source.dropFirst(3)) : source
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("**"),
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [42, 45, 46, 95].contains($0) }) else { return nil }
        return name
    }
}
