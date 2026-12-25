import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Retryable first-add failures stay distinguishable through AssistantControl.
/// A pending creation may be retried without stopping an active turn.
enum EnrollmentWait: Error, Equatable, LocalizedError, CustomStringConvertible {
    case owner, membership, updating, installation, recovery, runtime
    case instances([UnleasedInstances.Finding])

    var errorDescription: String? { description }
    var description: String {
        switch self {
        case .owner, .membership:
            return "Briglia couldn't check the first assistant just now. Try again in a moment. If this stays, restart Briglia. / Briglia non è riuscito a controllare il primo assistente. Riprova tra poco. Se il problema resta, riavvia Briglia."
        case .updating:
            return "Briglia is updating. Try again when the update is finished. / Briglia si sta aggiornando. Riprova quando l'aggiornamento è finito."
        case .installation:
            return "Briglia is being installed or updated. Try again when that is finished. / È in corso un'installazione o un aggiornamento di Briglia. Riprova quando è finito."
        case .recovery:
            return "The last update may not be finished. Send /upgrade status, then try again. / L'ultimo aggiornamento potrebbe non essere completo. Invia /upgrade status, poi riprova."
        case .runtime:
            return "The first assistant is starting, stopping or changing settings. Try again when it is ready. / Il primo assistente si sta avviando o spegnendo, o sta cambiando le impostazioni. Riprova quando è pronto."
        case .instances(let findings): return UnleasedInstances.describe(findings)
        }
    }
}

/// upgrade.lock serializes the ordinary updater's choice of mode as well
/// as the coordinated updater. enrollment.lock also excludes conversion of
/// the solo publication lock. All acquisitions are nonblocking, including
/// when an offline caller already holds registry.lock.
final class FirstAddAdmission {
    private let upgrade: ProfileFileLock
    private let enrollment: ProfileFileLock
    private let installation: ProfileFileLock
    private let image: HostDir.FileIdentity?
    let owner: InstanceLease?
    private(set) var member: MemberLease?
    fileprivate(set) var monitor: Task<Void, Never>?

    static var executableIdentity: HostDir.FileIdentity? {
        var file = stat()
        guard lstat(UpgradeService.executableURL.path, &file) == 0,
              file.st_mode & S_IFMT == S_IFREG else { return nil }
        return HostDir.FileIdentity(file)
    }

    init(owner: InstanceLease? = nil, image: HostDir.FileIdentity? = nil) throws {
        self.owner = owner
        self.image = image
        switch UpgradeFiles.take(UpgradeBarrier.Paths.live.lock) {
        case .acquired(let lock): upgrade = lock
        case .busy: throw EnrollmentWait.updating
        case .failed: throw EnrollmentWait.recovery
        }
        do { enrollment = try SoloPublication.enrollment() }
        catch UpgradeRefusal.busy { throw EnrollmentWait.updating }
        catch { throw EnrollmentWait.recovery }
        guard case .acquired(let lock) = UpgradeFiles.holdInstallation() else { throw EnrollmentWait.installation }
        installation = lock
        try checkLocks()
    }

    func checkLocks() throws {
        guard upgrade.verifyName(), enrollment.verifyName(),
              case .absent = UpgradeBarrier.journal() else { throw EnrollmentWait.recovery }
        guard installation.verifyName() else { throw EnrollmentWait.installation }
        if owner != nil {
            guard let image, Self.executableIdentity == image else { throw EnrollmentWait.installation }
        }
        if let barrier = UpgradeBarrier.current(), barrier.isActive {
            throw barrier.state == .stuck ? EnrollmentWait.recovery : EnrollmentWait.updating
        }
    }

    func checkRecordedInstallation() throws {
        // A newly coordinated child can follow a recorded installation at
        // another path. Do not send it outside the pair we locked.
        let paths = UpgradeBarrier.Paths.live
        switch UpgradeBarrier.readFile(paths.installed, as: UpgradeBarrier.Installed.self) {
        case .malformed: throw EnrollmentWait.recovery
        case .value(let recorded) where recorded.sequence > ReleaseSequence.compiled:
            throw EnrollmentWait.installation
        default: break
        }
    }

    /// Run the resource-free disk probe off the conversation actor. The
    /// placement lock already covers it and stays held through child init.
    func verifyImage() throws {
        try checkRecordedInstallation()
        guard let disk = UpgradeBarrier.releaseIdentity(of: UpgradeService.executableURL),
              disk.sequence == ReleaseSequence.compiled, disk.version == adaCLIVersion else {
            throw EnrollmentWait.installation
        }
    }

    fileprivate func join(kind: String) throws -> MemberLease {
        guard let owner, owner.verifiesOwner(), SoloPublication.admitted else { throw EnrollmentWait.owner }
        guard AssistantRegistry.presence() == .absent, MemberEntry.current == nil else { throw EnrollmentWait.membership }
        do {
            let lease = try MemberEntry.joinRunningDefault(kind: kind)
            member = lease
            return lease
        } catch { throw EnrollmentWait.membership }
    }

