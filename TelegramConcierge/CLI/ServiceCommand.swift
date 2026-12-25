import ArgumentParser
import Foundation

// MARK: - `briglia service` — always-on Briglia as a systemd user service (Linux)
//
// Replaces the hand-written unit files from the Raspberry Pi and Pixel 3a
// (Ubuntu Touch) setups: `briglia service install` writes the user unit, enables
// linger so it survives logout/boot, starts it, and — on Ubuntu Touch — also
// offers the kernel-wakelock system unit that keeps the phone from suspending
// when the screen turns off (repowerd's session inhibitor fails there with
// NoSessionForPID, observed on the Pixel 3a install of 2026-08-14).
//
// The text/detection helpers are platform-independent and pure so the
// selftest exercises them on macOS too; everything that talks to systemd is
// Linux-only.

enum AgentServiceSupport {
    static let userUnitName = "briglia.service"
    static let wakelockUnitName = "briglia-keepawake.service"
    static let wakelockName = "briglia-keepawake"
    static let wakelockUnitPath = "/etc/systemd/system/briglia-keepawake.service"

    static func userUnitDirectory(home: String) -> String {
        home + "/.config/systemd/user"
    }

    /// The systemd user unit running `briglia daemon`. Mirrors the field set
    /// proven on the Pixel 3a / Raspberry Pi manual installs: restart on
    /// crash, SIGINT for Briglia's own graceful shutdown path, and a PATH that
    /// resolves the ada binary's own directory first (self-upgrade swaps the
    /// binary in place there).
    static func userUnitText(adaPath: String, home: String) -> String {
        let binDir = (adaPath as NSString).deletingLastPathComponent
        return """
        [Unit]
        Description=Briglia CLI Telegram daemon

        [Service]
        Type=simple
        ExecStart="\(adaPath)" daemon
        WorkingDirectory=\(home)
        Environment="HOME=\(home)"
        Environment="PATH=\(binDir):/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        Restart=always
        RestartSec=5
        KillSignal=SIGINT
        TimeoutStopSec=30

        [Install]
        WantedBy=default.target

        """
    }

    /// The line 0.2.62–0.2.73 wrote into a unit installed with
    /// `BRIGLIA_EXPERIMENTAL_PHONE=1` (plan §13, §27 row 21). Never written
    /// since the switch became a setting (PHONE_MENU_DEFAULT_ON_PLAN §3.7):
    /// in a unit it forces the app on whatever the setting says.
    static let legacyPhoneUnitLine = "Environment=\"\(PhoneExperiment.key)=1\""

    /// The installed units that still carry `legacyPhoneUnitLine` (doctor).
    static func unitsForcingPhone(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
        [userUnitDirectory(home: home) + "/" + userUnitName, templateUnitPath(home: home)].filter { path in
            (try? String(contentsOfFile: path, encoding: .utf8))?.contains(legacyPhoneUnitLine) == true
        }
    }

    /// The systemctl steps after a unit was written (or found unchanged) and
    /// `daemon-reload` ran (PHONE_MENU_DEFAULT_ON_PLAN §3.7). `enable --now`
    /// does not restart a unit that is already active, so a changed unit
    /// never reached a running daemon: a changed, active unit is restarted.
    static func installSteps(oldText: String?, newText: String, wasActive: Bool, unit: String) -> [[String]] {
        if let oldText, oldText != newText, wasActive {
            return [["--user", "enable", unit], ["--user", "restart", unit]]
        }
        return [["--user", "enable", "--now", unit]]
    }

    typealias Runner = (_ executable: String, _ args: [String]) -> (status: Int32, output: String)

