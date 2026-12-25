import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Environment (every side effect behind a closure, for the selftest)

struct QuickSetupEnvironment {
    var isLinux: Bool = {
        #if os(Linux)
        return true
        #else
        return false
        #endif
    }()
    var subscription: ([String: Any], () throws -> Void) async -> [String: Any] = { await SubscriptionSetup().perform($0, ownsLease: true, checkpoint: $1) }
    var probe: ([String: Any]) async -> [String: Any] = {
        if $0["kind"] as? String == "chatgpt" {
            var request = $0; request.removeValue(forKey: "kind"); request["action"] = "probe"
            return await SubscriptionSetup().perform(request, ownsLease: true)
        }
        return await SetupAPICore.probe($0)
    }
    var apply: ([String: Any], () throws -> Void) async -> [String: Any] = { await SetupAPICore.apply($0, ownsLease: true, checkpoint: $1) }
    var storedValue: (String) -> String? = { KeychainHelper.load(key: $0) }
    var saveBatch: ([String: String?]) throws -> Void = { try KeychainHelper.saveBatch($0) }
    var fsyncConfigDirectory: () throws -> Void = { try PrivateStorage.fsyncDirectory(StoragePaths.configRoot.path) }
    var fullDiskAccessGranted: () -> Bool = { PermissionsService.fullDiskAccessGranted() }
    var terminalAppName: () -> String = {
        #if os(macOS)
        return QuickSetupEvidence.terminalAppName()
        #else
        return "your terminal"
        #endif
    }
    var openSettingsPane: () -> Void = {
        #if os(macOS)
        _ = ProcessRunner.runBlockingProcess(
            executable: "/usr/bin/open",
            args: ["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"], timeoutSeconds: 10)
        #endif
    }
    var keepAwakeHeld: () -> Bool = { KeepAwake.isHeld && (KeepAwake.assertionListedBySystem(reason: KeepAwake.defaultReason) ?? true) }
    var autoSuspendVerdict: () -> AutoSuspendCensus.Verdict = {
        #if os(Linux)
        return PermissionsService.autoSuspendVerdict()
        #else
        return .sleepImpossible
        #endif
    }
    var disableGnomeAutoSuspend: () -> Bool = {
        #if os(Linux)
        return PermissionsService.disableGnomeAutoSuspend()
        #else
        return false
        #endif
    }
    var toolchainStatus: () -> ToolchainService.DesktopStatus = { ToolchainService.desktopStatus() }
    /// Jobs to run for the missing part of the toolchain, in order.
    var toolchainJobs: (ToolchainService.DesktopStatus) -> [SetupJobRunner.Spec] = QuickSetupEnvironment.defaultToolchainJobs
    var maskSleepTargetsJob: () -> SetupJobRunner.Spec? = {
        guard let sudo = PlatformBinary.find("sudo"), let systemctl = PlatformBinary.find("systemctl") else { return nil }
        return SetupJobRunner.Spec(row: "keepawake", command: [sudo, systemctl, "mask", "sleep.target", "suspend.target", "hibernate.target", "hybrid-sleep.target"],
                                   mode: .terminalHandoff, timeout: 300, label: "mask sleep targets")
    }
    var installAgentMail: (_ progress: @escaping @Sendable (String) -> Void, _ checkpoint: () throws -> Void, _ runner: SetupJobRunner) async -> String? = { progress, checkpoint, _ in
        do { try checkpoint() } catch { return "cancelled" }
        // Briglia's private copy (security plan v24 §7.8.1); never ~/.local/bin.
        return await AgentMailService.installAgentMailBinary(progress: progress)
    }
    var agentMailInstalled: () -> Bool = { AgentMailService.agentMailBrokerInstalled() }
    // Linux service
    var installUnit: () throws -> Void = QuickSetupEnvironment.defaultInstallUnit
    var enableService: (SetupJobRunner) async -> String? = QuickSetupEnvironment.defaultEnableService
    /// Async so the 20-second stability window never blocks the workflow
    /// actor (a blocked actor could not observe Enter's revocation).
    var serviceEvidence: () async -> (ok: Bool, linger: Bool, detail: String) = {
        #if os(Linux)
        let e = await QuickSetupEvidence.serviceEvidence()
        return (e.ok, e.linger, e.detail)
        #else
        return (false, false, "no service on macOS")
        #endif
    }
    var stopService: () -> Bool = {
        #if os(Linux)
        return AgentServiceSupport.run("systemctl", ["--user", "stop", AgentServiceSupport.ownUnitName]).status == 0
        #else
        return false
        #endif
    }
    var releaseLease: () -> Void = {}
    var reacquireLease: () -> Bool = { true }
    var log: (String) -> Void = { print($0) }