    func verify() throws {
        try checkLocks()
        do { try SoloPublication.checkEnrollment() }
        catch UpgradeRefusal.busy { throw EnrollmentWait.updating }
        catch { throw EnrollmentWait.recovery }
        guard let owner else { return }
        guard SoloPublication.admitted, owner.verifiesOwner() else { throw EnrollmentWait.owner }
        guard monitor?.isCancelled == false, !Task.isCancelled else { throw EnrollmentWait.runtime }
        guard let member, MemberEntry.current === member, member.verifiesCurrentProcess(),
              member.sidecar.role == "assistant", !member.sidecar.coordinator, !member.sidecar.recovery,
              UpgradeWork.shared.participating else { throw EnrollmentWait.membership }
        let visible = MemberLeases.users(member.directory, assistantsOnly: true)
        guard visible.count == 1, visible[0].uuid == member.uuid, visible[0].probe == .live,
              visible[0].sidecar == member.sidecar else { throw EnrollmentWait.membership }
    }
}

/// A running default is registered only by the owner of the update worker.
/// The menu and Telegram already converge on AssistantControl.create. A
/// separate command or an offline settings lease cannot supply this owner.
@MainActor
final class LiveEnrollment {
    private static weak var running: ConversationManager?
    private static var sessionKind = ""
    private static var image: HostDir.FileIdentity?
    private(set) static var registration = MainIdentity.Registration()

    static func owns(_ manager: ConversationManager) -> Bool {
        running === manager && (sessionKind == "chat" || sessionKind == "daemon") &&
            manager.upgradeOwner?.label == sessionKind && image != nil
    }

    static var registeredImage: HostDir.FileIdentity? { image }

    static func register(_ manager: ConversationManager, kind: String) {
        running?.invalidateIdentityWork()
        registration = MainIdentity.Registration()
        running = manager
        sessionKind = kind
        image = FirstAddAdmission.executableIdentity
    }

    private let manager: ConversationManager
    private let shutdownTicket: UUID
    let admission: FirstAddAdmission

    private init(_ manager: ConversationManager, admission: FirstAddAdmission) {
        self.manager = manager
        self.admission = admission
        shutdownTicket = manager.upgradeShutdown.begin()
        manager.enrollmentPending = true
    }

    static func prepare(_ paths: AssistantRegistry.Paths) throws -> LiveEnrollment? {
        guard paths.registry == AssistantRegistry.Paths.live.registry else { return nil }
        guard let manager = running else {
            // A starting assistant may already have a lease but no monitor.
            // Offline commands and the standalone menu keep session entry.
            if InstanceLease.isHeldInThisProcess, MemberEntry.current?.sidecar.role == "assistant" {
                throw EnrollmentWait.runtime
            }
            return nil
        }
        guard !manager.enrollmentPending else { throw EnrollmentWait.runtime }
        guard AssistantProfile.isDefault, let owner = manager.upgradeOwner,
              sessionKind == "chat" || sessionKind == "daemon", owner.verifiesOwner() else { throw EnrollmentWait.owner }
        if CoordinationMode.active, let member = MemberEntry.current {
            guard manager.ownsUpgradeWork, manager.upgradeMonitorTask?.isCancelled == false,
                  member.sidecar.role == "assistant", member.verifiesCurrentProcess() else { throw EnrollmentWait.membership }
            return nil
        }
        guard !CoordinationMode.active, MemberEntry.current == nil, manager.upgradeMonitorTask == nil else {
            throw EnrollmentWait.membership
        }
        guard !manager.ordinaryUpgradeRunning, !manager.admissionPaused,
              manager.upgradeParkedFor == nil else { throw EnrollmentWait.updating }
        guard manager.ownsUpgradeWork, manager.isPolling, !HostExitPlan.closing,
              !manager.archiveExitPending, !manager.phoneExitPending, manager.settingsWriterStorage?.gate.isHeld != true,
              !manager.botSwitchCutoverInProgress, manager.admitAssistantsMenuOperation() else { throw EnrollmentWait.runtime }
        do {
            let admission = try FirstAddAdmission(owner: owner, image: image)
            let lease = try admission.join(kind: sessionKind)
            let transition = LiveEnrollment(manager, admission: admission)
            manager.startUpgradeMonitor(joining: lease)
            admission.monitor = manager.upgradeMonitorTask
            return transition
        } catch {
            manager.endAssistantsMenuOperation()
            throw error
        }
    }

    func verifyRuntime() throws {
        guard manager === Self.running, manager.upgradeOwner === admission.owner, manager.ownsUpgradeWork,
              manager.isPolling, !manager.archiveExitPending, !manager.phoneExitPending,
              !Task.isCancelled, !HostExitPlan.closing, !manager.admissionPaused,
              manager.upgradeMonitorTask?.isCancelled == false else { throw EnrollmentWait.runtime }
        UpgradeWork.shared.changed()
        try admission.verify()
    }

    /// Keep the locks through rollback. If storage cannot prove the registry
    /// went away, continue participating rather than abandon a possible peer.
    func finish() {
        defer { withExtendedLifetime(admission) {} }
        if let lease = admission.member, AssistantRegistry.presence() == .absent,
           MemberEntry.current === lease, manager.upgradeMonitorTask == admission.monitor {
            manager.upgradeMonitorTask?.cancel()
            manager.upgradeMonitorTask = nil
            MemberEntry.undoJoin(lease)
            UpgradeWork.shared.undoFirstJoin()
        }
        MultiAssistant.invalidate()
        manager.enrollmentPending = false
        manager.endAssistantsMenuOperation()
        manager.upgradeShutdown.finish(shutdownTicket)
    }
}