    /// Writes `text` to `unitPath` when it differs, reloads systemd and runs
    /// `installSteps` (PHONE_MENU_DEFAULT_ON_PLAN §3.7). Every step's status
    /// is checked; the first failure stops with its output. A failure after
    /// the new text was written prints the exact command that applies it: a
    /// second install then finds the text unchanged and does not restart.
    /// Returns whether every step succeeded, and whether the unit changed.
    static func applyUnit(unitPath: String, text: String, unit: String, runner: Runner) -> (ok: Bool, changed: Bool) {
        let oldText = try? String(contentsOfFile: unitPath, encoding: .utf8)
        let wasActive = runner("systemctl", ["--user", "is-active", unit]).output == "active"
        let changed = oldText != text
        if changed {
            do {
                try FileManager.default.createDirectory(
                    atPath: (unitPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try text.write(toFile: unitPath, atomically: true, encoding: .utf8)
                print("  ✔ wrote \(unitPath)")
            } catch {
                print("  ✖ could not write \(unitPath): \(error.localizedDescription)")
                return (false, false)
            }
        } else {
            print("  ✔ \(unitPath) is up to date")
        }
        let reload = runner("systemctl", ["--user", "daemon-reload"])
        guard reload.status == 0 else {
            print("  ✖ systemctl --user daemon-reload failed: \(reload.output)")
            print("    (no systemd user session? On a headless box, log in once or reboot.)")
            if changed, wasActive { print("    Then apply the new unit with: systemctl --user daemon-reload && systemctl --user restart \(unit)") }
            return (false, changed)
        }
        let steps = installSteps(oldText: oldText, newText: text, wasActive: wasActive, unit: unit)
        for step in steps {
            let result = runner("systemctl", step)
            guard result.status == 0 else {
                print("  ✖ systemctl \(step.joined(separator: " ")) failed: \(result.output)")
                if changed, wasActive { print("    The unit was updated but the running service still uses the old one. Apply it with: systemctl --user restart \(unit)") }
                return (false, changed)
            }
        }
        print(steps.count == 2 ? "  ✔ \(unit) restarted with the new unit" : "  ✔ \(unit) enabled and started")
        return (true, changed)
    }

    // MARK: Extra assistants (MULTI_ASSISTANT_PLAN §4.2)

    /// One systemd template for every extra assistant; the instance name is
    /// the profile id. Default keeps `briglia.service` exactly.
    static let templateUnitName = "briglia@.service"
    static func extraUnitName(_ profile: String) -> String { "briglia@\(profile).service" }
    /// The service of the assistant this process belongs to. `userUnitName`
    /// is only the first assistant's: whatever starts, stops or checks "this
    /// Briglia" uses this one.
    static var ownUnitName: String {
        AssistantProfile.isDefault ? userUnitName : extraUnitName(AssistantProfile.selectedName)
    }

    /// The template passes `--profile %i` in argv (never only in the
    /// environment: an older binary then fails to parse instead of acting on
    /// default's data, §13). The unit keeps the old experimental switch, so
    /// that going back to an older release still starts this assistant.
    static func templateUnitText(adaPath: String, home: String) -> String {
        let binDir = (adaPath as NSString).deletingLastPathComponent
        return """
        [Unit]
        Description=Briglia CLI assistant %i

        [Service]
        Type=simple
        ExecStart="\(adaPath)" --profile %i daemon
        WorkingDirectory=\(home)
        Environment="HOME=\(home)"
        Environment="PATH=\(binDir):/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        Environment="\(AssistantProfile.experimentalKey)=1"
        Restart=always
        RestartSec=5
        KillSignal=SIGINT
        TimeoutStopSec=30

        [Install]
        WantedBy=default.target

        """
    }

    static func templateUnitPath(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        userUnitDirectory(home: home) + "/" + templateUnitName
    }

    // MARK: A service of its own for another assistant

    /// Who runs another assistant just now.
    enum RunBy: Equatable { case nobody, itsService, firstAssistant, terminal, notKnown }

    static func runBy(_ profile: String, paths: AssistantRegistry.Paths = .live, runner: Runner) -> RunBy {
        guard let record = ExtrasRunner.registry(paths)?.record(profile),
              let users = try? ExtrasRunner.assistants(base: paths.root, components: ["members", profile, record.generation]),
              let dir = try? ExtrasRunner.directory(paths) else { return .notKnown }
        do {
            // Also one that the first assistant is just starting.
            if let worker = try ExtrasRunner.workers(in: dir)?[profile]?.worker, !worker.gone { return .firstAssistant }
        } catch { return .notKnown }
        if users.isEmpty { return .nobody }
        // "Active" would also be a service that waits for the one in a terminal.
        let shown = runner("systemctl", ["--user", "show", "-p", "MainPID", "--value", extraUnitName(profile)])
        guard shown.status == 0, let pid = Int32(shown.output) else { return .notKnown }
        return users.contains { $0.sidecar?.pid == pid } ? .itsService : .terminal
    }

    /// A service for an assistant that runs already would only start, find it
    /// in use and end, again and again. Nil: nothing speaks against it.
    /// `done`: everything is as the person wants it.
    static func obstacle(_ by: RunBy, name: String, firstHasService: Bool, language: String) -> (text: String, done: Bool)? {
        func say(_ en: String, _ it: String) -> String { language == "it" ? it : en }
        switch by {
        case .nobody, .itsService: return nil
        case .firstAssistant:
            let hint = firstHasService ? "" : say(" To start both with the computer, run `briglia service install`.",
                                                  " Per avviarli entrambi con il computer esegui `briglia service install`.")
            return (say("\(name) is already on, and the first assistant looks after it. Nothing was changed.",
                        "\(name) è già acceso e se ne occupa il primo assistente. Non è stato cambiato nulla.") + hint, true)
        case .terminal:
            return (say("\(name) is open in a terminal. Nothing was changed. Close it there, then try again.",
                        "\(name) è aperto in un terminale. Non è stato cambiato nulla. Chiudilo lì, poi riprova."), false)
        case .notKnown:
            return (say("Couldn’t check whether \(name) is running. Nothing was changed. Try again in a moment.",
                        "Impossibile verificare se \(name) è acceso. Non è stato cambiato nulla. Riprova tra un momento."), false)
        }
    }

    /// `kept`: nothing had to be done. `failed` without a text: the
    /// installation has already said why.
    enum OwnService: Equatable { case installed, kept(String), failed(String?) }

    static func giveOwnService(obstacle: (text: String, done: Bool)?, install: () -> Bool, turnOn: () throws -> Void) -> OwnService {
        if let obstacle { return obstacle.done ? .kept(obstacle.text) : .failed(obstacle.text) }
        guard install() else { return .failed(nil) }
        do { try turnOn() } catch { return .failed("\(error)") }
        return .installed
    }

    /// The service runs it, so it is on. Phones can't use one that is off.
    static func saveOn(_ profile: String, language: String, paths: AssistantRegistry.Paths = .live) throws {
        do {
            guard try AssistantRegistry.read(paths)?.record(profile)?.autostart != true else { return }
            try AssistantControl.setAutostart(profile, true, language: language, registryPaths: paths)
        } catch {
            throw AssistantControl.ControlError(language == "it"
                ? "Il servizio è avviato, ma non è stato possibile salvare che l’assistente è acceso (\(error)). Accendilo in `briglia menu`."
                : "The service is running, but it couldn’t be saved that the assistant is on (\(error)). Turn it on in `briglia menu`.")
        }
    }

    #if os(Linux)
    /// Of the assistant this process belongs to, not the first one.
    static func ownServiceObstacle(_ language: String) -> (text: String, done: Bool)? {
        obstacle(runBy(AssistantProfile.selectedName, runner: run), name: AssistantName.current(),
                 firstHasService: run("systemctl", ["--user", "is-enabled", userUnitName]).output == "enabled", language: language)
    }

    static func installOwnService(_ language: String) -> OwnService {
        let profile = AssistantProfile.selectedName
        return giveOwnService(obstacle: ownServiceObstacle(language), install: { installExtraService(profile) },
                              turnOn: { try saveOn(profile, language: language) })
    }

    static var ownUnitInstalled: Bool {
        guard AssistantProfile.isDefault else { return ExtrasBoot.serviceOwns(AssistantProfile.selectedName) }
        return FileManager.default.fileExists(
            atPath: userUnitDirectory(home: FileManager.default.homeDirectoryForCurrentUser.path) + "/" + userUnitName)
    }

    /// Install (or refresh) the template and enable `briglia@<profile>`.
    static func installExtraService(_ profile: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard PlatformBinary.find("systemctl") != nil else {
            print("  ✖ systemctl not found — this system doesn't run systemd.")
            return false
        }
        guard installExtraUnit(profile, adaPath: adaExecutablePath(), home: home, others: AssistantProfile.listExtras().filter { $0 != profile }, runner: run) else {
            return false
        }
        return true
    }

    /// Without linger the user's services end with the login.
    static func lingerNote(_ language: String) -> String? {
        if lingerEnabled() { return nil }
        let command = "sudo loginctl enable-linger \(NSUserName())"
        return language == "it" ? "Si spegne quando esci da questo computer. Per lasciarlo acceso esegui una volta: \(command)"
            : "It turns off when you log out of this computer. To keep it on, run this once: \(command)"
    }

    #endif

    /// The unit part of `installUserService`, with its runner injected
    /// (selftests): writes the unit when it changed and restarts an active
    /// service that runs the old one (PHONE_MENU_DEFAULT_ON_PLAN §3.7).
    static func installUserUnit(adaPath: String, home: String, runner: Runner,
                                environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if PhoneAppSwitch.forced(environment) != nil {
            print("  ℹ The phone app is a setting now (on by default; briglia menu → Phone app, or briglia phone on|off): \(PhoneExperiment.key) is no longer written into the service.")
        }
        return applyUnit(unitPath: userUnitDirectory(home: home) + "/" + userUnitName,
                         text: userUnitText(adaPath: adaPath, home: home), unit: userUnitName, runner: runner).ok
    }

    /// The template part of `installExtraService`, with its runner injected
    /// (selftests). When the shared template changed, the other active
    /// instances keep their old environment until systemd restarts them: a
    /// later install for them finds the text unchanged, and `/restart`
    /// re-executes in place. Their exact restart commands are printed.
    static func installExtraUnit(_ profile: String, adaPath: String, home: String, others: [String], runner: Runner) -> Bool {
        let result = applyUnit(unitPath: templateUnitPath(home: home), text: templateUnitText(adaPath: adaPath, home: home),
                               unit: extraUnitName(profile), runner: runner)
        // (Round-1 note) The guidance follows a written template whether or not
        // this assistant's own steps then succeeded: a retry finds the text
        // unchanged and would not print it again.
        if result.changed {
            let active = others.filter { runner("systemctl", ["--user", "is-active", extraUnitName($0)]).output == "active" }
            if !active.isEmpty {
                print("  ⚠ The shared unit template changed. These assistants keep the old one until they are restarted:")
                for other in active { print("    systemctl --user restart \(extraUnitName(other))") }
            }
        }
        return result.ok
    }

    #if os(Linux)
    /// Disable `briglia@<profile>`; the template (machine-wide) is removed
    /// only when no other extra's unit is still enabled.
    static func uninstallExtraService(_ profile: String, others: [String]) {
        _ = run("systemctl", ["--user", "disable", "--now", extraUnitName(profile)])
        let stillUsed = others.contains { run("systemctl", ["--user", "is-enabled", extraUnitName($0)]).output == "enabled" }
        if !stillUsed { try? FileManager.default.removeItem(atPath: templateUnitPath()) }
        _ = run("systemctl", ["--user", "daemon-reload"])
    }
    #endif

    /// `profiles remove`: disable the extra's unit when one exists (Linux);
    /// nothing on macOS (the supervisor reads the registry).
    static func disableExtraUnitIfPresent(_ profile: String) {
        #if os(Linux)
        guard FileManager.default.fileExists(atPath: templateUnitPath()) else { return }
        let others = AssistantProfile.listExtras().filter { $0 != profile }
        uninstallExtraService(profile, others: others)
        #endif
    }

    /// The Ubuntu Touch keep-awake unit: holds a kernel wakelock so the
    /// phone never fully suspends while Briglia should stay reachable. Gated on
    /// the Android wakelock sysfs interface actually existing.
    static func wakelockUnitText() -> String {
        """
        [Unit]
        Description=Keep the phone awake for Briglia CLI
        After=local-fs.target
        ConditionPathExists=/sys/power/wake_lock
        ConditionPathExists=/sys/power/wake_unlock

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=/bin/sh -c 'printf "%s\\n" \(wakelockName) > /sys/power/wake_lock'
        ExecStop=/bin/sh -c 'printf "%s\\n" \(wakelockName) > /sys/power/wake_unlock'

        [Install]
        WantedBy=multi-user.target

        """
    }

    /// Ubuntu Touch detection. os-release reports plain "Ubuntu 24.04", so
    /// probe UT-specific filesystem markers instead: the system-image OTA
    /// machinery, the Lomiri session, or the Halium /android tree combined
    /// with UT's fixed `phablet` user. Parameterized for tests.
    static func isUbuntuTouch(rootPrefix: String = "", userName: String = NSUserName()) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootPrefix + "/etc/system-image") { return true }
        if fm.fileExists(atPath: rootPrefix + "/usr/bin/system-image-cli") { return true }
        if fm.fileExists(atPath: rootPrefix + "/etc/ubuntu-touch-session.d") { return true }
        if fm.fileExists(atPath: rootPrefix + "/usr/bin/lomiri-session") { return true }
        if userName == "phablet" && fm.fileExists(atPath: rootPrefix + "/android") { return true }
        return false
    }

