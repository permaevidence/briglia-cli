import Foundation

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
            // A plain basename is an rg file type, which respects ignore
            // rules. Multiple --type selectors would form a union, so use
            // the walk below for intersections and root-relative filters.
            if let name = filter?.source, type == nil, !name.hasPrefix("."),
               name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                   (97...122).contains($0) || [45, 46, 95].contains($0) }) {
                let selector = ["--type-add", "briglia:\(name)", "--type", "briglia"]
                try await runChild(executable, managed: managed, args: base + selector + search + [resolved], format: format)
                return
            }
        }

        var walk = base + ["--files", "-0"]
        if shallow { walk += ["--max-depth", "1"] }
        walk += ["--", resolved]
        if mode == nil {
            try await runChild(executable, managed: managed, args: walk, format: .paths)
            return
        }

        // Backpressure is the pipe itself. Pause the eligible-path walk
        // while a batch runs. Only these already-filtered files are explicit
        // inputs (rg would otherwise let a positive glob reopen an ignore).
        var searched = false
        try await runChild(executable, managed: managed, args: walk, format: .walk) { paths in
            var batch: [String] = []
            var bytes = 0
            for path in paths {
                guard RuntimeFS.kind(path) == .regular,
                      let real = PackStore.realPath(path), real.utf8.elementsEqual(path.utf8) else {
                    self.incomplete("An eligible file changed during the walk.")
                    continue
                }
                if bytes + path.utf8.count + 1 > 64 * 1024 || batch.count >= 512 {
                    try await self.runChild(executable, managed: managed, args: base + search + batch, format: format)
                    searched = true
                    batch.removeAll(keepingCapacity: true)
                    bytes = 0
                }
                batch.append(path)
                bytes += path.utf8.count + 1
            }
            if !batch.isEmpty {
                try await self.runChild(executable, managed: managed, args: base + search + batch, format: format)
                searched = true
            }
        }
        // Even an empty eligible set must reject a bad regex. The child
        // receives closed stdin, never the caller's terminal.
        if !searched && reason == nil {
            try await runChild(executable, managed: managed, args: base + search + ["-"], format: format)
        }
    }
}
