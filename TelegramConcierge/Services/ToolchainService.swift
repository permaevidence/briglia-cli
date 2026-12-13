import Foundation

/// Toolchain for the bundled document/media skills (docx, pdf, pptx, xlsx,
/// video-edit). Where Briglia's own toolchain applies, what the skills need
/// comes from their `requires:` declarations (toolchain plan §33.6) and is
/// installed as Briglia's packs; on a platform without packs (Ubuntu Touch)
/// the check is `PythonEnv/legacy_doctor.py`. This service only knows HOW to
/// install each entry.
enum ToolchainService {

    // MARK: - Types

    /// Whether `python3 -m pip install …` works on this machine. The common
    /// failure is PEP 668: Homebrew/distribution Pythons mark the environment
    /// EXTERNALLY-MANAGED and pip refuses to install anything.
    enum PipStatus: Equatable {
        case ok
        case externallyManaged
        case pythonMissing
    }

    /// One entry of the doctor report, already flattened to what the UI needs.
    struct DoctorEntry: Equatable, Identifiable {
        var id: String { name }
        let name: String
        let kind: String      // "binary" | "python" | "engine"
        let install: String   // human-readable install hint from the doctor
        let impact: String    // what degrades without it
        /// A render or on-use requirement of the skills (toolchain plan
        /// §33.6): installed on first use, never mandatory, never installed
        /// in bulk by setup.
        var firstUse: Bool = false
        /// Shown instead of "installed on first use" (the Linux LibreOffice
        /// pack installed but lacking system libraries, §32.4).
        var state: String? = nil
    }

    /// How to install one doctor entry. Detection comes from skills_doctor.py;
    /// this table only maps its `name` values to concrete commands. Anything
    /// not listed here is guidance-only (see `isAutoInstallable`).
    private struct InstallSpec {
        /// "brewFormula" | "brewCask" | "pip"
        let manager: String
        /// Formula/cask name, or pip package name.
        let package: String
        let timeoutSeconds: Int
    }

    /// Curated install recipes keyed by the doctor entry `name`. Kept
    /// deliberately explicit (no parsing of the doctor's free-text hints).
    /// Briglia's own packs are installed through `installPack` (see
    /// `privatePack`), never through these recipes.
    private static let installSpecs: [String: InstallSpec] = [
        "ffmpeg":      InstallSpec(manager: "brewFormula", package: "ffmpeg", timeoutSeconds: 900),
        "ffprobe":     InstallSpec(manager: "brewFormula", package: "ffmpeg", timeoutSeconds: 900),
        "pdftoppm":    InstallSpec(manager: "brewFormula", package: "poppler", timeoutSeconds: 600),
        "pdftotext":   InstallSpec(manager: "brewFormula", package: "poppler", timeoutSeconds: 600),
        "pdfinfo":     InstallSpec(manager: "brewFormula", package: "poppler", timeoutSeconds: 600),
        "pandoc":      InstallSpec(manager: "brewFormula", package: "pandoc", timeoutSeconds: 600),
        "openpyxl":    InstallSpec(manager: "pip", package: "openpyxl", timeoutSeconds: 300),
        "python-docx": InstallSpec(manager: "pip", package: "python-docx", timeoutSeconds: 300),
        "python-pptx": InstallSpec(manager: "pip", package: "python-pptx", timeoutSeconds: 300),
        "pillow":      InstallSpec(manager: "pip", package: "pillow", timeoutSeconds: 300),
        "formulas":    InstallSpec(manager: "pip", package: "formulas", timeoutSeconds: 600),
        "pypdfium2":   InstallSpec(manager: "pip", package: "pypdfium2", timeoutSeconds: 300),
    ]

    /// Doctor entries the onboarding can install without asking (small, safe).
    /// LibreOffice is excluded on purpose (600 MB, explicit consent card).
    static func autoInstallable(_ entry: DoctorEntry) -> Bool {
        guard !entry.firstUse else { return false }
        return privatePack(for: entry.name) != nil || installSpecs[entry.name] != nil
    }

