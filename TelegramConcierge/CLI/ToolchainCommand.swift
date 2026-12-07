import ArgumentParser
import Foundation

/// `briglia toolchain` — status / install / remove for the userdata media
/// toolchain (see UserdataToolchain.swift). Built for Ubuntu Touch, where
/// apt-to-rootfs is a trap (tiny, read-only, wiped by OTA); works on any
/// Debian-family system without root.
struct ToolchainCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "toolchain",
        abstract: "Media/document tools on the userdata partition (no root, OTA-safe).",
        subcommands: [Status.self, Install.self, Upgrade.self, Remove.self, Fix.self, Wait.self, Retry.self, PythonEnv.self],
        defaultSubcommand: Status.self)

    /// Tool packs (private toolchain plan §7.2): `briglia toolchain <verb>
    /// <pack>`, the same verbs as the `briglia-toolchain` launcher. Without
    /// a pack argument the older userdata toolchain commands run as before.
    static func runPacks(_ args: [String]) throws {
        guard PackPlatform.current != nil else {
            print("Tool packs are not available on this platform; `briglia toolchain status|install|upgrade|remove` without a pack works as before.")
            throw ExitCode(PackRun.exitFailure)
        }
        let code = PackToolchainCLI.run(args, table: PackPinTable.compiled, emit: { print(userSpelling($0)) })
        if code != 0 { throw ExitCode(code) }
    }

    /// Plan §35.8: lines this command prints are read by the user, whose
    /// terminal has `briglia`, not the agent's `briglia-toolchain` launcher.
    /// Applied at final rendering, so a line built from an owner-supplied
    /// report is spelled for the user too.
    static func userSpelling(_ line: String) -> String {
        line.replacingOccurrences(of: "briglia-toolchain ", with: "briglia toolchain ")
    }

    #if os(macOS)
    /// Plan §35.3 item 5, §35.8: on macOS Chrome and LibreOffice are the
    /// official apps, installed by the app installer, not tool packs.
    static func macApp(_ name: String?) -> MacAppID? { name.flatMap(MacAppID.init(rawValue:)) }

    static func runMacAppInstall(_ app: MacAppID, retry: Bool) throws {
        let name = MacAppSpec.compiled(app).displayName
        if let sel = MacAppDetector.detect(app).selected, !retry {
            // The user's own install clears an earlier failure (review r2).
            var left: [String] = []
            if MacAppOutcome.hasRecord(app, source: MacAppSource.compiled(app)) { left = MacAppOutcome.clearIfFree(app) }
            print("\(name) \(sel.version) is installed at \(sel.bundle).")
            if !left.isEmpty {
                print("⚠️ Briglia could not clear its record of the earlier failure (\(left.joined(separator: "; "))). \(name) works; check the permissions of Briglia's pack folder.")
            }
            return
        }
        print(retry ? "Retrying the \(name) installation (one verified attempt)…" : "Installing \(name)…")
        var last = ""
        let r = MacAppInstaller.install(app, retryRefusal: retry, onProgress: { p in
            let line = p.total > 0 ? "\(p.phase) \(min(99, Int(Double(p.bytes) / Double(p.total) * 100))) %" : p.phase
            if line != last { last = line; print("  \(line)") }
        })
        print(userSpelling(MacAppInstaller.describe(r)))
        if let t = r.retryAfter { print("Briglia tries again after \(MacAppOutcome.localTime(t)).") }
        if r.outcome == .failed || r.outcome == .cancelled { throw ExitCode(1) }
    }
    #endif

    struct Fix: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "fix", abstract: "Check every file of a tool pack against its fingerprint; reinstall a damaged one.")
        @Argument(help: "Pack ID, e.g. ripgrep") var pack: String
        func run() throws { try ToolchainCommand.runPacks(["fix", pack]) }
    }

    struct Wait: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "wait", abstract: "Wait until a tool pack that is installing is ready (never downloads).")
        @Argument(help: "Pack ID") var pack: String
        @Option(name: .long, help: "Seconds to wait (default 100).") var timeout: Int = 100
        func run() throws { try ToolchainCommand.runPacks(["wait", pack, "--timeout", "\(timeout)"]) }
    }

    /// M2b: the user's Python environment (`status`, `rebuild [--accept-missing]`).
    struct PythonEnv: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "python-env", abstract: "Your Python environment (where python3 and pip install packages): status, or rebuild it on the current Python.")
        @Argument(help: "status (default) or rebuild") var action: String = "status"
        @Flag(name: .long, help: "With rebuild: switch even if some packages cannot be reinstalled (they are named).") var acceptMissing = false
        func run() throws { try ToolchainCommand.runPacks(["python-env", action] + (acceptMissing ? ["--accept-missing"] : [])) }
    }

    struct Retry: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "retry", abstract: "Clear a refused download of a tool pack and make one verified attempt.")
        @Argument(help: "Pack ID") var pack: String
        func run() throws {
            #if os(macOS)
            if let app = ToolchainCommand.macApp(pack) { try ToolchainCommand.runMacAppInstall(app, retry: true); return }
            #endif
            try ToolchainCommand.runPacks(["retry", pack])
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status", abstract: "Show which tools are available and from where.")

        @Argument(help: "A tool pack ID (tool packs: `briglia toolchain status --packs`).") var pack: String?
        @Flag(name: .long, help: "Show Briglia's tool packs.") var packs = false
        @Flag(name: .long, help: "Tool packs as JSON.") var json = false

        func run() throws {
            #if os(macOS)
            // Plan §35.8: the legacy userdata toolchain (poppler-utils,
            // imagemagick) is not how a Mac gets its tools any more.
            if !json {
                if let app = ToolchainCommand.macApp(pack) {
                    print(MacAppStatus.toolchainLines()[MacAppID.allCases.firstIndex(of: app)!])
                    return
                }
                if pack == nil {
                    try ToolchainCommand.runPacks(["status"])
                    print("Official apps:")
                    for line in MacAppStatus.toolchainLines() { print("  " + ToolchainCommand.userSpelling(line)) }
                    return
                }
            }
            #endif
            if pack != nil || packs || json {
                try ToolchainCommand.runPacks(["status"] + (pack.map { [$0] } ?? []) + (json ? ["--json"] : []))
                return
            }
            try AssistantProfile.requireDefault(AssistantProfile.toolchainMessage)
            let rows = UserdataToolchain.status()
            print("Media toolchain:")
            var lastPackage = ""
            for row in rows {
                if row.package != lastPackage {
                    print("  [\(row.package)\(row.optional ? " — optional" : "")]")
                    lastPackage = row.package
                }
                let mark = row.present ? "✔" : "✖"
                print("    \(mark) \(row.name)  (\(row.source))")
            }
            let missing = rows.filter { !$0.present && !$0.optional }
            let missingOptional = rows.filter { !$0.present && $0.optional }
            if missing.isEmpty {
                print("Everything present.")
            } else {
                print("Missing: \(missing.map { $0.name }.joined(separator: ", "))")
                print("Install without touching the rootfs:  briglia toolchain install")
            }
            if !missingOptional.isEmpty {
                print("Optional, not installed: "
                      + Set(missingOptional.map { $0.package }).sorted().joined(separator: ", ")
                      + "  (briglia toolchain install --pandoc / --libreoffice)")
            }
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "install",
            abstract: "Install the missing tools into a userdata prefix (no sudo), or one tool pack.")

        @Argument(help: "A tool pack ID: install it (the running Briglia downloads it, or this window does).") var pack: String?

        @Flag(name: .customLong("pandoc"),
              help: "Also install pandoc (document generation, ~150 MB).")
        var includePandoc = false

        @Flag(name: .customLong("libreoffice"),
              help: "Also install LibreOffice (headless DOCX/XLSX/PPTX→PDF conversions, ~350 MB on userdata).")
        var includeLibreOffice = false

        func run() async throws {
            if let pack {
                #if os(macOS)
                if let app = ToolchainCommand.macApp(pack) { try ToolchainCommand.runMacAppInstall(app, retry: false); return }
                #endif
                try ToolchainCommand.runPacks(["install", pack])
                return
            }
            try AssistantProfile.requireDefault(AssistantProfile.toolchainMessage)
            try IdentityMigration.gateMutatingEntry()
            let report = await Task.detached(priority: .userInitiated) {
                UserdataToolchain.installSync(includePandoc: includePandoc,
                                              includeLibreOffice: includeLibreOffice) {
                    print("  \($0)")
                }
            }.value
            if !report.alreadyPresent.isEmpty {
                print("Already available: \(report.alreadyPresent.joined(separator: ", "))")
            }
            if !report.wrappers.isEmpty {
                print("Installed to userdata: \(report.wrappers.joined(separator: ", "))")
            }
            for note in report.notes { print("Note: \(note)") }
            if report.ok {
                print("✔ Toolchain ready.")
            } else {
                for failure in report.failures { print("✖ \(failure)") }
                throw ExitCode(1)
            }
        }
    }

    struct Upgrade: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "upgrade",
            abstract: "Compare the prefix against the repo and rebuild it when security/bug fixes are available.")

        func run() async throws {
            try AssistantProfile.requireDefault(AssistantProfile.toolchainMessage)
            try IdentityMigration.gateMutatingEntry()
            let report = await Task.detached(priority: .userInitiated) {
                UserdataToolchain.upgradeSync {
                    print("  \($0)")
                }
            }.value
            if !report.wrappers.isEmpty {
                print("Rebuilt on userdata: \(report.wrappers.joined(separator: ", "))")
            }
            for note in report.notes { print("Note: \(note)") }
            if report.ok {
                print("✔ Toolchain current.")
            } else {
                for failure in report.failures { print("✖ \(failure)") }
                throw ExitCode(1)
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "remove",
            abstract: "Remove the userdata prefix and every wrapper Briglia created, or a tool pack's versions.")

        @Argument(help: "A tool pack ID: remove its versions (all, or only old ones with --old).") var pack: String?
        @Flag(name: .long, help: "With a pack: only versions nothing uses any more.") var old = false

        func run() throws {
            #if os(macOS)
            // Plan §35.2: an official app's kept download (the app itself is
            // never removed by Briglia).
            if let app = ToolchainCommand.macApp(pack) {
                guard case .acquired(let lock) = PackInstallLock.acquire(MacAppInstallRef.ref(app), timeout: 30) else {
                    print("✖ \(MacAppSpec.compiled(app).displayName) is being installed; try again when it has finished.")
                    throw ExitCode(1)
                }
                defer { lock.release() }
                let (freed, failures) = MacAppOutcome.removeAllKept(app)
                let name = MacAppSpec.compiled(app).displayName
                if freed > 0 { print("Removed \((freed + 999_999) / 1_000_000) MB of kept \(name) downloads.") }
                if !failures.isEmpty {
                    print("✖ Could not remove every kept \(name) download: \(failures.joined(separator: "; "))")
                    throw ExitCode(1)
                }
                print(freed > 0 ? "Briglia never removes the app itself." : "No kept \(name) download. Briglia never removes the app itself.")
                return
            }
            #endif
            if let pack {
                try ToolchainCommand.runPacks(["remove", pack] + (old ? ["--old"] : []))
                return
            }
            try AssistantProfile.requireDefault(AssistantProfile.toolchainMessage)
            try IdentityMigration.gateMutatingEntry()
            let result = UserdataToolchain.removeAll()
            if !result.removed.isEmpty {
                print("Removed: \(result.removed.joined(separator: ", "))")
            }
            if let failure = result.failure {
                print("✖ \(failure)")
                throw ExitCode(1)
            }
            if result.removed.isEmpty {
                print("Nothing to remove — no Briglia-created wrappers or prefix found.")
            }
        }
    }
}
