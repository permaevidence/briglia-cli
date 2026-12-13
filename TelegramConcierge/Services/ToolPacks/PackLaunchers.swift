import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Launchers, front placeholders and hint commands (plan §6.5–§6.7)
//
// binDir (first on the agent's PATH) holds one launcher per pack command and
// `briglia-toolchain`; each is a two-line `sh` script naming the binary that
// wrote it, the profile and that binary's pin-table digest, and never a
// generation path:
//
//   #!/bin/sh
//   # briglia-launcher v1
//   exec '<binary>' __pack-run <pack> <command> --profile <id> --pins <digest> -- "$@"
//
// On a Mac without Apple's developer tools, binDir also holds a front
// launcher for every placeholder name (§6.7): one line, nothing opened.
// fallbackBinDir (last on PATH) holds the hint commands of §6.6.
//
// Writes are atomic (temp file + rename in the same folder). The writer
// refuses to replace or delete any file that does not carry Briglia's own
// header, and any link or other non-regular file in its place.

enum PackLaunchers {
    static let launcherHeader = "# briglia-launcher v1"
    static let placeholderHeader = "# briglia-launcher v1 (placeholder)"
    static let hintHeader = "# briglia-hint v1"
    static let toolchainCommand = "briglia-toolchain"
    /// §6.6: hint commands in fallbackBinDir.
    /// (pip and pip3 are launchers in binDir since M2b: they install into
    /// the user's Python environment.)
    static let hintNames = ["pdftoppm", "pdftotext", "pdfinfo", "magick", "convert", "weasyprint", "brew"]

    // MARK: script text

    /// `'…'` quoting for sh: a `'` becomes `'\''`.
    static func shQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func packLauncher(binary: String, pack: String, command: String, profile: String, pins: String) -> String {
        "#!/bin/sh\n\(launcherHeader)\nexec \(shQuote(binary)) __pack-run \(shQuote(pack)) \(shQuote(command)) --profile \(shQuote(profile)) --pins \(shQuote(pins)) -- \"$@\"\n"
    }

    static func toolchainLauncher(binary: String, profile: String, pins: String) -> String {
        "#!/bin/sh\n\(launcherHeader)\nexec \(shQuote(binary)) __pack-toolchain --profile \(shQuote(profile)) --pins \(shQuote(pins)) -- \"$@\"\n"
    }

    /// A script that prints one line on stderr and exits 127 (as a missing
    /// command would): front placeholders and hint commands.
    static func lineScript(header: String, line: String) -> String {
        "#!/bin/sh\n\(header)\nprintf '%s\\n' \(shQuote(line)) >&2\nexit 127\n"
    }

    static func placeholderLine(_ name: String) -> String {
        switch name {
        case "python3":
            return "python3 here is Apple's placeholder for the developer tools, which this Mac does not have; nothing was opened. Use briglia-python, Briglia's own Python (pip install adds packages to your Python environment)."
        case "pip3":
            return "pip3 here is Apple's placeholder for the developer tools, which this Mac does not have; nothing was opened. Use briglia-python -m pip install <package>."
        case let n where n == "git" || n.hasPrefix("git-"):
            return "git is not installed on this Mac: it comes with Apple's Command Line Tools, which only the user can install (Apple shows an install window). Nothing was opened; ask the user if git is needed."
        default:
            return "\(name) is not installed on this Mac: it comes with Apple's developer tools (Command Line Tools or Xcode), which only the user can install. Nothing was opened; ask the user if it is needed."
        }
    }

    static func hintLine(_ name: String) -> String {
        switch name {
        case "pdftoppm", "pdftotext", "pdfinfo":
            return "\(name) is not installed on this computer, and Briglia does not need it: open a PDF with the read_file tool (text and page images); the pdf skill's render_pdf_pages.py (page images) and audit_pdf.py (page count, sizes, text) run with briglia-python, whose pypdfium2 reads PDFs in your own scripts too."
        case "magick", "convert":
            return "ImageMagick (\(name)) is not installed on this computer. For images use briglia-python with Pillow (from PIL import Image); for video frames use ffmpeg."
        case "weasyprint":
            return "WeasyPrint is not installed on this computer, and Briglia does not need it: load the pdf skill and print HTML with its render_pdf.py (Briglia's own network-off engine; CSS page numbers work)."
        case "brew":
            return "Homebrew is not installed, and Briglia does not need it: briglia-toolchain status lists the tools Briglia installs itself. Installing Homebrew would need the user's password."
        default:
            return "\(name) is not installed on this computer."
        }
    }