    /// Dev builds only: `BRIGLIA_DEV_QUICKSETUP_STUBS=1` replaces the
    /// system-row evidence and installers with stubs (a marker file under the
    /// data root stands in for "toolchain installed"), so the headless smoke
    /// and the browser test can run the whole flow on any machine.
    static func applyDevStubsIfRequested(_ env: inout QuickSetupEnvironment) {
        guard adaCLIVersion.hasSuffix("-dev"),
              ProcessInfo.processInfo.environment["BRIGLIA_DEV_QUICKSETUP_STUBS"] == "1" else { return }
        let marker = StoragePaths.dataRoot.appendingPathComponent(".stub-toolchain-installed").path
        let serviceMarker = StoragePaths.dataRoot.appendingPathComponent(".stub-service-started").path
        let fm = FileManager.default
        env.fullDiskAccessGranted = { ProcessInfo.processInfo.environment["BRIGLIA_DEV_STUB_FDA"] != "0" }
        // keepAwakeHeld stays REAL: the headless/browser runs prove the
        // assertion quick setup holds is the one the row verifies (macOS).
        env.autoSuspendVerdict = { .sleepImpossible }
        env.agentMailInstalled = { true }
        env.toolchainStatus = {
            let installed = fm.fileExists(atPath: marker)
            return ToolchainService.DesktopStatus(doctorRan: true, missing: installed ? [] : ["pandoc"],
                                                  libreOffice: installed, mandatoryMissing: installed ? [] : ["pandoc"])
        }
        env.toolchainJobs = { _ in
            let slow = ProcessInfo.processInfo.environment["BRIGLIA_DEV_STUB_SLOW_TOOLCHAIN"] ?? "0"
            return [SetupJobRunner.Spec(row: "toolchain", command: ["/bin/sh", "-c", "echo stub: installing toolchain; sleep \(slow); touch '\(marker)'; echo stub: done"],
                                        mode: .detached, timeout: 120, label: "stub toolchain install")]
        }
        env.installUnit = { }
        env.enableService = { _ in fm.createFile(atPath: serviceMarker, contents: Data()); return nil }
        env.serviceEvidence = { (fm.fileExists(atPath: serviceMarker), true, "stub service active") }
        env.stopService = { unlink(serviceMarker); return true }
        env.maskSleepTargetsJob = { nil }
    }

    /// Seam: the python pack exists on this platform (selftests of the
    /// Homebrew/venv paths of earlier releases turn it off).
    nonisolated(unsafe) static var packPythonApplies: () -> Bool = { PythonPack.applies() }

    /// Seam: the python3.X-venv package the menu must install (selftests).
    nonisolated(unsafe) static var venvPackageNeeded: () -> String? = { PythonRuntime.venvPackageNeededBlocking() }
    #if os(macOS)
    /// Seam: the Homebrew Python formula the tools install adds first (selftests).
    nonisolated(unsafe) static var pythonFormulaNeeded: () -> String? = { PythonRuntime.homebrewPythonFormulaNeededBlocking() }

    /// `brew install python@3.<max>`: detached (no password), the same
    /// environment as the interactive install (PythonRuntime).
    static func pythonFormulaJob(brew: String, formula: String) -> SetupJobRunner.Spec {
        .init(row: "toolchain", command: [brew, "install", formula], mode: .detached, timeout: 1800,
              environment: PythonRuntime.homebrewInstallEnvironment, label: "brew install \(formula)")
    }
    #endif