    /// Whether the kernel exposes the Android wakelock interface the
    /// keep-awake unit writes to.
    static func wakeLockSupported(rootPrefix: String = "") -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: rootPrefix + "/sys/power/wake_lock")
            && fm.fileExists(atPath: rootPrefix + "/sys/power/wake_unlock")
    }

    #if os(Linux)
    /// Resolve the real installed ada executable (argv[0] may be a bare
    /// PATH-resolved name; /proc/self/exe via Bundle.main is authoritative).
    static func adaExecutablePath() -> String {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().path
    }

    /// Run a non-interactive command, capturing merged output. Never
    /// prompts; systemctl/loginctl/journalctl calls all return promptly
    /// (journalctl only with --no-pager) and produce small output, so a
    /// plain read-then-wait is safe here.
    @discardableResult
    static func run(_ executable: String, _ args: [String])
        -> (status: Int32, output: String) {
        guard let path = PlatformBinary.find(executable) else { return (127, "\(executable): not found") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch {
            return (127, "\(executable): \(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let out = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, out)
    }

    /// Run `sudo <args…>` interactively — the terminal is lent to the child
    /// so the password/PIN prompt works (TerminalHandoff; a plain spawn
    /// leaves sudo in a background process group and SIGTTIN-freezes it).
    static func runInteractiveSudo(_ args: [String]) -> Bool {
        guard let sudo = PlatformBinary.find("sudo") else {
            print("  ✖ sudo not found")
            return false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sudo)
        process.arguments = args
        do { try TerminalHandoff.runLendingForeground(process) } catch {
            print("  ✖ failed to launch sudo: \(error.localizedDescription)")
            return false
        }
        return process.terminationStatus == 0
    }

    static func systemdUserSessionAvailable() -> Bool {
        // Its words when there is none differ between versions of systemd.
        run("systemctl", ["--user", "show-environment"]).status == 0
    }

    static func lingerEnabled() -> Bool {
        run("loginctl", ["show-user", NSUserName(), "-p", "Linger"])
            .output.contains("Linger=yes")
    }

    /// Install (or refresh) the user unit and start it. Returns true when
    /// the service ends up enabled; prints its own progress.
    ///
    /// `interactiveSudoFallback: false` (the setup-api path) skips the
    /// terminal-lending sudo fallback for linger — a GUI caller has no
    /// terminal to lend, so it gets the exact command to run under its own
    /// sudo instead (setup-api reports it as `linger_command`).
    static func installUserService(interactiveSudoFallback: Bool = true) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard PlatformBinary.find("systemctl") != nil else {
            print("  ✖ systemctl not found — this system doesn't run systemd.")
            return false
        }
        guard installUserUnit(adaPath: adaExecutablePath(), home: home, runner: run) else { return false }

        // Linger: without it, the user's systemd session — and Briglia with it —
        // only exists while logged in, and nothing starts at boot.
        if lingerEnabled() {
            print("  ✔ linger already enabled (starts at boot, survives logout)")
        } else {
            _ = run("loginctl", ["enable-linger", NSUserName()])
            if lingerEnabled() {
                print("  ✔ linger enabled (starts at boot, survives logout)")
            } else if interactiveSudoFallback {
                print("  linger needs root on this system — asking sudo…")
                if runInteractiveSudo(["loginctl", "enable-linger", NSUserName()]), lingerEnabled() {
                    print("  ✔ linger enabled (starts at boot, survives logout)")
                } else {
                    print("  ⚠ could not enable linger — Briglia will stop at logout/reboot.")
                    print("    Enable it manually: sudo loginctl enable-linger \(NSUserName())")
                }
            } else {
                print("  ⚠ linger needs root — run: sudo loginctl enable-linger \(NSUserName())")
            }
        }

        // Give the daemon a moment, then report what actually happened —
        // Restart=always would otherwise hide a crash-loop behind "active".
        Thread.sleep(forTimeInterval: 2.0)
        let active = run("systemctl", ["--user", "is-active", userUnitName]).output
        if active == "active" {
            print("  ✔ briglia daemon is running")
        } else {
            print("  ⚠ service state: \(active) — inspect with:")
            print("    journalctl --user -u \(userUnitName) -n 50 --no-pager")
            print("    (an `briglia` chat session in another terminal blocks the daemon: same instance lock)")
        }
        return true
    }

    /// Ubuntu Touch only: install the keep-awake system unit. Interactive
    /// (sudo PIN, read-write remount of the normally read-only root fs).
    static func installWakelockService() -> Bool {
        // The sysfs nodes are root-owned on some Halium kernels; re-check
        // through sudo before declaring the interface absent.
        if !wakeLockSupported() {
            let visible = runInteractiveSudo(["test", "-e", "/sys/power/wake_lock"])
                && runInteractiveSudo(["test", "-e", "/sys/power/wake_unlock"])
            guard visible else {
                print("  ✖ this kernel has no /sys/power/wake_lock interface — keep-awake unit not applicable.")
                return false
            }
        }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("briglia-keepawake-\(UUID().uuidString).service")
        do {
            try wakelockUnitText().write(to: temp, atomically: true, encoding: .utf8)
        } catch {
            print("  ✖ could not stage unit file: \(error.localizedDescription)")
            return false
        }
        defer { try? FileManager.default.removeItem(at: temp) }

        print("  Remounting / read-write (Ubuntu Touch keeps it read-only; an OTA may later remove this unit)…")
        guard runInteractiveSudo(["mount", "-o", "remount,rw", "/"]) else {
            print("  ✖ remount failed — keep-awake unit not installed.")
            return false
        }
        var ok = runInteractiveSudo(["cp", temp.path, wakelockUnitPath])
            && runInteractiveSudo(["chmod", "644", wakelockUnitPath])
            && runInteractiveSudo(["systemctl", "daemon-reload"])
            && runInteractiveSudo(["systemctl", "enable", "--now", wakelockUnitName])
        if ok {
            print("  ✔ keep-awake unit installed and active (kernel wakelock '\(wakelockName)')")
        } else {
            print("  ✖ keep-awake unit installation failed — the phone will suspend on screen-off.")
        }
        if !runInteractiveSudo(["mount", "-o", "remount,ro", "/"]) {
            print("  ⚠ could not remount / read-only (busy) — a reboot restores it automatically.")
        }
        return ok
    }

    static func wakelockUnitInstalled() -> Bool {
        FileManager.default.fileExists(atPath: wakelockUnitPath)
    }

    /// Shared Ubuntu Touch keep-awake offer (used by `briglia service install`
    /// and the setup wizard's service step). No-op off Ubuntu Touch.
    static func offerUbuntuTouchKeepAwake() {
        guard isUbuntuTouch(), !wakelockUnitInstalled() else { return }
        print("""

        Ubuntu Touch detected. The phone suspends completely when the
        screen turns off, which stops Briglia — a kernel wakelock keeps it
        reachable (higher idle battery use; check drain the first day).
        """)
        if WizardIO.askYesNo("Install the keep-awake unit now (asks for the phone's PIN)?",
                             default: true) {
            _ = installWakelockService()
        } else {
            print("  Skipped — Briglia will stop whenever the screen turns off.")
            print("  Install later with: briglia service install")
        }
    }
    #endif
}

// MARK: - Subcommands

struct AdaService: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "service",
        abstract: "Run Briglia as an always-on background service (Linux/systemd).",
        subcommands: [ServiceInstall.self, ServiceStatus.self, ServiceUninstall.self],
        defaultSubcommand: ServiceStatus.self
    )
}