    /// The header line of a Briglia-written script (second line), or nil.
    static func header(of path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let head = (try? fh.read(upToCount: 512)) ?? Data()
        let lines = String(decoding: head, as: UTF8.self).split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard lines.count >= 2, lines[0] == "#!/bin/sh" else { return nil }
        let h = String(lines[1])
        return h.hasPrefix("# briglia-launcher") || h.hasPrefix("# briglia-hint") ? h : nil
    }

    /// The `briglia-python` wrapper earlier releases wrote
    /// (`PythonRuntime.wrapperScript`): Briglia's own, replaced by the python
    /// pack's launcher (§4.2) and never by anything else.
    static let legacyPythonWrapperHeader = "# Installed by Briglia CLI: Briglia's private Python environment (never the shared python3)."
    static func isLegacyPythonWrapper(_ path: String) -> Bool {
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        let head = String(decoding: (try? fh.read(upToCount: 512)) ?? Data(), as: UTF8.self)
        let lines = head.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        return lines.count >= 3 && lines[0] == "#!/bin/sh" && lines[1] == legacyPythonWrapperHeader && lines[2].hasPrefix("exec ")
    }

    /// A placeholder or hint script of Briglia's: never a real tool (so
    /// `PlatformBinary.find` skips it).
    static func isLineScript(_ path: String) -> Bool {
        guard let h = header(of: path) else { return false }
        return h == placeholderHeader || h == hintHeader
    }

    // MARK: writing

    enum WriteOutcome: Equatable { case written, unchanged, refused(String) }

    /// Atomic write of one Briglia script into `dir`. `dir` must be a real
    /// folder (never a link); an existing entry must be a regular file
    /// carrying one of Briglia's headers.
    static func write(_ text: String, name: String, in dir: URL) -> WriteOutcome {
        guard PackCommand.validName(name) else { return .refused("\(name) is not a plain command name") }
        do { try RuntimeFS.ensureDir(dir) } catch { return .refused("\(dir.path): \(error)") }
        guard RuntimeFS.kind(dir.path) == .directory else { return .refused("\(dir.path) is not a real folder") }
        let url = dir.appendingPathComponent(name)
        switch RuntimeFS.kind(url.path) {
        case .absent: break
        case .regular:
            guard header(of: url.path) != nil || (name == PythonPack.command && isLegacyPythonWrapper(url.path)) else {
                return .refused("\(url.path) is not Briglia's; left alone")
            }
            // Unchanged only when it is also still executable (M2 round 2).
            if let cur = FileManager.default.contents(atPath: url.path), cur == Data(text.utf8), access(url.path, X_OK) == 0 { return .unchanged }
        default:
            return .refused("\(url.path) is a link or not a regular file; left alone")
        }
        do { try PrivateStorage.writeAtomically(Data(text.utf8), to: url, mode: 0o700) } catch {
            return .refused("\(url.path): \(error)")
        }
        return .written
    }

    /// Deletes one of Briglia's own scripts (never anything else).
    @discardableResult
    static func removeOwn(_ name: String, in dir: URL, headers: Set<String>) -> Bool {
        let url = dir.appendingPathComponent(name)
        guard RuntimeFS.kind(url.path) == .regular, let h = header(of: url.path), headers.contains(h) else { return false }
        return unlink(url.path) == 0
    }

    // MARK: the desired sets

    struct Context {
        var table: PackPinTable
        var binary: String
        var profile: String
        var binDir: URL
        var fallbackDir: URL
        var developerToolsMissing: Bool
        var missingTargets: [String] = []
    }

