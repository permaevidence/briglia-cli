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
/// `phone-assistant-changes`: a phone creates, renames and deletes the
/// computer's assistants; first a chain of processes killed inside a change.
/// `off`: the switch forced off (`BRIGLIA_EXPERIMENTAL_PHONE=0`), with phone
/// files present.
/// `manager-phoneswitch`: the switch left to the setting (ON by default).
/// `manager-status`: the phone is told when a task begins and ends.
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
        "host-push-route",
        "host-membership", "host-grants", "host-computer-reset", "phone-access-moments", "host-own-runner",
        "host-enrollment", "host-enrollment-failures",
        "host-operation-ledger",
        "host-operation-activation",
        "host-operations",
        "host-delegated-access",
        "host-inquiry",
        "host-discovery",
        "manager-enrollment",
        "host-picker-owner",
        "host-picker-writer",
        "host-picker-admission",
        "host-picker-dispatch",
        "phone-assistant-changes",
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
        "manager-fallback", "manager-presence", "manager-status",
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
    // The controls below are explicit singletons: neither a smoke batch
    // nor a plain invocation runs them.
    static let pickerReadControlsGroup = "host-management-picker-read-controls"
    static let pickerAssociationControlsGroup = "host-management-picker-association-controls"
    static let mainPickerControlsGroup = "host-main-picker-controls"
    static let mainPickerPreparationGroup = "host-main-picker-preparation-controls"
    static let mainPickerHostsGroup = "host-main-proposed-hosts"
    static let mainPickerRefreshGroup = "host-main-picker-refresh"
    static let mainPickerHostedGroup = "host-main-picker-hosted"
    static let mainEnrollmentLiveGroup = "host-main-enrollment-live"
    static let mainStoreReadGroup = "host-main-store-read"
    static let mainDirectoryGroup = "host-main-directory"
    static let extraPickerLiveGroup = "host-extra-picker-live"

    /// (Stage S7, second session.) Not among the groups a plain run makes:
    /// asked for with `--only manager-kill`. Its first child ends itself
    /// with SIGKILL at the wipe's commit point (a real kill of a real
    /// process over real files); a second child over the same scratch
    /// home and preference domain is the process that starts afterwards
    /// (`afterKillGroup`, never asked for by hand).
    static let killGroup = "manager-kill"
    static let afterKillGroup = "manager-afterkill"
    // `assistantInterruptedGroup` neither, for the same reason: `--only
    // assistant-change-interrupted`, processes killed inside a change of the
    // assistants, one after the other.
    // `ownRunnerSavesGroup` neither: `--only host-own-runner-saves`, one
    // question of `host-own-runner` forty times. `ownRunnerLinksGroup` neither:
    // `--only host-own-runner-links`, one installation for each kind of link.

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
        // Neither the private peer nor its controls participate in a batch.
        let environment = ProcessInfo.processInfo.environment
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainEnrollmentLiveGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainEnrollmentLiveGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainEnrollmentLiveArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.mainEnrollmentLive(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.mainEnrollmentLiveGroup)
            guard log.counts.total == 27, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainDirectoryGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainDirectoryGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainDirectoryArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.mainDirectory(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.mainDirectoryGroup)
            guard log.counts.total == 29, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainStoreReadGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainStoreReadGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainStoreReadArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.mainStoreRead(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.mainStoreReadGroup)
            guard log.counts.total == 34, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.extraPickerLiveGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.extraPickerLiveGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.extraPickerLiveArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.extraPickerLive(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.extraPickerLiveGroup)
            guard log.counts.total == 24, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainPickerHostedGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainPickerHostedGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainPickerHostedArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            Self.mainPickerHosted(log)
            Self.networkGuardCheck(log, Self.mainPickerHostedGroup)
            guard log.counts.total == 17, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainPickerRefreshGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainPickerRefreshGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainPickerRefreshArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.mainPickerRefresh(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.mainPickerRefreshGroup)
            guard log.counts.total == 15, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainPickerHostsGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainPickerHostsGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainPickerHostsArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.mainPickerHosts(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.mainPickerHostsGroup)
            guard log.counts.total == 21, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainPickerControlsGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainPickerControlsGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainPickerArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try Self.mainPickerControls(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.mainPickerControlsGroup)
            guard log.counts.total == 11, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.mainPickerPreparationGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.mainPickerPreparationGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.mainPickerPreparationArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.mainPickerPreparationControls(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.mainPickerPreparationGroup)
            guard log.counts.total == 17, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.pickerAssociationControlsGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.pickerAssociationControlsGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.pickerAssociationArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try Self.pickerAssociationControls(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.pickerAssociationControlsGroup)
            guard log.counts.total == 13, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        if CommandLine.arguments.dropFirst().contains(where: { $0.contains(Self.pickerReadControlsGroup) }) {
            let image = UpgradeService.executableURL
            guard !child, stopAfter == nil, smokeBatch == nil, only == Self.pickerReadControlsGroup,
                  AssistantProfile.isDefault, AssistantControl.executableOverride == nil,
                  image.lastPathComponent == ProcessInfo.processInfo.processName,
                  ProcessIdentity.executable(getpid()) == image.path, BlobHTTP.networkGuard,
                  Self.pickerReadArguments(CommandLine.arguments, image: image.path, environment: environment)
            else { throw ExitCode(1) }
            let log = TransportLog()
            do { try await Self.pickerReadControls(log) } catch { throw ExitCode(1) }
            Self.networkGuardCheck(log, Self.pickerReadControlsGroup)
            guard log.counts.total == 19, Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        // These two selectors never enter batch selection or the child launcher.
        if ComputerPeer.selected(only) || ComputerPeer.selected(stopAfter) ||
            ProcessInfo.processInfo.environment[ComputerPeer.guardKey] != nil {
            guard !child, smokeBatch == nil, stopAfter == nil, let only,
                  let mode = ComputerPeer(rawValue: only) else { throw ExitCode(1) }
            do { try await mode.run() }
            catch { throw ExitCode(1) }
            return
        }
        if only == Self.submitGroup {
            if child { try await submitChild() }
            else { try Self.submitStarts(only: stopAfter) }
            return
        }
        if only == Self.interruptedGroup {
            if child { try await interruptedChild() }
            else { try Self.interruptedStarts(only: stopAfter) }
            return
        }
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
            let on = wanted.filter { $0 != "off" && $0 != Self.killGroup && $0 != Self.assistantInterruptedGroup
                && !Self.execGroups.contains($0) && !Self.defaultGroups.contains($0) }
            if !on.isEmpty { try Self.reexecIsolated(only: on, stopAfter: stopAfter, phone: true) }
            let byDefault = wanted.filter { Self.defaultGroups.contains($0) }
            if !byDefault.isEmpty { try Self.reexecIsolated(only: byDefault, stopAfter: stopAfter, phone: nil) }
            for exec in Self.execGroups where wanted.contains(exec) {
                try Self.reexecIsolated(only: [exec], stopAfter: stopAfter, phone: true)
            }
            if wanted.contains(Self.killGroup) { try Self.reexecKilled(stopAfter: stopAfter) }
            if wanted.contains(Self.assistantInterruptedGroup) { try Self.reexecAssistantInterrupted() }
            if wanted.contains("off") { try Self.reexecIsolated(only: ["off"], stopAfter: stopAfter, phone: false) }
            return
        }
        if wanted.contains("host-picker-dispatch"), wanted != ["host-picker-dispatch"] {
            throw SelftestOwnerImage.failure("picker isolation")
        }
        for alone in [Self.assistantChangesGroup, Self.assistantInterruptedGroup] where wanted.contains(alone) && wanted != [alone] {
            throw SelftestOwnerImage.failure("assistant changes isolation")
        }
        if SelftestOwnerImage.required(phone: wanted) { try SelftestOwnerImage.verify() }
        guard StoragePaths.dataRoot.path.contains(Self.rootPrefix),
              ProcessInfo.processInfo.processName.hasPrefix(Self.linkName) else {
            print("✖ refusing to run outside the isolated scratch home / private preference domain")
            throw ExitCode(1)
        }
        if let step = ProcessInfo.processInfo.environment[Self.assistantChangesStepKey].flatMap({ Int($0) }) {
            if wanted == [Self.assistantChangesGroup] { return try await Self.assistantChangesStep(step) }
            if wanted == [Self.assistantInterruptedGroup] { return try await Self.assistantInterruptedStep(step) }
        }
        let log = TransportLog()
        log.stopAfter = stopAfter
        // (Stage S10) No blob request of this process leaves loopback.
        BlobHTTP.networkGuard = true
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        for name in wanted.filter({ Self.hostGroups.contains($0) || [Self.ownRunnerSavesGroup, Self.ownRunnerLinksGroup, "off"].contains($0) }) {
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
            case "host-push-route": await Self.hostPushRoute(log, group)
            case "host-relays": await Self.hostRelays(log, group)
            case "host-presence": await Self.hostPresence(log, group)
            case "host-membership": await Self.hostMembership(log, group)
            case "host-grants": await Self.hostGrants(log, group)
            case "host-computer-reset": await Self.hostComputerReset(log, group)
            case "phone-access-moments": await Self.phoneAccessMoments(log, group)
            case "host-own-runner":
                Self.hostOwnRunner(log)
                Self.hostListWatch(log)
                await Self.hostOwnPrograms(log, group)
            case Self.ownRunnerSavesGroup: await Self.ownRunnerSaves(log, group)
            case Self.ownRunnerLinksGroup: await Self.ownRunnerLinks(log, group)
            case "host-enrollment": await Self.hostEnrollment(log, group, failures: false)
            case "host-enrollment-failures": await Self.hostEnrollment(log, group, failures: true)
            case "host-operation-ledger": await Self.hostOperationLedger(log, group)
            case "host-operation-activation": await Self.hostOperationActivation(log)
            case "host-operations": await Self.hostOperations(log, group)
            case "host-delegated-access": await Self.hostDelegatedAccess(log, group)
            case "host-inquiry": await Self.hostInquiry(log, group)
            case "host-discovery": await Self.hostDiscovery(log, group)
            case "manager-enrollment": await Self.managerEnrollment(log, group)
            case "host-picker-owner": await Self.hostPickerOwner(log, group)
            case "host-picker-writer": await Self.hostPickerWriter(log, group)
            case "host-picker-admission": await Self.hostPickerAdmission(log, group)
            case "host-picker-dispatch": await Self.hostPickerDispatch(log, group)
            case Self.assistantChangesGroup: await Self.phoneAssistantChanges(log, group)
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
        if only.contains(assistantChangesGroup) {
            let others = only.filter { $0 != assistantChangesGroup }
            if !others.isEmpty { try reexecIsolated(only: others, stopAfter: stopAfter, phone: phone) }
            return try reexecAssistantChanges(stopAfter: stopAfter)
        }
        if only.contains("host-picker-dispatch"), only.count > 1 {
            let others = only.filter { $0 != "host-picker-dispatch" }
            if !others.isEmpty { try reexecIsolated(only: others, stopAfter: stopAfter, phone: phone) }
            return try reexecIsolated(only: ["host-picker-dispatch"], stopAfter: stopAfter, phone: true)
        }
        if only.contains("host-discovery") {
            let others = only.filter { $0 != "host-discovery" }
            if !others.isEmpty { try reexecIsolated(only: others, stopAfter: stopAfter, phone: phone) }
            return try reexecDiscovery(stopAfter: stopAfter)
        }
        if only.contains("manager-enrollment") {
            let others = only.filter { $0 != "manager-enrollment" }
            if !others.isEmpty { try reexecIsolated(only: others, stopAfter: stopAfter, phone: phone) }
            return try reexecManagerEnrollment(stopAfter: stopAfter)
        }
        let fm = FileManager.default
        let root: URL
        if needsPhysicalRoot(only) {
            root = try SelftestOwnerImage.phoneRoot()
        } else {
            root = fm.temporaryDirectory.appendingPathComponent(rootPrefix + UUID().uuidString)
        }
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

    private static func needsPhysicalRoot(_ groups: [String]) -> Bool {
        SelftestOwnerImage.required(phone: groups) || groups.contains {
            ["host-picker-writer", "host-operation-ledger", "host-discovery", "manager-enrollment"].contains($0)
        }
    }

    /// One child in the scratch home `root` (made here if it is not
    /// there), under the process name `domain` (its preference domain).
    /// Says how the child ended; the caller removes the home and the
    /// domain.
    static func runChild(only: [String], stopAfter: String?, phone: Bool?, root: URL, domain: String,
                         adding: [String: String] = [:]) throws -> (status: Int32, signalled: Bool) {
        let fm = FileManager.default
        let needsCopy = SelftestOwnerImage.required(phone: only)
        let physical = needsPhysicalRoot(only)
        for sub in ["home", "home/.config", "home/.local/share", "tmp"] {
            do { try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true) }
            catch where physical { throw SelftestOwnerImage.failure("phone scratch layout") }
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
        if only == ["host-picker-dispatch"] {
            env["BRIGLIA_RELEASE_TRUST_FILE"] = root.appendingPathComponent("picker-trust/release_trust.json").path
            env.removeValue(forKey: AssistantProfile.environmentKey)
        }
        if only == [assistantChangesGroup] || only == [assistantInterruptedGroup] {
            // Its changes make and remove whole assistants: their folders,
            // preference domains and services stay inside this scratch root.
            env["BRIGLIA_RELEASE_TRUST_FILE"] = root.appendingPathComponent("changes-trust/release_trust.json").path
            env["BRIGLIA_TELEGRAM_API_BASE"] = "http://127.0.0.1:9/bot"
            env[ReleaseSequence.testKey] = "1"
            env[LandingZone.testRootKey] = root.appendingPathComponent("landing").path
            env[Prefs.testSuitePrefixKey] = linkName + "-"
            env.removeValue(forKey: AssistantProfile.environmentKey)
            env.removeValue(forKey: assistantChangesStepKey)
        }
        if only == ["host-discovery"] {
            env["BRIGLIA_RELEASE_TRUST_FILE"] = root.appendingPathComponent("discovery-trust/release_trust.json").path
        }
        if only == ["manager-enrollment"] {
            env["BRIGLIA_RELEASE_TRUST_FILE"] = root.appendingPathComponent("enrollment-trust/release_trust.json").path
        }
        if only.contains("manager-settings") || only.isEmpty {
            env["BRIGLIA_RELEASE_TRUST_FILE"] = root.appendingPathComponent("sg-trust/release_trust.json").path
        }
        env.removeValue(forKey: ForceDetach.environmentKey)
        switch phone {
        case true?: env[PhoneExperiment.key] = "1"
        case false?: env[PhoneExperiment.key] = "0"
        case nil: env.removeValue(forKey: PhoneExperiment.key)
        }
        env.merge(adding) { $1 }
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        // The preference domain is the process name: one per run, so that
        // runs at the same time (the load and stress runs) do not read each
        // other's saved latest channel.
        let linked = root.appendingPathComponent(domain)
        if needsCopy {
            try SelftestOwnerImage.copy(source, to: linked, environment: &env)
        } else if !fm.fileExists(atPath: linked.path), link(source.path, linked.path) != 0 {
            do { try fm.copyItem(at: source, to: linked) }
            catch where physical { throw SelftestOwnerImage.failure("phone staging") }
        }
        SelftestBundle.linkBeside(linked, source: source)
        let process = Process()
        process.executableURL = linked
        process.arguments = ["__phone-channel-selftest", "--child", "--only", only.joined(separator: ",")]
            + (stopAfter.map { ["--stop-after", $0] } ?? [])
        process.environment = env
        do { try process.run() }
        catch where physical { throw SelftestOwnerImage.failure("phone launch") }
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