private func serviceUnsupportedOnThisPlatform() -> Never {
    print("""
    `briglia service` manages a systemd service — Linux only (Raspberry Pi,
    servers, Ubuntu Touch phones). On macOS run `briglia daemon` in a terminal,
    or ask Briglia to set up a LaunchAgent for you.
    """)
    Foundation.exit(1)
}

struct ServiceInstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install + start the systemd user service (and keep-awake on Ubuntu Touch)."
    )

    @Flag(name: .long, help: "Skip the Ubuntu Touch keep-awake unit even if applicable.")
    var noKeepawake = false

    func run() async throws {
        AdaCLI.prepareIO()
        try IdentityMigration.gateMutatingEntry()
        #if os(Linux)
        if AssistantProfile.isExtra {
            let language = MenuEnvironment.defaultLanguage()
            switch AgentServiceSupport.installOwnService(language) {
            case .installed: break
            case .kept(let why):
                print(why)
                return
            case .failed(let why):
                if let why { print("✖ " + why) }
                throw ExitCode(1)
            }
            if let note = AgentServiceSupport.lingerNote(language) { print("  ⚠ " + note) }
            print("\nDone. Logs: journalctl --user -u \(AgentServiceSupport.extraUnitName(AssistantProfile.selectedName)) -f")
            return
        }
        guard TelegramConfig.reachable() else {
            print(MenuEnvironment.defaultLanguage() == "it"
                ? "✖ Nulla è ancora collegato a Briglia: in background nessuno potrebbe scrivergli.\n  Prima collega Telegram (`briglia setup`) o il telefono (`briglia menu`)."
                : "✖ Nothing is connected to Briglia yet: in the background nobody could write to it.\n  Connect Telegram (`briglia setup`) or a phone (`briglia menu`) first.")
            throw ExitCode(1)
        }
        print("Installing the Briglia background service…")
        guard AgentServiceSupport.installUserService() else { throw ExitCode(1) }

        if !noKeepawake {
            AgentServiceSupport.offerUbuntuTouchKeepAwake()
        }
        print("""

        Done. Useful commands:
          briglia service status
          journalctl --user -u briglia.service -f
        """)
        #else
        serviceUnsupportedOnThisPlatform()
        #endif
    }
}