    /// Collapse entries that share one package — poppler covers pdftoppm,
    /// pdftotext and pdfinfo; ffmpeg covers ffprobe — so "Installa tutto"
    /// runs each real install once.
    static func uniqueInstallTargets(_ entries: [DoctorEntry]) -> [DoctorEntry] {
        var seen = Set<String>()
        var out: [DoctorEntry] = []
        for entry in entries {
            let key = privatePack(for: entry.name).map { "pack:\($0)" } ?? installSpecs[entry.name]?.package
            guard let key, seen.insert(key).inserted else { continue }
            out.append(entry)
        }
        return out
    }

    /// The package the user sees installed for this entry (e.g. "poppler"
    /// rather than the three poppler binaries separately).
    static func displayName(for entry: DoctorEntry) -> String {
        if let pack = privatePack(for: entry.name) { return PackPinTable.compiled.pin(pack)?.names["en"] ?? pack }
        return installSpecs[entry.name]?.package ?? entry.name
    }

    // MARK: - Environment probes

    /// Absolute path to the brew binary, or nil when Homebrew is absent.
    static func brewPath() -> String? {
        // Test runs: only the refusing shim (PackageManagerGuard, dev builds).
        if let guarded = PackageManagerGuard.lookup("brew") { return guarded }
        let candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    #if os(Linux)
    /// The distribution package manager, probed in order of market share.
    /// Installs run `sudo <manager> …` with inherited stdio so sudo can
    /// prompt on the wizard's terminal.
    struct LinuxPackageManager {
        let name: String          // "apt-get" | "dnf" | "pacman"
        let installArgs: [String] // arguments before the package name
    }

    static func linuxPackageManager() -> LinuxPackageManager? {
        for name in ["apt-get", "dnf", "pacman"] where PlatformBinary.find(name) != nil {
            return LinuxPackageManager(name: name, installArgs: LinuxPackageMap.installArgs(for: name))
        }
        return nil
    }

    /// Map the curated Homebrew package names to their distribution names.
    static func linuxPackageName(forBrewPackage package: String) -> String {
        let manager = linuxPackageManager()?.name ?? "apt-get"
        return LinuxPackageMap.package(package, manager: manager)
    }

    /// Public entry for the wizard's required-package installs (poppler,
    /// imagemagick). Returns nil on success, else a one-line failure.
    static func installLinuxPackage(_ package: String) async -> String? {
        guard let manager = linuxPackageManager() else {
            return "no supported package manager found (apt-get/dnf/pacman)"
        }
        return linuxInstall(package, manager: manager)
    }

    /// Synchronous apt-get install of one package through the terminal
    /// hand-off (PythonRuntime's missing python3.X-venv). nil = installed.
    static func installLinuxPackageSync(_ package: String) -> String? {
        guard PlatformBinary.find("apt-get") != nil else { return "apt-get not found" }
        return linuxInstall(package, manager: LinuxPackageManager(name: "apt-get", installArgs: LinuxPackageMap.installArgs(for: "apt-get")))
    }

    /// `sudo <manager> install -y <package>` with inherited stdio (interactive
    /// sudo). Returns nil on success, else a one-line failure. The child must
    /// own the terminal (sudo password, dpkg conffile/trigger prompts), so it
    /// runs through TerminalHandoff — a plain spawn leaves it in a background
    /// process group whose first tty read SIGTTIN-freezes the install.
    ///
    /// apt-get: the process's first install refreshes the package lists first
    /// (`sudo apt-get update`, once per process; LinuxInstallSession).
    private static func linuxInstall(_ package: String, manager: LinuxPackageManager) -> String? {
        guard PlatformBinary.find("sudo") != nil else { return "sudo not found" }
        guard let managerPath = PlatformBinary.find(manager.name) else { return "\(manager.name) not found" }
        return linuxInstallSession.install(package, manager: manager.name, managerPath: managerPath)
    }

    /// Plan §31.7: Briglia's AppArmor profile for its own Chromium packs
    /// (Ubuntu ≥ 23.10), root-owned 0644, loaded at once. nil = installed.
    static func installChromiumAppArmorProfile(_ text: String) -> String? {
        guard let sudo = PlatformBinary.find("sudo") else { return "sudo not found" }
        guard let parser = ["/sbin/apparmor_parser", "/usr/sbin/apparmor_parser"].first(where: { RuntimeFS.kind($0) == .regular }) else {
            return "apparmor_parser not found"
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-apparmor-\(UUID().uuidString)")
        do { try PrivateStorage.writeAtomically(Data(text.utf8), to: tmp, mode: 0o644) } catch { return "\(error)" }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dest = LinuxChromiumSystem.profilePath(uid: getuid())
        switch runThroughTerminal(executable: sudo, arguments: ["install", "-m", "0644", "-o", "root", "-g", "root", tmp.path, dest]) {
        case .exited(0): break
        case let other: return "installing \(dest) failed: \(other)"
        }
        switch runThroughTerminal(executable: sudo, arguments: [parser, "-r", dest]) {
        case .exited(0):
            LinuxChromiumSystem.recordLoaded(text)       // a failed load is retried by the next setup
            return nil
        case let other: return "loading \(dest) failed: \(other)"
        }
    }

    /// The process's installer run (the wizard, `briglia python-env install`).
    private static let linuxInstallSession = LinuxInstallSession(run: { argv in
        guard let sudo = PlatformBinary.find("sudo") else { return .launchFailed("sudo not found") }
        return runThroughTerminal(executable: sudo, arguments: argv)
    }, announce: { print("  \($0)") })
    #endif

    /// One command through the terminal hand-off, with its outcome as the
    /// installer session needs it: a signal death stays a signal
    /// (`terminationReason`), never an exit status (Codex round 1, P2).
    static func runThroughTerminal(executable: String, arguments: [String]) -> LinuxInstallSession.Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        do { try TerminalHandoff.runLendingForeground(process) } catch {
            return .launchFailed(error.localizedDescription)
        }
        if process.terminationReason == .uncaughtSignal { return .signaled(process.terminationStatus) }
        return .exited(process.terminationStatus)
    }

    /// Absolute path to the python3 the agent's bash tool would resolve.
    static func python3Path() -> String? {
        #if os(macOS)
        return macPython3Path()
        #else
        let result = ProcessRunner.runBlockingProcess(
            executable: "/usr/bin/which", args: ["python3"], timeoutSeconds: 5
        )
        guard let out = result.stdout?.trimmingCharacters(in: .whitespacesAndNewlines),
              !out.isEmpty, FileManager.default.isExecutableFile(atPath: out) else {
            return nil
        }
        return out
        #endif
    }

    #if os(macOS)
    /// macOS (owner, 2026-11-10; Codex plan review r1): the python3 the
    /// agent's bash tool resolves when it is a working Python 3, else the
    /// first working one Briglia scans (python3, python3.14…python3.11 in
    /// PATH, /opt/homebrew/bin, /usr/local/bin, /usr/bin). Homebrew's
    /// python@3.X has only versioned names, and a broken python3 first on
    /// PATH must not blind the tools check. nil = no working Python 3 at all.
    static func macPython3Path() -> String? {
        // A status probe must not run a Briglia launcher (it can ask the
        // owner to install a pack). The private pack has its own readiness row.
        let path = RuntimeSeams.env("BRIGLIA_PYTHON_TEST_BASE_DIRS")
            ?? BashTools.augmentedPath(ProcessInfo.processInfo.environment["PATH"])
        let first = PackCLT.find("python3", on: path) ?? ""
        return firstWorkingPython((first.isEmpty ? [] : [first]) + PythonRuntime.baseCandidates(), works: runsPython3)
    }

    /// The first executable candidate (each tried once) that `works`.
    static func firstWorkingPython(_ candidates: [String], works: (String) -> Bool) -> String? {
        var tried = Set<String>()
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            guard let c = PackCLT.pythonForProbe(candidate), tried.insert(c).inserted,
                  PackLaunchers.header(of: c) == nil, !PackLaunchers.isLegacyPythonWrapper(c) else { continue }
            if works(c) { return c }
        }
        return nil
    }