    /// Seam: Briglia provides LibreOffice itself (selftests).
    nonisolated(unsafe) static var officeFromBriglia: () -> Bool = { ToolchainService.officeFromBriglia() }

    /// Seam: a pack is Briglia's own (private) on this platform (selftests).
    nonisolated(unsafe) static var packApplies: (String) -> Bool = { id in
        let t = PackPinTable.compiled
        guard let p = t.platform else { return false }
        return t.pin(id)?.platform(p)?.provider == .private
    }

    /// `briglia toolchain install <pack>` for each missing setup-layer pack
    /// (a pack that is only another pack's dependency comes with it).
    static func setupPackJobs(_ packs: [String]) -> [SetupJobRunner.Spec] {
        packs.map { id in
            .init(row: "toolchain", command: [AgentMailService.brigliaPath(), "toolchain", "install", id], mode: .detached,
                  timeout: 1800, label: "briglia toolchain install \(id)")
        }
    }

    static func defaultToolchainJobs(_ status: ToolchainService.DesktopStatus) -> [SetupJobRunner.Spec] {
        var jobs: [SetupJobRunner.Spec] = []
        let missing = Set(status.mandatoryMissing)
        let pipPackages = ["python-docx", "python-pptx", "pillow", "pypdfium2", "formulas", "openpyxl"].filter { missing.contains($0) }
        // Python packages: ONE job building Briglia's private venv from the
        // reviewed lock (security plan v24 §7.9.4); never the shared pip.
        let pythonEnvJob = SetupJobRunner.Spec(row: "toolchain", command: [AgentMailService.brigliaPath(), "python-env", "install"],
                                               mode: .detached, timeout: 3600, label: "briglia python-env install")
        // The tools check could not run (no working Python 3) where the
        // python pack exists (toolchain §4.2): installing the pack comes
        // first, needs no Homebrew and no password, and the menu checks again
        // afterwards (the same run, MenuWorkflow.installTools).
        if !status.doctorRan, packPythonApplies() { jobs.append(pythonEnvJob) }
        // The requirement-based tools check (toolchain §33.6) names the
        // python pack itself: the same one job, once, needing no Homebrew.
        if missing.contains("python"), !jobs.contains(where: { $0.command == pythonEnvJob.command }) { jobs.append(pythonEnvJob) }
        // Every other missing pack the skills need (toolchain §33.6; e.g. the
        // fonts Linux ffmpeg depends on): `briglia toolchain install`, never
        // a package manager; with or without a running assistant.
        var packRows = status.mandatoryMissing.filter { $0 != "python" && packApplies($0) }
        #if os(macOS)
        // Layer 1 and the rest of the setup layer from Briglia's own packs
        // (toolchain §4.4, M3): no Homebrew, no password. The fonts pack
        // comes with ffmpeg (its dependency).
        packRows = status.packsMissing + packRows.filter { !status.packsMissing.contains($0) }
        #endif
        jobs += setupPackJobs(packRows)
        #if os(macOS)
        guard let brew = ToolchainService.brewPath() else { return jobs }
        // The tools check could not run at all (no working Python 3 anywhere)
        // and no usable 3.11–3.<max>: Homebrew's python@3.<max> first; the
        // menu checks again and installs what it then reports, in the same
        // run (MenuWorkflow.installTools; Codex plan review r1).
        if !status.doctorRan, let formula = pythonFormulaNeeded() {
            jobs.append(pythonFormulaJob(brew: brew, formula: formula))
        }
        var formulas: [String] = []
        if !missing.isDisjoint(with: ["pdfinfo", "pdftotext", "pdftoppm", "pdfseparate", "pdfunite"]) { formulas.append("poppler") }
        if !missing.isDisjoint(with: ["ffmpeg", "ffprobe"]), !packApplies("ffmpeg") { formulas.append("ffmpeg") }
        if missing.contains("pandoc"), !packApplies("pandoc") { formulas.append("pandoc") }
        for f in formulas {
            jobs.append(.init(row: "toolchain", command: [brew, "install", f], mode: .detached, timeout: 900,
                              environment: ["HOMEBREW_NO_AUTO_UPDATE": "1"], label: "brew install \(f)"))
        }
        if !pipPackages.isEmpty {
            // No usable Python 3.11–3.<max> anywhere Briglia scans (Apple's
            // 3.9 only, only a newer one, none): Homebrew's python@3.<max>
            // first, as its own job, before the python-env job needs it
            // (owner, 2026-11-10). Never when one exists.
            if let formula = pythonFormulaNeeded() { jobs.append(pythonFormulaJob(brew: brew, formula: formula)) }
            if !jobs.contains(where: { $0.command == pythonEnvJob.command }) { jobs.append(pythonEnvJob) }
        }
        // §32.7: never Homebrew's LibreOffice; the official app installs on
        // first use (§26.3).
        if !status.libreOffice, !officeFromBriglia() {
            jobs.append(.init(row: "toolchain", command: [brew, "install", "--cask", "libreoffice"], mode: .detached, timeout: 2400,
                              environment: ["HOMEBREW_NO_AUTO_UPDATE": "1"], label: "brew install --cask libreoffice"))
        }
        #else
        guard let manager = ToolchainService.linuxPackageManager(), let sudo = PlatformBinary.find("sudo"),
              let managerPath = PlatformBinary.find(manager.name) else { return jobs }
        // Debian/Ubuntu python without python3.X-venv: installed in this
        // terminal job, before the detached python-env job needs it.
        let venv = (!pipPackages.isEmpty && manager.name == "apt-get") ? venvPackageNeeded() : nil
        jobs += linuxSystemJobs(status, manager: manager.name, managerPath: managerPath, sudo: sudo, venv: venv,
                                officeLibraries: OfficeLinuxLibraries.setupPackages(manager: manager.name, missing: OfficeLinuxLibraries.missingHere(),
                                                                                    needAppeared: OfficeLinuxLibraries.needAppeared()))
        if !pipPackages.isEmpty, !jobs.contains(where: { $0.command == pythonEnvJob.command }) { jobs.append(pythonEnvJob) }
        #endif
        return jobs
    }