struct ServiceStatus: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show whether the Briglia service (and keep-awake unit) is installed and running."
    )

    func run() async throws {
        AdaCLI.prepareIO()
        #if os(Linux)
        if AssistantProfile.isExtra {
            let unit = AgentServiceSupport.extraUnitName(AssistantProfile.selectedName)
            let enabled = AgentServiceSupport.run("systemctl", ["--user", "is-enabled", unit]).output
            let active = AgentServiceSupport.run("systemctl", ["--user", "is-active", unit]).output
            print("Service \(unit): enabled \(enabled), active \(active)")
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let unitPath = AgentServiceSupport.userUnitDirectory(home: home)
            + "/" + AgentServiceSupport.userUnitName
        guard FileManager.default.fileExists(atPath: unitPath) else {
            print("Briglia service: not installed (set it up with `briglia service install`)")
            return
        }
        print("Briglia service: installed (\(unitPath))")
        guard AgentServiceSupport.systemdUserSessionAvailable() else {
            print("  ⚠ no systemd user session reachable from here — try from a normal login shell.")
            return
        }
        let enabled = AgentServiceSupport.run(
            "systemctl", ["--user", "is-enabled", AgentServiceSupport.userUnitName]).output
        let active = AgentServiceSupport.run(
            "systemctl", ["--user", "is-active", AgentServiceSupport.userUnitName]).output
        print("  \(enabled == "enabled" ? "✔" : "⚠") enabled: \(enabled)")
        print("  \(active == "active" ? "✔" : "⚠") active: \(active)")
        print("  \(AgentServiceSupport.lingerEnabled() ? "✔" : "⚠") linger: \(AgentServiceSupport.lingerEnabled() ? "yes (starts at boot)" : "no — enable with: loginctl enable-linger \(NSUserName())")")

        if AgentServiceSupport.isUbuntuTouch() {
            if AgentServiceSupport.wakelockUnitInstalled() {
                let wlActive = AgentServiceSupport.run(
                    "systemctl", ["is-active", AgentServiceSupport.wakelockUnitName]).output
                print("  \(wlActive == "active" ? "✔" : "⚠") keep-awake unit: \(wlActive)")
                if wlActive != "active" {
                    print("    → sudo systemctl restart \(AgentServiceSupport.wakelockUnitName)")
                    print("    (gone after an OTA update? Reinstall with: briglia service install)")
                }
            } else {
                print("  ⚠ keep-awake unit: not installed — the phone suspends on screen-off.")
                print("    → briglia service install")
            }
        }
        if active != "active" {
            print("  Recent log:")
            let log = AgentServiceSupport.run(
                "journalctl", ["--user", "-u", AgentServiceSupport.userUnitName,
                               "-n", "5", "--no-pager"]).output
            for line in log.split(separator: "\n") { print("    \(line)") }
        }
        #else
        serviceUnsupportedOnThisPlatform()
        #endif
    }
}