    /// Runs and reports Python 3 (Apple's 3.9 is fine: the tools check is
    /// stdlib only).
    static func runsPython3(_ path: String) -> Bool {
        let r = RuntimeProcess.runBlocking(path, ["-c", "import sys; print(sys.version_info[0])"],
                                           env: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()], cwd: nil, timeout: 20)
        return r.status == 0 && r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "3"
    }
    #endif

    /// Whether plain `pip install` works (PEP 668 check), probed the same way
    /// pip itself decides: the EXTERNALLY-MANAGED marker file next to stdlib.
    static func pipStatus() -> PipStatus {
        guard let python = python3Path() else { return .pythonMissing }
        let probe = ProcessRunner.runBlockingProcess(
            executable: python,
            args: ["-c", "import sysconfig, os; print(os.path.exists(os.path.join(sysconfig.get_paths()['stdlib'], 'EXTERNALLY-MANAGED')))"],
            timeoutSeconds: 10
        )
        guard let out = probe.stdout?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            // pip itself may be missing — treat as OK-ish: installs will fail
            // with a visible error the UI surfaces, and guidance is shown.
            return .ok
        }
        return out == "True" ? .externallyManaged : .ok
    }

    /// Names never mandatory for the desktop quick setup (the old HTML-to-PDF
    /// row of earlier doctors; toolchain plan §33.6 marks first-use rows itself).
    static let doctorExclusions: Set<String> = ["html-to-pdf engine"]

    struct DesktopStatus: Equatable {
        var doctorRan: Bool
        var missing: [String]
        var libreOffice: Bool
        var mandatoryMissing: [String]
        /// Linux Layer 1 the system lacks, found by its programs (toolchain
        /// §3, §4.4; M3): the skills' doctor never checks ImageMagick, zip,
        /// unzip or xz. Logical names (`LinuxPackageMap.layerOne`).
        var layerOneMissing: [String] = []
        /// Briglia's own setup-layer packs not ready yet (macOS, M3).
        var packsMissing: [String] = []
        var complete: Bool { doctorRan && mandatoryMissing.isEmpty && libreOffice && layerOneMissing.isEmpty && packsMissing.isEmpty }
        /// Everything a person sees as missing.
        var allMissing: [String] { mandatoryMissing + (libreOffice ? [] : ["LibreOffice"]) + layerOneMissing.filter { !mandatoryMissing.contains($0) } + packsMissing }
    }

    static func desktopStatus() -> DesktopStatus {
        // A system LibreOffice is not a setup item on any platform (§33.6):
        // the skills reach LibreOffice only through `__office-convert`
        // (Briglia's own on first use; none on Ubuntu Touch).
        let libre = true
        var s: DesktopStatus
        if let report = runDoctor() {
            let missing = report.missing.map(\.name)
            let mandatory = report.missing.filter { !$0.firstUse && !doctorExclusions.contains($0.name) }.map(\.name)
            s = DesktopStatus(doctorRan: true, missing: missing, libreOffice: libre, mandatoryMissing: mandatory)
        } else {
            s = DesktopStatus(doctorRan: false, missing: [], libreOffice: libre, mandatoryMissing: [])
        }
        s.layerOneMissing = layerOneMissing()
        s.packsMissing = setupPacksMissing()
        return s
    }

    /// Linux Layer 1 missing on this computer (empty elsewhere and on Ubuntu Touch).
    static func layerOneMissing() -> [String] {
        #if os(Linux)
        guard !AgentServiceSupport.isUbuntuTouch() else { return [] }
        return LinuxPackageMap.missingLayerOne(find: { PlatformBinary.find($0) })
        #else
        return []
        #endif
    }

    /// The setup-layer and Layer-1 packs (python aside: its own job) that
    /// are Briglia's own on this platform and not ready with their
    /// dependencies; a pack that is only another's dependency comes with it
    /// (fonts with ffmpeg). macOS only: on Linux the assistant converges them.
    static func setupPacksMissing(_ t: PackPinTable = PackPinTable.compiled) -> [String] {
        guard t.platform == .macosArm64 else { return [] }
        let deps = Set(t.pins.flatMap(\.dependsOn))
        return t.pins.filter { pin in
            (pin.layer == "setup" || pin.layer == "infra") && pin.id != PythonPack.id && !deps.contains(pin.id)
                && pin.platform(.macosArm64)?.provider == .private
        }.filter { pin in
            if case .ok = PackStore.resolveClosure(pin.id, table: t) { return false }
            return true
        }.map(\.id)
    }

    /// Briglia's own pack for a doctor entry on this platform (M3: ffmpeg and
    /// ffprobe come from the ffmpeg pack where it is private), or nil.
    static func privatePack(for entryName: String, table t: PackPinTable = PackPinTable.compiled) -> String? {
        guard let p = t.platform else { return nil }
        let pack = entryName == "ffprobe" ? "ffmpeg" : SkillRequirements.canonical(entryName)
        // Every pack row of the requirement-based doctor (§33.6), plus ffprobe.
        return t.pin(pack)?.platform(p)?.provider == .private ? pack : nil
    }

    /// Briglia provides LibreOffice itself on first use (plan §32.1, §33.6):
    /// the official app on a Mac (§26), the pack on Linux.
    static func officeFromBriglia(_ t: PackPinTable = PackPinTable.compiled) -> Bool {
        guard let p = t.platform else { return false }
        if p == .macosArm64 { return true }
        return t.pin("libreoffice")?.platform(p)?.provider == .private
    }

    /// Installs one of Briglia's packs (the running assistant first, else in
    /// the foreground), then writes the launchers so the tools check sees
    /// it. nil = ready.
    nonisolated(unsafe) static var packInstaller: @Sendable (String) -> Int32 = { pack in
        PackToolchainCLI.install(pack, retry: false, table: PackPinTable.compiled, emit: { print("  \($0)") })
    }
    static func installPack(_ pack: String) async -> String? {
        let code: Int32 = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: packInstaller(pack)) }
        }
        guard code == 0 else { return "Briglia's \(pack) could not be installed (`briglia-toolchain status \(pack)` says why)" }
        _ = PackLaunchers.sync(PackLaunchers.liveContext())
        return nil
    }

    /// True when LibreOffice is installed (app bundle or PATH).
    static func libreOfficePresent() -> Bool {
        if FileManager.default.fileExists(atPath: "/Applications/LibreOffice.app/Contents/MacOS/soffice") {
            return true
        }
        return PlatformBinary.find("soffice") != nil
    }

    // MARK: - Doctor report

    /// Run the bundled skills_doctor.py and split its report into
    /// present/missing entries. Returns nil when the report can't be produced
    /// (python3 missing, script failed to launch, malformed output).
    /// The doctor's Toolchain list without the LibreOffice requirement row
    /// when the "Office conversion" line reports LibreOffice (§34.7: one line).
    static func doctorPresentation(_ r: (present: [DoctorEntry], missing: [DoctorEntry]), officeLineShown: Bool)
        -> (present: [DoctorEntry], missing: [DoctorEntry]) {
        guard officeLineShown else { return r }
        return (r.present.filter { $0.name != OfficePack.id }, r.missing.filter { $0.name != OfficePack.id })
    }

    static func runDoctor() -> (present: [DoctorEntry], missing: [DoctorEntry])? {
        // Toolchain plan §33.6: where Briglia's toolchain applies, the report
        // comes from the bundled skills' `requires:` (local files only).
        if PackPinTable.compiled.platform != nil { return requirementDoctor() }
        // The python pack (toolchain §4.2), held under its use lock while the
        // check runs: its interpreter checks the packages, and is the stdlib
        // launcher too when no other python3 works (a bare Mac).
        if PythonPack.applies(), PythonPack.readySelection() != nil,
           let report = try? PackStore.withUse(PythonPack.id, table: PackPinTable.compiled, { lease -> (present: [DoctorEntry], missing: [DoctorEntry])? in
               guard let dir = lease.paths[PythonPack.id] else { return nil }
               let py = dir + "/" + PackPythonRecipe.interpreter
               return runDoctor(python: python3Path() ?? py, envPython: py)
           }) {
            return report
        }
        guard let python = python3Path() else { return nil }
        // The venv of earlier releases, unless the pack retired it.
        var envPython = ""
        if case .run(let venvPython) = PythonRuntime.execDecision(), !(PythonPack.applies() && PythonPack.legacyRetiredAt() != nil) {
            envPython = venvPython
        }
        return runDoctor(python: python, envPython: envPython)
    }

    /// The requirement-based report (§33.6): one entry per distinct
    /// requirement of the bundled skills; render and on-use rows are
    /// `firstUse` (never mandatory, never installed in bulk).
    nonisolated(unsafe) static var requirementSkillsForTesting: [(name: String, raw: String?)]?
    static func requirementDoctor(table: PackPinTable = PackPinTable.compiled,
                                  usable: ((String) -> Bool)? = nil,
                                  macAppValid: ((MacAppID) -> Bool)? = nil,
                                  missingComponent: ((String) -> String?)? = nil,
                                  officeLibrariesMissing: (() -> [String])? = nil,
                                  packageManager: (() -> String?)? = nil) -> (present: [DoctorEntry], missing: [DoctorEntry]) {
        let skills = requirementSkillsForTesting
            ?? SkillsRegistry.bundledSkills().map { (name: $0.name, raw: $0.requiresRaw) }
        let rows = SkillRequirements.rows(
            skills: skills, table: table,
            usable: usable ?? { p in if case .ok = PackStore.resolveClosure(p, table: table) { return true }; return false },
            macAppValid: macAppValid ?? { MacAppDetector.cached($0).selected != nil })
        // A row missing only a dependency (Linux ffmpeg with its tools
        // present, the fonts pack missing) names that component (§33.6).
        let component = missingComponent ?? { p in
            if case .notReady(let dep, _) = PackStore.resolveClosure(p, table: table), dep != p { return dep }
            return nil
        }
        // The LibreOffice pack (Linux): its own state also depends on the
        // system libraries it loads (§32.4): installs on first use, ready,
        // or installed but missing system libraries. Never the distro's
        // LibreOffice package.
        let officeMissing: [String] = {
            guard let p = table.platform, p != .macosArm64, table.pin(OfficePack.id)?.platform(p)?.provider == .private else { return [] }
            return (officeLibrariesMissing ?? { OfficeLinuxLibraries.missingHere(platform: p) })()
        }()
        let officeLine = officeMissing.isEmpty ? nil
            : OfficeLinuxLibraries.installLine(missing: officeMissing, manager: (packageManager ?? { LinuxPackageMap.detectManager() })())
        var present: [DoctorEntry] = [], missing: [DoctorEntry] = []
        for row in rows where row.offered {
            let what = row.scope == .load ? "needed by" : (row.scope == .render ? "page rendering in" : "optional in")
            var e = DoctorEntry(name: row.id, kind: row.kind, install: row.install,
                                impact: "\(what) \(row.skills.joined(separator: ", "))", firstUse: row.scope != .load)
            if row.id == OfficePack.id, row.kind != "app", !officeMissing.isEmpty {
                let libs = officeMissing.joined(separator: ", ")
                if row.present {
                    // Installed, but it cannot start here. Still never a setup
                    // item of its own: the setup step adds these libraries
                    // once a LibreOffice need has appeared (§32.4).
                    let fix = officeLine.map { "run `\($0)`" } ?? "install them with the package manager (sudo)"
                    var m = DoctorEntry(name: row.id, kind: row.kind, install: officeLine ?? "",
                                        impact: e.impact, firstUse: true)
                    m.state = "installed, but missing system libraries (\(libs)): \(fix)"
                    missing.append(m)
                    continue
                }
                e = DoctorEntry(name: e.name, kind: e.kind, install: e.install,
                                impact: "\(e.impact); will also need system libraries (\(libs))", firstUse: e.firstUse)
            }
            if row.present { present.append(e); continue }
            if row.kind != "app", let dep = component(row.id) {
                e = DoctorEntry(name: dep, kind: "pack", install: "briglia-toolchain install \(dep)",
                                impact: "needed by \(row.id) (\(e.impact))", firstUse: e.firstUse)
            }
            if let i = missing.firstIndex(where: { $0.name == e.name }) {
                if missing[i].firstUse && !e.firstUse { missing[i] = e }
            } else {
                missing.append(e)
            }
        }
        return (present, missing)
    }

    static func runDoctor(python: String, envPython: String) -> (present: [DoctorEntry], missing: [DoctorEntry])? {
        // Platforms without Briglia's toolchain only (Ubuntu Touch, §33.1 item 3).
        guard let script = Bundle.module.resourceURL?
            .appendingPathComponent("PythonEnv/legacy_doctor.py").path,
              FileManager.default.fileExists(atPath: script) else { return nil }

        // The base python3 is only a stdlib launcher here; Python packages
        // are checked in Briglia's private environment (security plan v24
        // §7.9.4, R21-3): BRIGLIA_PYTHON_ENV names its interpreter, or is
        // empty when none is set up (never the shared site-packages).
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = BashTools.augmentedPath(env["PATH"])
        env["BRIGLIA_PYTHON_ENV"] = envPython
        let result = RuntimeProcess.runBlocking(python, [script], env: env, cwd: URL(fileURLWithPath: "/"), timeout: 120)
        guard result.status == 0,
              let data = result.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        func entries(_ key: String) -> [DoctorEntry] {
            guard let raw = root[key] as? [[String: Any]] else { return [] }
            return raw.compactMap { dict in
                guard let name = dict["name"] as? String else { return nil }
                return DoctorEntry(
                    name: name,
                    kind: dict["kind"] as? String ?? "",
                    install: dict["install"] as? String ?? "",
                    impact: dict["impact"] as? String ?? ""
                )
            }
        }
        return (entries("present"), entries("missing"))
    }

    // MARK: - Installs

    /// Install one auto-installable entry. Returns nil on success, otherwise a
    /// one-line human-readable failure (surfaced in the UI verbatim).
    ///
    /// `pipBreakSystemPackages`: on PEP 668 machines the only way to make the
    /// agent's `python3 -m pip install …` line work unattended is to relax the
    /// externally-managed guard. Briglia's onboarding already recommends a
    /// dedicated Mac, where that trade-off is acceptable and explicit.
    static func install(
        _ entry: DoctorEntry,
        pipBreakSystemPackages: Bool
    ) async -> String? {
        // Briglia's own ffmpeg (toolchain M3, R5): never Homebrew's where the pack exists.
        if let pack = privatePack(for: entry.name) { return await installPack(pack) }
        guard let spec = installSpecs[entry.name] else {
            return "nessuna installazione automatica prevista per \(entry.name)"
        }
        switch spec.manager {
        case "pip":
            // Every Python package goes into Briglia's private venv from the
            // reviewed lock (security plan v24 §7.9.4): never `pip install`
            // into the shared interpreter, never --break-system-packages.
            switch await PythonRuntime.converge(trigger: .install) {
            case .ready, .notSetUp: return nil
            case .unavailable(let w), .failed(let w): return w
            }
        case "brewFormula", "brewCask":
            #if os(Linux)
            guard let manager = linuxPackageManager() else {
                return "no supported package manager found (apt-get/dnf/pacman)"
            }
            return linuxInstall(LinuxPackageMap.package(spec.package, manager: manager.name), manager: manager)
            #else
            guard let brew = brewPath() else { return "Homebrew not found: install it from https://brew.sh" }
            let args = spec.manager == "brewCask"
                ? ["install", "--cask", spec.package]
                : ["install", spec.package]
            let result = await ProcessRunner.runProcessAsync(
                executable: brew, args: args, timeoutSeconds: spec.timeoutSeconds
            )
            return result.failureDetail
            #endif
        default:
            return "gestore pacchetti sconosciuto"
        }
    }

    /// The 600 MB optional install, always behind its own explicit button.
    /// Where Briglia provides LibreOffice on first use (§32.7) there is
    /// nothing to install here.
    static func installLibreOffice() async -> String? {
        if officeFromBriglia() { return nil }
        #if os(Linux)
        guard let manager = linuxPackageManager() else {
            return "no supported package manager found (apt-get/dnf/pacman)"
        }
        return linuxInstall(LinuxPackageMap.package("libreoffice", manager: manager.name), manager: manager)
        #else
        guard let brew = brewPath() else { return "Homebrew not found: install it from https://brew.sh" }
        let result = await ProcessRunner.runProcessAsync(
            executable: brew, args: ["install", "--cask", "libreoffice"], timeoutSeconds: 2400
        )
        return result.failureDetail
        #endif
    }
}
