import Foundation

/// Selftests never reach the real package managers. On 2026-12-05 a planted
/// bug re-enabled `brew install ffmpeg` inside a packs selftest and the real
/// Homebrew relinked ffmpeg and its dependencies on the developer's Mac.
///
/// The same arrangement as scripts/test_tool_shims.py (the break runners and
/// gate steps use that one): a shim folder whose `brew`, `apt-get`, `apt`,
/// `dnf`, `pacman` and `sudo` refuse with a loud marker and exit 97, first on
/// PATH and named by the dev-only seam BRIGLIA_PACK_TEST_SHIMS. Under that
/// seam a development build resolves package managers only to the shims
/// (PackageManagerGuard), never to a host copy. Each shim logs every call to
/// the `calls.log` beside its folder (a fixed path written into the script,
/// so a child that drops the environment is still recorded). A runner's
/// complete shims are reused; a selftest started on its own creates its own
/// and, at exit, fails (status 3) if anything tried to install, upgrade or
/// link, or if the log cannot be read.
enum TestToolShims {
    /// Only the isolated development probes accept a shell stand-in.
    static let pythonHeader = "#!/bin/sh\n# briglia-test-python\n"

    /// Existing fixtures which need a real interpreter or git run the
    /// selected tool directly on macOS, never the Apple dispatcher.
    static func fixtureTool(_ name: String, linux: String) -> String {
        #if os(macOS)
        return PackCLT.developerTool(name) ?? "/nonexistent/briglia-test-\(name)"
        #else
        return linux
        #endif
    }

    static var python: String {
        #if os(macOS)
        return fixtureTool("python3", linux: "python3")
        #else
        return ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "python3"
        #endif
    }

    static var shellPython: String { RuntimeFS.shellQuote(fixtureTool("python3", linux: "python3")) }

    static let marker = "BRIGLIA-TEST-SHIM"
    static let names = ["brew", "apt-get", "apt", "dnf", "pacman", "sudo"]
    static let refusedStatus: Int32 = 97
    /// Kept identical to MUTATING in scripts/test_tool_shims.py (its
    /// selftest compares the two lists).
    static let mutatingVerbs = [
        "autoremove", "build-dep", "bundle", "cleanup", "dist-upgrade", "distro-sync", "downgrade",
        "download", "erase", "fetch", "full-upgrade", "install", "link", "ln", "makecache", "migrate",
        "pin", "postinstall", "purge", "reinstall", "remove", "rm", "swap", "switch", "tap", "uninstall",
        "unlink", "unpin", "untap", "update", "upgrade",
    ]

    nonisolated(unsafe) private static var ownedRoot: String?

    /// The shim script; `log` is written into it literally. Kept identical
    /// to SHIM_SCRIPT in scripts/test_tool_shims.py (checked there).
    static func script(log: String) -> String {
        """
        #!/bin/sh
        # Briglia test shim: never the real package manager (scripts/test_tool_shims.py, TestToolShims.swift).
        name=$(basename "$0")
        tool=$name
        kind=read-only
        sim=no
        for a in "$@"; do
          if [ "$name" = sudo ] && [ "$tool" = sudo ]; then
            case "$a" in
              */brew|brew|*/apt-get|apt-get|*/apt|apt|*/dnf|dnf|*/pacman|pacman) tool=$(basename "$a") ;;
            esac
            continue
          fi
          case "$a" in
            -s|--simulate|--just-print|--no-act|--recon) case "$tool" in apt|apt-get) sim=yes ;; esac ;;
            --dry-run|-n) case "$tool" in apt|apt-get|brew) sim=yes ;; esac ;;
            \(mutatingVerbs.sorted().joined(separator: "|"))) kind=MUTATING ;;
            -S|-S[!sigl]*|-R*|-U*) if [ "$tool" = pacman ]; then kind=MUTATING; fi ;;
          esac
        done
        if [ "$sim" = yes ]; then kind=read-only; fi
        line="\(marker) $kind refused: $name $*"
        printf '%s\\n' "$line" >&2
        printf '%s\\n' "$line" >> '\(log)'
        exit \(refusedStatus)

        """
    }

    /// The shim folder `dir` holds every shim, executable, and its log is a
    /// writable regular file.
    static func complete(_ dir: String) -> Bool {
        let log = URL(fileURLWithPath: dir).deletingLastPathComponent().appendingPathComponent("calls.log").path
        guard RuntimeFS.kind(dir) == .directory, RuntimeFS.kind(log) == .regular, access(log, W_OK) == 0 else { return false }
        return names.allSatisfy { RuntimeFS.kind(dir + "/" + $0) == .regular && access(dir + "/" + $0, X_OK) == 0 }
    }

    /// Point this process (and every child that inherits its environment) at
    /// the shims. Does nothing in a shipped build.
    static func ensure() {
        guard adaCLIVersion.hasSuffix("-dev") else { return }
        if let dir = ProcessInfo.processInfo.environment["BRIGLIA_PACK_TEST_SHIMS"], complete(dir) {
            point(at: dir)
            return
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("briglia-test-shims-\(UUID().uuidString)").path
        let dir = root + "/bin", log = root + "/calls.log"
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            guard fm.createFile(atPath: log, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            for name in names {
                try Data(script(log: log).utf8).write(to: URL(fileURLWithPath: dir + "/" + name))
                guard chmod(dir + "/" + name, 0o755) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            }
        } catch {
            // No shims means no protection: refuse to run rather than risk
            // the real package managers.
            FileHandle.standardError.write(Data("✖ \(marker) guard: could not create the test shims (\(error)); not running\n".utf8))
            exit(3)
        }
        guard complete(dir) else {
            FileHandle.standardError.write(Data("✖ \(marker) guard: the test shims are incomplete; not running\n".utf8))
            exit(3)
        }
        point(at: dir)
        ownedRoot = root
        atexit { TestToolShims.finishAtExit() }
    }

    private static func point(at dir: String) {
        setenv("BRIGLIA_PACK_TEST_SHIMS", dir, 1)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let rest = path.split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != dir }
        setenv("PATH", ([dir] + rest).joined(separator: ":"), 1)
    }

    /// The environment entries a selftest that rebuilds its child's
    /// environment from scratch must carry over (PATH first).
    static func carry(into env: inout [String: String]) {
        guard let dir = ProcessInfo.processInfo.environment["BRIGLIA_PACK_TEST_SHIMS"] else { return }
        env["BRIGLIA_PACK_TEST_SHIMS"] = dir
        let rest = (env["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != dir }
        env["PATH"] = ([dir] + rest).joined(separator: ":")
    }

    /// Mutating calls recorded in `log`; nil when the log cannot be read.
    static func mutatingCalls(log: String) -> [String]? {
        guard let text = try? String(contentsOfFile: log, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("\(marker) MUTATING") }
    }

    private static func finishAtExit() {
        guard let root = ownedRoot else { return }
        let calls = mutatingCalls(log: root + "/calls.log")
        try? FileManager.default.removeItem(atPath: root)
        if let calls, calls.isEmpty { return }
        for h in calls ?? ["the shims' call log could not be read"] {
            FileHandle.standardError.write(Data("✖ \(marker) guard: \(h)\n".utf8))
        }
        print("✖ \(marker) guard: this run tried to change installed packages (refused by the shims), or its record is unreadable")
        fflush(stdout)
        _exit(3)
    }
}
