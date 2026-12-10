import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The python pack and the legacy per-profile venv (plan §4.2, §9 item 3)
//
// On a platform whose compiled table pins `python` privately (macOS arm64,
// Linux x64/arm64; never Ubuntu Touch), `briglia-python` is the pack's
// launcher. The per-profile venv of earlier releases (PythonRuntime) keeps
// serving `briglia-python` until the pack is complete; then it is marked
// retired in its receipt, with a timestamp, and from then on it is only an
// old version: listed by `status` with its size, deleted only by an explicit
// `briglia-toolchain remove python --old` (refused while a running
// briglia-python leases it). Nothing is deleted automatically.

enum PythonPack {
    static let id = "python"
    static let command = "briglia-python"

    /// The python pack exists on this platform (otherwise the legacy
    /// PythonRuntime behaves exactly as before: Ubuntu Touch, other CPUs).
    static func applies(_ table: PackPinTable = PackPinTable.compiled) -> Bool {
        guard let platform = table.platform, let pp = table.pin(id)?.platform(platform) else { return false }
        return pp.provider == .private
    }

    /// The selected generation when the pack is ready (no admission).
    static func readySelection(_ table: PackPinTable = PackPinTable.compiled) -> PackStore.Selection? {
        if case .ready(let sel, _) = PackStore.isReady(id, table: table) { return sel }
        return nil
    }

    // MARK: the legacy venv

    static func legacyReceipt() -> RuntimeReceipt? {
        (try? RuntimeFS.readJSON(RuntimeReceipt.self, RuntimePaths.receipt(.python))) ?? nil
    }

    /// A legacy venv was ever built for this profile (or is being).
    static func legacyPresent() -> Bool {
        if let r = legacyReceipt(), !r.records.isEmpty || r.retired != nil { return true }
        return RuntimeFS.kind(RuntimePaths.versions(.python).path) == .directory
    }

    static func legacyRetiredAt() -> String? { legacyReceipt()?.retired }

    /// The legacy venv may still serve `briglia-python` (§9 item 3: until the
    /// pack is complete). Never after it was retired.
    static func legacyBridgeAllowed() -> Bool { legacyRetiredAt() == nil && legacyReceipt()?.verifiedRecord != nil }

    enum RetireOutcome: Equatable { case retired, alreadyRetired, nothingToRetire, packNotReady, failed(String) }

    /// Once the pack is complete: the profile's venv is marked retired (its
    /// receipt gains `retired`, an ISO 8601 timestamp). Nothing is deleted.
    @discardableResult
    static func retireLegacyIfPackReady(_ table: PackPinTable = PackPinTable.compiled) -> RetireOutcome {
        guard applies(table) else { return .nothingToRetire }
        guard readySelection(table) != nil else { return .packNotReady }
        guard legacyPresent() else { return .nothingToRetire }
        if legacyRetiredAt() != nil { markSetupLayerWanted(); return .alreadyRetired }
        let lock: RuntimeLock
        do { lock = try RuntimeLock.acquire(RuntimePaths.componentLock(.python), timeout: 10) } catch { return .failed("\(error)") }
        defer { lock.release() }
        do {
            guard var r = try RuntimeFS.readJSON(RuntimeReceipt.self, RuntimePaths.receipt(.python)) else { return .nothingToRetire }
            if r.retired != nil { markSetupLayerWanted(); return .alreadyRetired }
            // Setup intent first (M2 round 1, R4): once the venv can be removed,
            // nothing else would say this profile set its tools up. Without a
            // durable marker the venv is not retired (round 2).
            guard markSetupLayerWanted() else {
                return .failed("could not record that this profile uses the setup-layer packs (\(setupLayerMarker.path)); the venv stays as it is")
            }
            r.retired = ISO8601DateFormatter().string(from: Date())
            try RuntimeFS.writeJSON(r, RuntimePaths.receipt(.python))
            return .retired
        } catch {
            return .failed("\(error)")
        }
    }

    /// The legacy venv's folder and its space on disk (status, `remove --old`).
    static func legacyBytes() -> Int64 { PackFS.diskBytes(RuntimePaths.dir(.python)) }

    /// The retired venv's space (0 when there is none, or it still serves).
    static func retiredLegacyBytes(_ table: PackPinTable) -> Int64 {
        guard applies(table), legacyPresent(), legacyRetiredAt() != nil else { return 0 }
        return max(legacyBytes(), 1)
    }