    /// Linux's one sudo step (pure: the selftests drive it with fake paths):
    /// Layer 1 the status found missing by its programs (toolchain §4.4, M3:
    /// the skills' doctor never reported ImageMagick, zip, unzip or xz),
    /// pandoc and LibreOffice as before, and the venv package.
    /// `officeLibraries` (§32.4): the LibreOffice pack's missing system
    /// libraries, once a LibreOffice need has appeared; they join this one
    /// step (no new sudo prompt).
    static func linuxSystemJobs(_ status: ToolchainService.DesktopStatus, manager: String, managerPath: String, sudo: String,
                                venv: String?, officeLibraries: [String] = []) -> [SetupJobRunner.Spec] {
        let doctor = Set(status.mandatoryMissing)
        var logical = status.layerOneMissing
        // What the skills' doctor reports missing still counts (as before M3).
        if !doctor.isDisjoint(with: ["pdfinfo", "pdftotext", "pdftoppm", "pdfseparate", "pdfunite"]) { logical.append("poppler") }
        if !doctor.isDisjoint(with: ["magick", "identify", "convert", "imagemagick"]) { logical.append("imagemagick") }
        if !doctor.isDisjoint(with: ["ffmpeg", "ffprobe"]) { logical.append("ffmpeg") }
        // §32.7: pandoc and LibreOffice come from Briglia's packs where they
        // exist, never from the distribution.
        if doctor.contains("pandoc"), !packApplies("pandoc") { logical.append("pandoc") }
        if !status.libreOffice, !packApplies(OfficePack.id) { logical.append("libreoffice") }
        var packages: [String] = []
        for l in logical {
            let p = LinuxPackageMap.package(l, manager: manager)
            if !packages.contains(p) { packages.append(p) }
        }
        for p in officeLibraries where !packages.contains(p) { packages.append(p) }
        if let venv { packages.append(venv) }
        return linuxPackageJobs(manager: manager, managerPath: managerPath, sudo: sudo, packages: packages)
    }

