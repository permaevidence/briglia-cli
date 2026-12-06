import Foundation

/// Selftests never reach the real package managers. On 2026-12-05 a planted
/// bug re-enabled `brew install ffmpeg` inside a packs selftest and the real
/// Homebrew relinked ffmpeg and its dependencies on the developer's Mac.
///
/// The same arrangement as scripts/test_tool_shims.py (the break runners and
/// gate steps use that one): a shim folder first on PATH whose `brew`,
/// `apt-get`, `apt` and `dnf` refuse with a loud marker and exit 97, and
/// Briglia's absolute Homebrew lookup (ToolchainService.brewPath) pointed at
/// the shim through the dev-only seam BRIGLIA_PACK_TEST_BREW. A runner's
/// shims are reused; a selftest started on its own creates its own and, at
/// exit, fails (status 3) if anything tried to install, upgrade or link.
enum TestToolShims {
    static let marker = "BRIGLIA-TEST-SHIM"
    static let names = ["brew", "apt-get", "apt", "dnf"]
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
    nonisolated(unsafe) private static var ownedLog: String?

    static func script() -> String {
        """
        #!/bin/sh
        # Briglia test shim: never the real package manager (TestToolShims.swift).
        name=$(basename "$0")
        kind=read-only
        for a in "$@"; do
          case "$a" in
            \(mutatingVerbs.sorted().joined(separator: "|"))) kind=MUTATING; break ;;
          esac
        done
        line="\(marker) $kind refused: $name $*"
        printf '%s\\n' "$line" >&2
        if [ -n "${BRIGLIA_TEST_SHIM_LOG}" ]; then printf '%s\\n' "$line" >> "${BRIGLIA_TEST_SHIM_LOG}"; fi
        exit \(refusedStatus)

        """
    }

    /// Point this process (and every child that inherits its environment) at
    /// the shims. Does nothing in a shipped build.
    static func ensure() {
        guard adaCLIVersion.hasSuffix("-dev") else { return }
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        if let dir = env["BRIGLIA_TEST_SHIM_DIR"], env["BRIGLIA_TEST_SHIM_LOG"] != nil,
           fm.isExecutableFile(atPath: dir + "/brew") {
            point(at: dir)
            return
        }
        let root = fm.temporaryDirectory.appendingPathComponent("briglia-test-shims-\(UUID().uuidString)").path
        let dir = root + "/bin", log = root + "/calls.log"
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            for name in names {
                try Data(script().utf8).write(to: URL(fileURLWithPath: dir + "/" + name))
                chmod(dir + "/" + name, 0o755)
            }
            fm.createFile(atPath: log, contents: nil)
        } catch {
            // No shims means no protection: refuse to run rather than risk
            // the real package managers.
            FileHandle.standardError.write(Data("✖ \(marker) guard: could not create the test shims (\(error)); not running\n".utf8))
            exit(3)
        }
        setenv("BRIGLIA_TEST_SHIM_DIR", dir, 1)
        setenv("BRIGLIA_TEST_SHIM_LOG", log, 1)
        point(at: dir)
        ownedRoot = root
        ownedLog = log
        atexit { TestToolShims.finishAtExit() }
    }

    private static func point(at dir: String) {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let rest = path.split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != dir }
        setenv("PATH", ([dir] + rest).joined(separator: ":"), 1)
        setenv("BRIGLIA_PACK_TEST_BREW", dir + "/brew", 1)
    }

    /// The environment entries a selftest that rebuilds its child's
    /// environment from scratch must carry over (PATH first).
    static func carry(into env: inout [String: String]) {
        let own = ProcessInfo.processInfo.environment
        guard let dir = own["BRIGLIA_TEST_SHIM_DIR"], let log = own["BRIGLIA_TEST_SHIM_LOG"] else { return }
        env["BRIGLIA_TEST_SHIM_DIR"] = dir
        env["BRIGLIA_TEST_SHIM_LOG"] = log
        env["BRIGLIA_PACK_TEST_BREW"] = dir + "/brew"
        let rest = (env["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != dir }
        env["PATH"] = ([dir] + rest).joined(separator: ":")
    }

    /// Mutating calls recorded in `log`.
    static func mutatingCalls(log: String) -> [String] {
        guard let text = try? String(contentsOfFile: log, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("\(marker) MUTATING") }
    }

    private static func finishAtExit() {
        guard let log = ownedLog, let root = ownedRoot else { return }
        let hits = mutatingCalls(log: log)
        try? FileManager.default.removeItem(atPath: root)
        guard !hits.isEmpty else { return }
        for h in hits { FileHandle.standardError.write(Data("✖ \(marker) guard: \(h)\n".utf8)) }
        print("✖ \(marker) guard: this run tried to change installed packages (refused by the shims)")
        fflush(stdout)
        _exit(3)
    }
}