    /// `briglia-toolchain status` lines about the venv of earlier releases.
    static func legacyStatusLines(_ table: PackPinTable) -> [String] {
        guard applies(table), legacyPresent() else { return [] }
        let size = PackStatusText.mb(legacyBytes())
        if let at = legacyRetiredAt() {
            return ["  old: the Python environment of earlier releases (\(size)), retired \(at.prefix(10)); `briglia-toolchain remove python --old` deletes it"]
        }
        return ["  the Python environment of earlier releases (\(size)) serves briglia-python until this pack is installed"]
    }

    enum LegacyRemoval: Equatable { case removed(Int64), notRetired, absent, busyLease, failed(String) }

    /// `remove python --old` (§4.2 "Migration"): deletes the retired venv
    /// unless a running briglia-python leases it. Only an explicit removal
    /// ever calls this.
    static func removeRetiredLegacy() -> LegacyRemoval {
        guard legacyPresent() else { return .absent }
        guard legacyRetiredAt() != nil else { return .notRetired }
        let lock: RuntimeLock
        do { lock = try RuntimeLock.acquire(RuntimePaths.componentLock(.python), timeout: 10) } catch { return .failed("\(error)") }
        defer { lock.release() }
        guard PythonRuntime.liveLeaseDirectories().isEmpty else { return .busyLease }
        let dir = RuntimePaths.dir(.python)
        let bytes = legacyBytes()
        let keep: Set<String> = [RuntimePaths.componentLock(.python).lastPathComponent, RuntimePaths.receipt(.python).lastPathComponent]
        do {
            // The retired receipt goes LAST (M2 round 1, R3): it is the durable
            // removal intent. A crash part-way leaves it, still retired, so the
            // next explicit removal resumes and status keeps listing the rest;
            // nothing runs a retired venv meanwhile.
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where !keep.contains(name) {
                try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                PackSeams.crash("legacy-removal-part")
            }
            try FileManager.default.removeItem(at: RuntimePaths.receipt(.python))
        } catch {
            return .failed("\(error)")
        }
        return .removed(bytes)
    }

    // MARK: `briglia-python -m venv DIR…` (§4.2 "Derived environments")

    /// The directories `python [options] -m venv [venv options] DIR…` would
    /// create; nil when the arguments do not run the venv module.
    static func venvTargets(_ args: [String]) -> [String]? {
        // Interpreter options before `-m` (python --help): flags without a
        // value, and -X/-W, which take one (attached or separate).
        let bare: Set<Character> = ["b", "B", "d", "E", "h", "i", "I", "O", "P", "q", "s", "S", "u", "v", "V", "x", "R"]
        var i = 0
        var module: String?
        while i < args.count {
            let a = args[i]
            guard a.hasPrefix("-"), a != "-", a != "--" else { return nil }      // a script, stdin or `--`: not venv
            if PythonUserEnv.longWithValue.contains(a) { i += 2; continue }        // --check-hash-based-pycs MODE
            if a.hasPrefix("--") { i += 1; continue }                              // --help-env, --version, …
            var chars = Array(a.dropFirst())
            while let c = chars.first {
                chars.removeFirst()
                if bare.contains(c) { continue }
                if c == "c" { return nil }                                         // -c code
                if c == "m" {
                    if !chars.isEmpty { module = String(chars) } else if i + 1 < args.count { module = args[i + 1]; i += 1 } else { return nil }
                    break
                }
                if c == "X" || c == "W" {
                    if chars.isEmpty { i += 1 }                                    // the value is the next argument
                    chars = []
                    break
                }
                return nil                                                        // an option this parser does not know
            }
            i += 1
            if module != nil { break }
        }
        guard module == "venv" else { return nil }
        // venv's own options: --prompt takes a value; every other option is a
        // flag; the rest are directories.
        var dirs: [String] = []
        var j = i
        while j < args.count {
            let a = args[j]
            if a == "--prompt" { j += 2; continue }
            if a.hasPrefix("--prompt=") || (a.hasPrefix("-") && a != "-") { j += 1; continue }
            dirs.append(a)
            j += 1
        }
        return dirs
    }