struct ServiceUninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Stop and remove the Briglia service (keeps Briglia itself and its data)."
    )

    func run() async throws {
        AdaCLI.prepareIO()
        #if os(Linux)
        if AssistantProfile.isExtra {
            let me = AssistantProfile.selectedName
            AgentServiceSupport.uninstallExtraService(me, others: AssistantProfile.listExtras().filter { $0 != me })
            print("✔ \(AgentServiceSupport.extraUnitName(me)) removed")
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let unitPath = AgentServiceSupport.userUnitDirectory(home: home)
            + "/" + AgentServiceSupport.userUnitName
        if FileManager.default.fileExists(atPath: unitPath) {
            _ = AgentServiceSupport.run(
                "systemctl", ["--user", "disable", "--now", AgentServiceSupport.userUnitName])
            try? FileManager.default.removeItem(atPath: unitPath)
            _ = AgentServiceSupport.run("systemctl", ["--user", "daemon-reload"])
            print("✔ Briglia service removed (linger left as-is; disable with: loginctl disable-linger \(NSUserName()))")
        } else {
            print("Briglia service: not installed — nothing to remove.")
        }
        if AgentServiceSupport.wakelockUnitInstalled(),
           WizardIO.askYesNo("Also remove the keep-awake unit (asks for sudo, remounts / briefly)?",
                             default: true) {
            let ok = AgentServiceSupport.runInteractiveSudo(["mount", "-o", "remount,rw", "/"])
                && AgentServiceSupport.runInteractiveSudo(
                    ["systemctl", "disable", "--now", AgentServiceSupport.wakelockUnitName])
                && AgentServiceSupport.runInteractiveSudo(["rm", "-f", AgentServiceSupport.wakelockUnitPath])
                && AgentServiceSupport.runInteractiveSudo(["systemctl", "daemon-reload"])
            if !AgentServiceSupport.runInteractiveSudo(["mount", "-o", "remount,ro", "/"]) {
                print("⚠ could not remount / read-only (busy) — a reboot restores it.")
            }
            print(ok ? "✔ keep-awake unit removed" : "✖ keep-awake removal failed — see messages above.")
        }
        #else
        serviceUnsupportedOnThisPlatform()
        #endif
    }
}

// MARK: - Hidden selftest (pure parts — runs on macOS and Linux)

struct ServiceSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__service-selftest",
        abstract: "Internal: verify service unit generation and Ubuntu Touch detection.",
        shouldDisplay: false
    )

    func run() async throws {
        var failures = 0
        func check(_ label: String, _ ok: Bool) {
            print("\(ok ? "✔" : "✖") \(label)")
            if !ok { failures += 1 }
        }

        // 1. User unit text.
        let unit = AgentServiceSupport.userUnitText(
            adaPath: "/home/phablet/.local/bin/ada", home: "/home/phablet")
        check("user unit: ExecStart quotes the binary and runs daemon",
              unit.contains("ExecStart=\"/home/phablet/.local/bin/ada\" daemon"))
        check("user unit: restart/killing semantics",
              unit.contains("Restart=always") && unit.contains("RestartSec=5")
              && unit.contains("KillSignal=SIGINT") && unit.contains("TimeoutStopSec=30"))
        check("user unit: PATH resolves the ada bin dir first",
              unit.contains("Environment=\"PATH=/home/phablet/.local/bin:"))
        check("user unit: HOME + WorkingDirectory set",
              unit.contains("Environment=\"HOME=/home/phablet\"")
              && unit.contains("WorkingDirectory=/home/phablet"))
        check("user unit: installs into default.target",
              unit.contains("WantedBy=default.target"))
        let spaced = AgentServiceSupport.userUnitText(
            adaPath: "/opt/my tools/ada", home: "/home/u")
        check("user unit: path with spaces stays quoted",
              spaced.contains("ExecStart=\"/opt/my tools/ada\" daemon"))

        check("user unit: never carries the phone switch (a setting now)",
              !unit.contains(PhoneExperiment.key))

        // 1b. Install steps (PHONE_MENU_DEFAULT_ON_PLAN §3.7): a changed,
        // active unit is restarted; otherwise enable --now as before.
        let u = AgentServiceSupport.userUnitName
        check("install steps: first install → enable --now",
              AgentServiceSupport.installSteps(oldText: nil, newText: "a", wasActive: false, unit: u) == [["--user", "enable", "--now", u]])
        check("install steps: unchanged and active → enable --now only (no restart)",
              AgentServiceSupport.installSteps(oldText: "a", newText: "a", wasActive: true, unit: u) == [["--user", "enable", "--now", u]])
        check("install steps: changed and active → enable, then restart",
              AgentServiceSupport.installSteps(oldText: "a", newText: "b", wasActive: true, unit: u) == [["--user", "enable", u], ["--user", "restart", u]])
        check("install steps: changed and inactive → enable --now",
              AgentServiceSupport.installSteps(oldText: "a", newText: "b", wasActive: false, unit: u) == [["--user", "enable", "--now", u]])
        try installerChecks(check)

        // 1c. Each assistant has its own service, and only the first one has
        // Start and Stop on its page.
        check("own service: the first assistant's is briglia.service, and its page has Start and Stop",
              AgentServiceSupport.ownUnitName == "briglia.service" && !MenuChild.ofAnother)
        AssistantProfile.select("work")
        let own = AgentServiceSupport.ownUnitName, ofAnother = MenuChild.ofAnother
        AssistantProfile.select(AssistantProfile.defaultName)
        check("own service: another assistant's is briglia@<id>.service", own == "briglia@work.service")
        check("own page: another assistant that shows its settings itself is not the first one", ofAnother)

        try ownServiceChecks(check)

        // 2. Wakelock unit text.
        let wl = AgentServiceSupport.wakelockUnitText()
        check("wakelock unit: gated on the sysfs interface",
              wl.contains("ConditionPathExists=/sys/power/wake_lock")
              && wl.contains("ConditionPathExists=/sys/power/wake_unlock"))
        check("wakelock unit: acquires on start, releases on stop",
              wl.contains("ExecStart=/bin/sh -c 'printf \"%s\\n\" briglia-keepawake > /sys/power/wake_lock'")
              && wl.contains("ExecStop=/bin/sh -c 'printf \"%s\\n\" briglia-keepawake > /sys/power/wake_unlock'"))
        check("wakelock unit: oneshot + RemainAfterExit + multi-user.target",
              wl.contains("Type=oneshot") && wl.contains("RemainAfterExit=yes")
              && wl.contains("WantedBy=multi-user.target"))

        // 3. Ubuntu Touch detection against fabricated roots.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-service-selftest-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/etc", withIntermediateDirectories: true)
        check("plain root is not Ubuntu Touch",
              !AgentServiceSupport.isUbuntuTouch(rootPrefix: root, userName: "alice"))
        try fm.createDirectory(atPath: root + "/etc/system-image", withIntermediateDirectories: true)
        check("system-image marker ⇒ Ubuntu Touch",
              AgentServiceSupport.isUbuntuTouch(rootPrefix: root, userName: "alice"))
        try fm.removeItem(atPath: root + "/etc/system-image")
        check("marker removed ⇒ not Ubuntu Touch again",
              !AgentServiceSupport.isUbuntuTouch(rootPrefix: root, userName: "alice"))
        try fm.createDirectory(atPath: root + "/android", withIntermediateDirectories: true)
        check("Halium /android alone (non-phablet user) is NOT enough",
              !AgentServiceSupport.isUbuntuTouch(rootPrefix: root, userName: "alice"))
        check("/android + phablet user ⇒ Ubuntu Touch",
              AgentServiceSupport.isUbuntuTouch(rootPrefix: root, userName: "phablet"))

        // 4. Wakelock interface probe.
        check("no sysfs nodes ⇒ wakelock unsupported",
              !AgentServiceSupport.wakeLockSupported(rootPrefix: root))
        try fm.createDirectory(atPath: root + "/sys/power", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/sys/power/wake_lock", contents: Data())
        check("wake_lock alone is not enough",
              !AgentServiceSupport.wakeLockSupported(rootPrefix: root))
        fm.createFile(atPath: root + "/sys/power/wake_unlock", contents: Data())
        check("both nodes ⇒ wakelock supported",
              AgentServiceSupport.wakeLockSupported(rootPrefix: root))

        print(failures == 0 ? "\nservice selftest: all checks passed"
                            : "\nservice selftest: \(failures) FAILED")
        if failures > 0 { throw ExitCode(1) }
    }
}