    /// binDir: name → script.
    static func desiredFront(_ c: Context) -> [String: String] {
        var out: [String: String] = [:]
        let pins = c.table.digest
        if c.developerToolsMissing {
            for name in PackCLT.placeholderNames {
                out[name] = lineScript(header: placeholderHeader, line: placeholderLine(name))
            }
        } else {
            for name in c.missingTargets {
                out[name] = lineScript(header: placeholderHeader, line: placeholderLine(name))
            }
        }
        // M2b: python3, python, pip and pip3 run the user's Python environment
        // (on every platform with the python pack; on a Mac without Apple's
        // developer tools they also replace the placeholders, §6.7).
        if let platform = c.table.platform, let pp = c.table.pin(PythonPack.id)?.platform(platform), pp.provider == .private,
           pp.commands.contains(where: { $0.name == PythonPack.command }) {
            for name in PythonUserEnv.aliases {
                out[name] = packLauncher(binary: c.binary, pack: PythonPack.id, command: name, profile: c.profile, pins: pins)
            }
        }
        if let platform = c.table.platform {
            for pin in c.table.pins {
                guard let pp = pin.platform(platform), pp.provider == .private else { continue }
                for cmd in pp.commands where PackCommand.validName(cmd.name) && cmd.name != toolchainCommand {
                    // A pack command wins over a placeholder of the same name
                    // (the python pack's `python3`, M2).
                    out[cmd.name] = packLauncher(binary: c.binary, pack: pin.id, command: cmd.name, profile: c.profile, pins: pins)
                }
            }
        }
        // §32.6: on macOS `soffice`/`libreoffice` run the official app (no
        // pack exists there); `__pack-run` routes them.
        if c.table.platform == .macosArm64 {
            for name in OfficePack.commands { out[name] = packLauncher(binary: c.binary, pack: OfficePack.id, command: name, profile: c.profile, pins: pins) }
        }
        out[toolchainCommand] = toolchainLauncher(binary: c.binary, profile: c.profile, pins: pins)
        return out
    }

    static func desiredHints() -> [String: String] {
        var out: [String: String] = [:]
        for n in hintNames { out[n] = lineScript(header: hintHeader, line: hintLine(n)) }
        return out
    }

    struct SyncResult: Equatable {
        var written: [String] = []
        var removed: [String] = []
        var refused: [String] = []
    }

    /// Brings binDir and fallbackBinDir to the desired sets: writes what is
    /// missing or stale, removes Briglia's own scripts that are no longer
    /// wanted (a pin dropped, the developer tools installed), and leaves
    /// every other file alone.
    static func sync(_ c: Context) -> SyncResult {
        var r = SyncResult()
        // A platform without packs (Ubuntu Touch, owner decision 2026-12-04)
        // gets nothing at all: no launchers, no placeholders, no hints.
        guard c.table.platform != nil else { return r }
        func apply(_ want: [String: String], dir: URL, ownHeaders: Set<String>) {
            for name in want.keys.sorted() {
                switch write(want[name]!, name: name, in: dir) {
                case .written: r.written.append(name)
                case .unchanged: break
                case .refused(let why): r.refused.append(why)
                }
            }
            for name in PackFS.namesAnywhere(dir) where want[name] == nil {
                if removeOwn(name, in: dir, headers: ownHeaders) { r.removed.append(name) }
            }
        }
        apply(desiredFront(c), dir: c.binDir, ownHeaders: [launcherHeader, placeholderHeader])
        apply(desiredHints(), dir: c.fallbackDir, ownHeaders: [hintHeader])
        // M2b: which python3 Briglia's now shadows on the agent's PATH.
        if desiredFront(c)["python3"]?.contains("__pack-run") == true {
            PythonUserEnv.recordSystemPython(c, agentPath: BashTools.augmentedPath(ProcessInfo.processInfo.environment["PATH"]))
        }
        return r
    }

    /// The running binary, its profile and its table (the assistant's own
    /// launchers).
    static func liveContext(table: PackPinTable = PackPinTable.compiled) -> Context {
        var context = Context(table: table, binary: PackInstaller.selfPath, profile: AssistantProfile.selectedName,
                              binDir: RuntimePaths.binDir, fallbackDir: RuntimePaths.fallbackBinDir,
                              developerToolsMissing: PackCLT.toolsMissing())
        #if os(macOS)
        // A CLT install with git need not supply all the Xcode tools.
        if !context.developerToolsMissing {
            let probe = PackCLT.Probe.live
            context.missingTargets = PackCLT.placeholderNames.filter { PackCLT.developerTool($0, probe) == nil }
        }
        #endif
        return context
    }
}

extension PackFS {
    /// Entry names of any folder (not only the store's), sorted; empty when
    /// it is not a real folder.
    static func namesAnywhere(_ dir: URL) -> [String] {
        guard RuntimeFS.kind(dir.path) == .directory else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }
}