    /// The terminal jobs installing `packages` with the distribution's
    /// manager: apt-get first refreshes its package lists (field report
    /// 2026-11-18: stale lists → "404 Not Found" for a package whose security
    /// update replaced the old .deb). The refresh is best effort: if it
    /// fails, the install still runs and the menu adds the refresh's reason
    /// to the install's failure. Pure (the selftest pins it on any platform).
    static func linuxPackageJobs(manager: String, managerPath: String, sudo: String, packages: [String]) -> [SetupJobRunner.Spec] {
        guard !packages.isEmpty else { return [] }
        var jobs: [SetupJobRunner.Spec] = []
        if let refresh = LinuxPackageMap.refreshCommand(manager: manager, managerPath: managerPath) {
            jobs.append(.init(row: "toolchain", command: [sudo] + refresh, mode: .terminalHandoff, timeout: 600,
                              environment: ["DEBIAN_FRONTEND": "noninteractive"], label: "\(manager) update", bestEffort: true))
        }
        jobs.append(.init(row: "toolchain", command: [sudo] + LinuxPackageMap.installCommand(manager: manager, managerPath: managerPath, packages: packages),
                          mode: .terminalHandoff, timeout: 2400, environment: ["DEBIAN_FRONTEND": "noninteractive"],
                          label: "\(manager) install \(packages.joined(separator: " "))"))
        return jobs
    }

    static func defaultInstallUnit() throws {
        #if os(Linux)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let unitDir = AgentServiceSupport.userUnitDirectory(home: home)
        let first = AssistantProfile.isDefault
        let unitPath = unitDir + "/" + (first ? AgentServiceSupport.userUnitName : AgentServiceSupport.templateUnitName)
        try FileManager.default.createDirectory(atPath: unitDir, withIntermediateDirectories: true)
        let binary = AgentServiceSupport.adaExecutablePath()
        let text = first ? AgentServiceSupport.userUnitText(adaPath: binary, home: home)
            : AgentServiceSupport.templateUnitText(adaPath: binary, home: home)
        try PrivateStorage.writeAtomically(Data(text.utf8), to: URL(fileURLWithPath: unitPath), mode: 0o644)
        let reload = AgentServiceSupport.run("systemctl", ["--user", "daemon-reload"])
        guard reload.status == 0 else { throw NSError(domain: "briglia.quicksetup", code: 20, userInfo: [NSLocalizedDescriptionKey: "systemctl --user daemon-reload failed: \(reload.output)"]) }
        #endif
    }

    static func defaultEnableService(_ runner: SetupJobRunner) async -> String? {
        #if os(Linux)
        guard let systemctl = PlatformBinary.find("systemctl") else { return "systemctl not found" }
        let enable = await runner.run(.init(row: "service", command: [systemctl, "--user", "enable", "--now", AgentServiceSupport.ownUnitName],
                                            mode: .detached, timeout: 120, label: "systemctl --user enable --now briglia"))
        guard enable.ok else { return "enable --now failed: \(enable.failureReason ?? "?")" }
        if !AgentServiceSupport.lingerEnabled() {
            if let loginctl = PlatformBinary.find("loginctl") {
                _ = await runner.run(.init(row: "service", command: [loginctl, "enable-linger", NSUserName()], mode: .detached, timeout: 60, label: "loginctl enable-linger"))
            }
            if !AgentServiceSupport.lingerEnabled(), let sudo = PlatformBinary.find("sudo"), let loginctl = PlatformBinary.find("loginctl") {
                let r = await runner.run(.init(row: "service", command: [sudo, loginctl, "enable-linger", NSUserName()], mode: .terminalHandoff, timeout: 300, label: "sudo loginctl enable-linger"))
                if !r.ok { return "linger could not be enabled (sudo declined?): run `sudo loginctl enable-linger \(NSUserName())`" }
            }
        }
        return nil
        #else
        return "no service on macOS"
        #endif
    }
}