extension ServiceSelftest {
    /// The installers with a fake systemctl and a temporary unit directory
    /// (PHONE_MENU_DEFAULT_ON_PLAN §3.7, §4.3): which calls each case makes,
    /// a failing restart reported as a failure (and a retry that then finds
    /// the text unchanged), and the per-instance commands for the other
    /// active assistants when the shared template changed.
    func installerChecks(_ check: (String, Bool) -> Void) throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("briglia-service-installer-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: home) }
        final class Fake {
            var calls: [[String]] = []
            var active: Set<String> = []
            var failing: [String]? = nil
            func run(_ executable: String, _ args: [String]) -> (status: Int32, output: String) {
                calls.append(args)
                if args.count == 3, args[1] == "is-active" { return (active.contains(args[2]) ? 0 : 3, active.contains(args[2]) ? "active" : "inactive") }
                if let failing, args == failing { return (1, "Job failed") }
                return (0, "")
            }
            var actions: [[String]] { calls.filter { !($0.count == 3 && $0[1] == "is-active") } }
        }
        let unit = AgentServiceSupport.userUnitName
        let path = AgentServiceSupport.userUnitDirectory(home: home) + "/" + unit
        let binary = home + "/bin/briglia"

        let first = Fake()
        let ok1 = AgentServiceSupport.installUserUnit(adaPath: binary, home: home, runner: first.run, environment: [:])
        check("installer: first install writes the unit, reloads, enable --now",
              ok1 && fm.fileExists(atPath: path)
                && first.actions == [["--user", "daemon-reload"], ["--user", "enable", "--now", unit]])

        let same = Fake(); same.active = [unit]
        let ok2 = AgentServiceSupport.installUserUnit(adaPath: binary, home: home, runner: same.run, environment: [:])
        check("installer: unchanged unit of a running service → no restart",
              ok2 && same.actions == [["--user", "daemon-reload"], ["--user", "enable", "--now", unit]])

        // A unit left by 0.2.62–0.2.73 with the phone line, the service running.
        let legacy = AgentServiceSupport.userUnitText(adaPath: binary, home: home)
            .replacingOccurrences(of: "Restart=always", with: AgentServiceSupport.legacyPhoneUnitLine + "\nRestart=always")
        try legacy.write(toFile: path, atomically: true, encoding: .utf8)
        check("doctor: a unit with the old phone line is found (it forces the app on)",
              AgentServiceSupport.unitsForcingPhone(home: home) == [path])
        let changed = Fake(); changed.active = [unit]
        let ok3 = AgentServiceSupport.installUserUnit(adaPath: binary, home: home, runner: changed.run, environment: [PhoneExperiment.key: "1"])
        let rewritten = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        check("doctor: after the install no unit forces the app", AgentServiceSupport.unitsForcingPhone(home: home).isEmpty)
        check("installer: a changed unit of a running service (the old phone line) is rewritten without the line and the service restarted",
              ok3 && !rewritten.contains(PhoneExperiment.key)
                && changed.actions == [["--user", "daemon-reload"], ["--user", "enable", unit], ["--user", "restart", unit]])

        try legacy.write(toFile: path, atomically: true, encoding: .utf8)
        let failing = Fake(); failing.active = [unit]; failing.failing = ["--user", "restart", unit]
        let ok4 = AgentServiceSupport.installUserUnit(adaPath: binary, home: home, runner: failing.run, environment: [:])
        let retry = Fake(); retry.active = [unit]
        _ = AgentServiceSupport.installUserUnit(adaPath: binary, home: home, runner: retry.run, environment: [:])
        check("installer: a failing restart is a failure; a retry finds the text unchanged and does not restart (hence the printed recovery command)",
              !ok4 && retry.actions == [["--user", "daemon-reload"], ["--user", "enable", "--now", unit]])

        let extra = Fake(); extra.active = [AgentServiceSupport.extraUnitName("b"), AgentServiceSupport.extraUnitName("c")]
        let ok5 = AgentServiceSupport.installExtraUnit("a", adaPath: binary, home: home, others: ["b", "c", "d"], runner: extra.run)
        let template = (try? String(contentsOfFile: AgentServiceSupport.templateUnitPath(home: home), encoding: .utf8)) ?? ""
        check("installer: an extra's first template install → enable --now for it, the other active instances are only asked (never restarted)",
              ok5 && !template.contains(PhoneExperiment.key)
                && extra.actions == [["--user", "daemon-reload"], ["--user", "enable", "--now", AgentServiceSupport.extraUnitName("a")]]
                && !extra.calls.contains { $0.count >= 2 && $0[1] == "restart" })
    }
}

