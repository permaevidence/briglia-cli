import ArgumentParser
import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Stages S5a and S5b of the phone channel (plan §14.1): the phone as a
/// channel inside the assistant, and routing. The production host (`PhoneLinkService`) runs over
/// real files in scratch directories and real relay connections on the
/// loopback interface; the phone is the simulator of stage S4. **No check
/// dials anything but 127.0.0.1, and no model but the scripted loopback
/// server is asked anything.**
///
/// Host groups (a small store in the place of the inbound core, so that
/// one loss or one failed save can be composed with a stop, a restart, a
/// recovery, an unpairing): `host-exchange`, `host-lazy`, `host-stop`,
/// `host-failures`, `host-uncertain`, `host-resume`, `host-crash`,
/// `host-retired`, `host-offer`, `host-effects`, `host-files`, `host-kept`.
/// Manager groups (the real `ConversationManager` and the S1 core, the
/// scripted model): `manager-inbound`, `manager-exchange`,
/// `manager-hostile`, `manager-stores`, `manager-gate`, `manager-switch`,
/// `manager-custody`.
/// Routing groups (stage S5b, the latest-channel rule): `host-reach`,
/// `manager-rule`, `manager-matrix`, `manager-replies`, `manager-latest`,
/// `manager-startup`, `manager-command`, `manager-triggers`,
/// `manager-twophones`, `manager-recovery`.
/// Stage S8 groups: `manager-settings` (`state_get`, the closed command
/// table, `stop`, `state_changed`), `manager-routes` (`route_set`).
/// Stage S9a groups: `manager-keys`, `manager-servers`, `manager-keyreplay`,
/// `manager-canary` (`key_add`, `key_replace`, `server_save`,
/// `server_check`; their checks go to a loopback fake provider).
/// Stage S9b groups: `manager-signin`, `manager-signin-login`,
/// `manager-remove`, `manager-siwcnotice`, `manager-signin-canary` (`siwc`,
/// `chatgpt_computer_login`, `remove`, the Sign in with ChatGPT notices;
/// OAuth answered in process, Telegram a recording transport).
/// Host picker groups: `manager-hosts`, `manager-hosts2` (the priced
/// OpenRouter host listing and a named host from the phone).
/// `off`: the switch forced off (`BRIGLIA_EXPERIMENTAL_PHONE=0`), with phone
/// files present.
/// `manager-phoneswitch`: the switch left to the setting (ON by default).
///
/// Re-executes itself in a private scratch home and preference domain,
/// once with `BRIGLIA_EXPERIMENTAL_PHONE=1` and once (group `off`) without.
struct PhoneChannelSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__phone-channel-selftest",
        abstract: "Internal: verify the phone channel inside the assistant (stage S5a).",
        shouldDisplay: false
    )

    static let hostGroups = [
        "host-exchange", "host-lazy", "host-stop", "host-failures", "host-uncertain", "host-resume", "host-crash",
        "host-retired", "host-offer", "host-effects", "host-files", "host-kept", "host-reach",
        // Stage S6 (pairing).
        "host-qr", "host-pairing", "host-mirror", "host-removal", "host-reset", "menu-phone", "host-pairing2",
        // Stage S7 (lifecycle).
        "host-exit", "host-wipe", "host-filewipe", "host-life",
        // Stage S10 (files and voice).
        "host-blobs",
        // Stage S11 (delivery supervision).
        "host-delivery", "host-push", "host-relays", "host-presence",
    ]
    static let managerGroups = [
        "manager-inbound", "manager-exchange", "manager-hostile", "manager-stores", "manager-gate", "manager-switch", "manager-custody",
        "manager-rule", "manager-matrix", "manager-replies", "manager-latest", "manager-startup",
        "manager-command", "manager-triggers", "manager-twophones", "manager-recovery",
        // Stage S6 (pairing).
        "manager-pairing", "manager-reset", "manager-pairing2",
        // Stage S7 (lifecycle). `manager-restart` ends the process the
        // way a real `/restart` does (at the exec, which the selftest
        // intercepts): it runs last, whatever its place in `--only`.
        "manager-wipe", "manager-mind", "manager-life", "manager-batch", "manager-record", "manager-dispose",
        // Stage S8 (Settings, Status and Stop from the phone), and its
        // Codex round 1 groups.
        "manager-settings", "manager-routes", "manager-authority", "manager-routes2",
        "manager-update-recovery",
        // Codex round 2. (`manager-upgrade-revoked` last among them: an
        // exec it reached would be held for good.)
        "manager-authority2", "manager-routes3", "manager-upgrade-revoked",
        // Stage S9a (keys and servers from the phone).
        "manager-keys", "manager-servers", "manager-keyreplay", "manager-canary",
        // Stage S9b (sign-in and provider lifecycle from the phone).
        "manager-signin", "manager-signin-login", "manager-remove", "manager-siwcnotice", "manager-signin-canary",
        // Stage S10 (files and voice).
        "manager-files", "manager-files-in", "manager-files-copy", "manager-files-held", "manager-files-replace",
        // Stage S11 (delivery supervision).
        "manager-fallback", "manager-presence",
        // The OpenRouter host picker (the phone's listing, a named host).
        "manager-hosts", "manager-hosts2",
        // 0.2.80: the checked phone removal (pairing id, keep_a_way).
        "manager-guards",
        "manager-restart",
    ] + execGroups

    /// (Stage S8, Codex round 1, R1.) Each ends its process at the exec, as
    /// `manager-restart` does: each runs in a child of its own.
    static let execGroups = ["manager-exec-restart", "manager-exec-upgrade", "manager-exec-coordinated", "manager-exec-ordinary"]
        + ["manager-exec-progress-solo", "manager-exec-progress-coordinated", "manager-exec-progress-managed",
           "manager-exec-progress-revoked"]
    /// (PHONE_MENU_DEFAULT_ON_PLAN §4.1) Run in a child with
    /// `BRIGLIA_EXPERIMENTAL_PHONE` unset: the switch is the setting.
    static let defaultGroups = ["manager-phoneswitch"]
    static let groups = hostGroups + managerGroups + ["off"] + defaultGroups

    /// (Stage S7, second session.) Not among the groups a plain run makes:
    /// asked for with `--only manager-kill`. Its first child ends itself
    /// with SIGKILL at the wipe's commit point (a real kill of a real
    /// process over real files); a second child over the same scratch
    /// home and preference domain is the process that starts afterwards
    /// (`afterKillGroup`, never asked for by hand).
    static let killGroup = "manager-kill"
    static let afterKillGroup = "manager-afterkill"

    enum SmokeBatch: String, ExpressibleByArgument { case main, tail }
    @Option(name: .long, help: .hidden) var smokeBatch: SmokeBatch?
    @Flag(name: .long, help: .hidden) var child = false
    @Option(name: .long, help: .hidden) var only: String?
    @Option(name: .long, help: .hidden) var stopAfter: String?

    static let linkName = "briglia-mw-phonechannel"
    static let rootPrefix = "briglia-phone-channel-"

    @MainActor func run() async throws {
        guard adaCLIVersion.hasSuffix("-dev") else {
            print("✖ development build required"); throw ExitCode(1)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let wanted: [String]
        if let smokeBatch {
            guard !child, only == nil, stopAfter == nil else {
                throw ValidationError("--smoke-batch cannot be combined with --child, --only or --stop-after")
            }
            wanted = Self.groups.filter { name in
                let inTail = Self.execGroups.contains(name) || name == "off"
                return smokeBatch == .tail ? inTail : !inTail
            }
        } else {
            wanted = only.map { $0.split(separator: ",").map(String.init) } ?? Self.groups
        }
        guard child else {
            // Switch on, default setting, one child per exec group, then off.
            let on = wanted.filter { $0 != "off" && $0 != Self.killGroup && !Self.execGroups.contains($0) && !Self.defaultGroups.contains($0) }
            if !on.isEmpty { try Self.reexecIsolated(only: on, stopAfter: stopAfter, phone: true) }
            let byDefault = wanted.filter { Self.defaultGroups.contains($0) }
            if !byDefault.isEmpty { try Self.reexecIsolated(only: byDefault, stopAfter: stopAfter, phone: nil) }
            for exec in Self.execGroups where wanted.contains(exec) {
                try Self.reexecIsolated(only: [exec], stopAfter: stopAfter, phone: true)
            }
            if wanted.contains(Self.killGroup) { try Self.reexecKilled(stopAfter: stopAfter) }
            if wanted.contains("off") { try Self.reexecIsolated(only: ["off"], stopAfter: stopAfter, phone: false) }
            return
        }
        let data = StoragePaths.dataRoot.path
        guard data.contains(Self.rootPrefix), ProcessInfo.processInfo.processName.hasPrefix(Self.linkName) else {
            print("✖ refusing to run outside the isolated scratch home / private preference domain (data root \(data))")
            throw ExitCode(1)
        }
        let log = TransportLog()
        log.stopAfter = stopAfter
        // (Stage S10) No blob request of this process leaves loopback.
        BlobHTTP.networkGuard = true
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        for name in wanted.filter({ Self.hostGroups.contains($0) || $0 == "off" }) {
            print("— \(name)")
            switch name {
            case "host-exchange": await Self.hostExchange(log, group)
            case "host-lazy": await Self.hostLazy(log, group)
            case "host-stop": await Self.hostStop(log, group)
            case "host-failures":
                await Self.hostSendFailures(log, group)
                await Self.hostLifecycleFailures(log, group)
            case "host-uncertain": await Self.hostUncertain(log, group)
            case "host-resume":
                await Self.hostResume(log, group)
                await Self.hostSignIn(log, group)
            case "host-crash": await Self.hostCrash(log, group)
            case "host-retired":
                await Self.hostRetired(log, group)
                await Self.hostDeferred(log, group)
            case "host-offer": await Self.hostOffer(log, group)
            case "host-effects": await Self.hostEffects(log, group)
            case "host-files": await Self.hostFiles(log, group)
            case "host-kept": await Self.hostKept(log, group)
            case "host-reach": await Self.hostReach(log, group)
            case "host-qr": Self.hostQR(log)
            case "host-pairing": await Self.hostPairing(log, group)
            case "host-mirror": await Self.hostMirror(log, group)
            case "host-removal": await Self.hostRemoval(log, group)
            case "host-reset": await Self.hostReset(log, group)
            case "host-pairing2": await Self.hostPairing2(log, group)
            case "host-exit": await Self.hostExit(log, group)
            case "host-wipe": await Self.hostWipe(log, group)
            case "host-filewipe": await Self.hostFileWipe(log, group)
            case "host-life": await Self.hostLife(log, group)
            case "host-blobs": await Self.hostBlobs(log, group)
            case "host-delivery": await Self.hostDelivery(log, group)
            case "host-push": await Self.hostPush(log, group)
            case "host-relays": await Self.hostRelays(log, group)
            case "host-presence": await Self.hostPresence(log, group)
            case "menu-phone": await Self.menuPhone(log)
            case "off": await Self.switchOff(log, group)
            default: break
            }
            Self.networkGuardCheck(log, name)
        }
        let managed = wanted.filter { Self.managerGroups.contains($0) || Self.defaultGroups.contains($0) || $0 == Self.killGroup || $0 == Self.afterKillGroup }
        if !managed.isEmpty {
            let harness = MidturnHarness(only: nil)
            try await harness.runPhoneChannel(managed, log, group)
        }
        try? await group.shutdownGracefully()
        if Self.summary(log) != 0 { throw ExitCode(1) }
    }

    /// (Stage S10) After every group: nothing of this process left the
    /// loopback interface for a file (the guard refused nothing), and no
    /// phone link was made with the production configuration (every group
    /// brings its own). Counts are of the whole process so far.
    static func networkGuardCheck(_ log: TransportLog, _ name: String) {
        let refused = BlobHTTP.guardRefusals
        let production = PhoneLinkService.productionLinksMade
        log.check("NG \(name): no blob request left loopback (the network guard refused none) and no phone link with the production configuration was made in this process",
                  BlobHTTP.networkGuard && refused == 0 && production == 0, "guard \(BlobHTTP.networkGuard) refused \(refused) production links \(production)")
    }

    /// The last line of a run, and its exit status. (`manager-restart`
    /// prints it from inside the intercepted exec, where the process ends.)
    static func summary(_ log: TransportLog) -> Int32 {
        let counts = log.counts
        if counts.failed > 0 {
            print("\n\(counts.failed) of \(counts.total) phone channel check(s) FAILED")
            return 1
        }
        print("\nAll \(counts.total) phone channel checks passed")
        return 0
    }

    /// `phone`: true runs the child with `BRIGLIA_EXPERIMENTAL_PHONE=1`, false
    /// with `=0` (off: unset means the setting, ON by default, since the
    /// phone-menu plan), nil with it unset.
    static func reexecIsolated(only: [String], stopAfter: String?, phone: Bool?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(rootPrefix + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let domain = linkName + "-" + UUID().uuidString.prefix(8).lowercased()
        let ended = try runChild(only: only, stopAfter: stopAfter, phone: phone, root: root, domain: domain)
        TestPrefsDomains.purge(domain)
        TestPrefsDomains.finalSweep()
        if ended.status != 0 || ended.signalled { throw ExitCode(ended.status == 0 ? 1 : ended.status) }
    }

    /// `--only manager-kill`: two processes, one after the other, over one
    /// scratch home and one preference domain. The first must end by
    /// SIGKILL (it kills itself at the wipe's commit point); the second is
    /// the assistant that starts afterwards and makes the checks.
    static func reexecKilled(stopAfter: String?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(rootPrefix + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let domain = linkName + "-" + UUID().uuidString.prefix(8).lowercased()
        defer {
            TestPrefsDomains.purge(domain)
            TestPrefsDomains.finalSweep()
        }
        let first = try runChild(only: [killGroup], stopAfter: nil, phone: true, root: root, domain: domain)
        guard first.signalled, first.status == SIGKILL else {
            print("✖ KX1 the first process did not end by SIGKILL at the wipe's commit point (status \(first.status), by a signal: \(first.signalled))")
            print("\n1 of 1 phone channel check(s) FAILED")
            throw ExitCode(1)
        }
        print("· the first process ended by SIGKILL at the wipe's commit point; the next one starts over the same files")
        let second = try runChild(only: [afterKillGroup], stopAfter: stopAfter, phone: true, root: root, domain: domain)
        if second.status != 0 || second.signalled { throw ExitCode(second.status == 0 ? 1 : second.status) }
    }

    /// One child in the scratch home `root` (made here if it is not
    /// there), under the process name `domain` (its preference domain).
    /// Says how the child ended; the caller removes the home and the
    /// domain.
    static func runChild(only: [String], stopAfter: String?, phone: Bool?, root: URL, domain: String) throws -> (status: Int32, signalled: Bool) {
        let fm = FileManager.default
        for sub in ["home", "home/.config", "home/.local/share", "tmp"] {
            try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let home = root.appendingPathComponent("home").path
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home
        env["CFFIXED_USER_HOME"] = home
        env["XDG_CONFIG_HOME"] = home + "/.config"
        env["XDG_DATA_HOME"] = home + "/.local/share"
        env["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
        env.removeValue(forKey: "BRIGLIA_TELEGRAM_API_BASE")
        env.removeValue(forKey: AssistantProfile.experimentalKey)
        env.removeValue(forKey: "BRIGLIA_RELEASE_TRUST_FILE")
        if only.contains("manager-settings") || only.isEmpty {
            env["BRIGLIA_RELEASE_TRUST_FILE"] = root.appendingPathComponent("sg-trust/release_trust.json").path
        }
        env.removeValue(forKey: ForceDetach.environmentKey)
        switch phone {
        case true?: env[PhoneExperiment.key] = "1"
        case false?: env[PhoneExperiment.key] = "0"
        case nil: env.removeValue(forKey: PhoneExperiment.key)
        }
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        // The preference domain is the process name: one per run, so that
        // runs at the same time (the load and stress runs) do not read each
        // other's saved latest channel.
        let linked = root.appendingPathComponent(domain)
        if !fm.fileExists(atPath: linked.path), link(source.path, linked.path) != 0 { try fm.copyItem(at: source, to: linked) }
        SelftestBundle.linkBeside(linked, source: source)
        let process = Process()
        process.executableURL = linked
        process.arguments = ["__phone-channel-selftest", "--child", "--only", only.joined(separator: ",")]
            + (stopAfter.map { ["--stop-after", $0] } ?? [])
        process.environment = env
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus, process.terminationReason == .uncaughtSignal)
    }

    /// The answer to an item that was dealt with: its recorded outcome,
    /// or, once the accepted prefix has moved over it, the generic
    /// `accepted` (plan §25 row 19).
    static func dealt(_ state: String?, _ word: String = "message") -> Bool {
        state == word || state == "accepted"
    }

    static func command(_ id: String, _ line: String) -> ControlMessage? {
        try? ControlMessage(.command, [.init("id", .string(id)), .init("line", .string(line))])
    }

    /// A numbered request: `push_register`. Since S11 it is taken (the last
    /// typed request that was not): the S5a check CX8 and the S8 check TR1
    /// now say it is settled with its result.
    static func laterRequest(_ id: String) -> ControlMessage? {
        try? ControlMessage(.pushRegister, [.init("id", .string(id)), .init("token", .string("synthetic-push-token")),
                                            .init("capability", .string("synthetic-capability")), .init("environment", .string("sandbox"))])
    }
}