    /// Absolute, standardised (the record's key).
    static func absolute(_ dir: String, cwd: String = FileManager.default.currentDirectoryPath) -> String {
        let url = dir.hasPrefix("/") ? URL(fileURLWithPath: dir) : URL(fileURLWithPath: cwd).appendingPathComponent(dir)
        return url.standardizedFileURL.path
    }

    // MARK: setup (`briglia python-env install`, the menu's tools step)

    /// Installs the python pack the way `briglia toolchain install python`
    /// does (the running assistant first, else in this process with its own
    /// pins) and marks the setup layer wanted; on success the legacy venv is
    /// retired. Blocking work runs off the cooperative pool.
    static func installForSetup(progress: (@Sendable (String) -> Void)?, table: PackPinTable = PackPinTable.compiled,
                                install: (@Sendable (PackPinTable, @escaping @Sendable (String) -> Void) -> Int32)? = nil) async -> PythonRuntime.Status {
        markSetupLayerWanted()
        let emit: @Sendable (String) -> Void = progress ?? { print("  \($0)") }
        let run = install ?? { t, e in PackToolchainCLI.install(id, retry: false, table: t, emit: e) }
        let code: Int32 = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: run(table, emit)) }
        }
        guard code == 0, let sel = readySelection(table) else {
            return .failed("Briglia's Python could not be installed (`briglia-toolchain status python` says why)")
        }
        // The launchers (briglia-python first) before setup says ready (M2
        // rounds 1–2): a foreground install writes none, and the wrapper of
        // earlier releases must not keep pointing at the old venv. Ready means
        // the file IS this binary's launcher, executable.
        let ctx = PackLaunchers.liveContext(table: table)
        let sync = PackLaunchers.sync(ctx)
        if let why = launcherProblem(ctx) {
            let refused = sync.refused.isEmpty ? "" : " (\(sync.refused.joined(separator: "; ")))"
            return .failed("Briglia's Python is installed, but its briglia-python launcher is not usable: \(why)\(refused)")
        }
        if case .failed(let why) = retireLegacyIfPackReady(table) { emit("note: \(why)") }
        return .ready(sel.gen.version)
    }

    /// nil when `binDir/briglia-python` is exactly the launcher this binary
    /// would write, and executable.
    static func launcherProblem(_ ctx: PackLaunchers.Context) -> String? {
        let url = ctx.binDir.appendingPathComponent(command)
        guard let want = PackLaunchers.desiredFront(ctx)[command] else { return "this Briglia has no briglia-python launcher" }
        guard RuntimeFS.kind(url.path) == .regular, FileManager.default.contents(atPath: url.path) == Data(want.utf8) else {
            return "\(url.path) is missing or is not this Briglia's launcher"
        }
        guard access(url.path, X_OK) == 0 else { return "\(url.path) is not executable" }
        return nil
    }

    // MARK: the setup layer (§5.3, §9 item 2)

    /// Written by setup (`briglia python-env install`, the menu's tools step):
    /// this profile wants the setup-layer packs kept complete.
    static var setupLayerMarker: URL { RuntimePaths.dataRoot.appendingPathComponent("pack-setup-layer.json") }

    /// True when the marker is on disk afterwards (written durably now, or
    /// already there); false when it could not be written.
    @discardableResult
    static func markSetupLayerWanted() -> Bool {
        guard applies() else { return false }
        return writeSetupLayerMarker()
    }

    /// The marker itself, whatever the python pack's provider here (setup-api
    /// `packs.setup` asks for every `setup` and `infra` pack).
    @discardableResult
    static func writeSetupLayerMarker() -> Bool {
        if RuntimeFS.kind(setupLayerMarker.path) == .regular { return true }
        let body = Data("{\"wanted\":true,\"since\":\"\(ISO8601DateFormatter().string(from: Date()))\"}\n".utf8)
        do { try PrivateStorage.writeAtomically(body, to: setupLayerMarker, mode: 0o600) } catch { return false }
        return RuntimeFS.kind(setupLayerMarker.path) == .regular
    }

    /// Background convergence applies to profiles that set the tools up
    /// before: the marker, or a legacy venv (an upgrade from an earlier
    /// release). A fresh profile gets packs when setup or a launcher asks.
    static func setupLayerWanted() -> Bool {
        RuntimeFS.kind(setupLayerMarker.path) != .absent || legacyPresent()
    }
}