extension ServiceSelftest {
    /// `service install` and setup of another assistant, with a private list
    /// of assistants, a fake systemctl and nothing started.
    func ownServiceChecks(_ check: (String, Bool) -> Void) throws {
        typealias Support = AgentServiceSupport
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-own-service-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AssistantRegistry.Paths(root: root)
        try PrivateStorage.ensureDirectory(root)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        var work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        work.autostart = false
        try AssistantRegistry.write(.init(version: 1, records: [main, work]), paths)
        let folder = try ExtrasRunner.directory(paths)
        func by(service pid: String = "0") -> Support.RunBy {
            Support.runBy("work", paths: paths) { _, args in
                (0, args == ["--user", "show", "-p", "MainPID", "--value", "briglia@work.service"] ? pid : "")
            }
        }
        func on() -> Bool? { ExtrasRunner.registry(paths)?.record("work")?.autostart }
        var steps: [String] = []
        func install(_ by: Support.RunBy, firstHasService: Bool = false, language: String = "en", works: Bool = true) -> Support.OwnService {
            steps = []
            return Support.giveOwnService(
                obstacle: Support.obstacle(by, name: "Work", firstHasService: firstHasService, language: language),
                install: { steps.append("install"); return works },
                turnOn: { steps.append("on"); try Support.saveOn("work", language: language, paths: paths) })
        }

        let off = by()
        let broken = install(off, works: false)
        check("own service: a failed installation leaves the assistant off", off == .nobody && broken == .failed(nil) && steps == ["install"] && on() == false)
        let installed = install(off)
        check("own service: an assistant that is off gets its service, and is saved as on after that",
              installed == .installed && steps == ["install", "on"] && on() == true)

        // This process stands for the assistant that runs.
        let leases = try UpgradeFiles.folder(root.appendingPathComponent("members/work/\(work.generation)"), create: true)
        let id = UUID().uuidString
        let side = MemberLease.Sidecar(role: "assistant", coordinator: false, recovery: false, pid: getpid(),
                                       processStartTime: ProcessIdentity.selfStartTime, incarnation: "", releaseSequence: 0,
                                       sessionKind: "chat", profile: "work", executable: "")
        try leases.replace("\(id).json", with: JSONEncoder().encode(side))
        guard case .acquired(let lease) = leases.lockOutcome("\(id).lock", waitSeconds: 0, create: true) else {
            return check("own service: fixture", false)
        }
        defer { lease.release() }
        let terminal = by()
        let open = install(terminal)
        check("own service: an assistant that is open in a terminal gets none, and the text says to close it",
              terminal == .terminal && open == .failed("Work is open in a terminal. Nothing was changed. Close it there, then try again.") && steps.isEmpty)
        let again = by(service: String(getpid()))
        check("own service: one that its own service runs can be installed again", again == .itsService && install(again) == .installed)
        check("own service: without an answer from systemd it isn't called open in a terminal", by(service: "") == .notKnown)

        let ticket = ExtrasRunner.Ticket(scope: ExtrasRunner.ownScope(main.generation), runner: HostContext.newInstanceID(),
                                         mainGeneration: main.generation, profile: "work", generation: work.generation,
                                         id: HostContext.newInstanceID())
        let worker = ExtrasRunner.Worker(pid: getpid(), start: ProcessIdentity.selfStartTime, instance: HostContext.newInstanceID())
        try folder.replace(ExtrasRunner.ledger, with: JSONEncoder().encode(["work": ExtrasRunner.Slot(ticket: ticket, worker: worker)]))
        let first = by()
        let text = "Work is already on, and the first assistant looks after it. Nothing was changed."
        let testo = "Work è già acceso e se ne occupa il primo assistente. Non è stato cambiato nulla."
        let kept = install(first, firstHasService: true) == .kept(text) && steps.isEmpty
            && install(first, firstHasService: true, language: "it") == .kept(testo) && steps.isEmpty
        let hinted = install(first) == .kept(text + " To start both with the computer, run `briglia service install`.") && steps.isEmpty
            && install(first, language: "it") == .kept(testo + " Per avviarli entrambi con il computer esegui `briglia service install`.") && steps.isEmpty
        check("own service: an assistant that the first one runs gets none, and nothing is missing", first == .firstAssistant && kept)
        check("own service: only without a service of the first assistant the text names it", hinted)

        try folder.replace(ExtrasRunner.ledger, with: Data("{".utf8))
        let unread = by()
        let unclear = install(unread)
        check("own service: if it can't be checked whether the assistant runs, none is installed",
              unread == .notKnown && unclear == .failed("Couldn’t check whether Work is running. Nothing was changed. Try again in a moment.") && steps.isEmpty)
    }
}
