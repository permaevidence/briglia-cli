import BrigliaLink
import Foundation

/// One request at the running primary. Capture the owner on its actor,
/// then prepare on a worker before entering any publication transaction.
/// This supplies observations only. Caller authentication remains separate.
final class DirectoryObservations {
    typealias Directory = MachineDirectory
    typealias Failure = Directory.Failure

    struct Owner {
        fileprivate weak var lease: InstanceLease?
        fileprivate weak var activity: DirectoryActivity?
        private weak var manager: ConversationManager?
        let registration: MainIdentity.Registration

        @MainActor init(_ manager: ConversationManager, nonblocking: Bool = false) throws {
            guard AssistantProfile.isDefault, manager.ownsUpgradeWork, manager.isPolling,
                  let owner = manager.upgradeOwner, owner.verifiesOwner(nonblocking: nonblocking) else { throw Failure.unavailable }
            lease = owner
            activity = manager.directoryActivity
            self.manager = manager
            registration = LiveEnrollment.registration
        }

        @MainActor func runningMain() throws -> ConversationManager {
            guard let manager, let lease, manager.upgradeOwner === lease,
                  registration === LiveEnrollment.registration, LiveEnrollment.owns(manager),
                  manager.ownsUpgradeWork, manager.isPolling, manager.startupRecoveryDone,
                  manager.runMode == .full, !manager.admissionPaused, !manager.ordinaryUpgradeRunning,
                  (manager.channels[.phone] == nil) == (manager.phoneLink == nil),
                  (manager.channels[.phone] as? PhoneLinkService) === manager.phoneLink,
                  manager.upgradeParkedFor == nil, !manager.phoneExitPending, !manager.archiveExitPending,
                  !manager.botSwitchCutoverInProgress, !manager.browserSettingsMutation,
                  !HostQuit.shared.accepted, !HostExitPlan.closing, !Task.isCancelled,
                  SettingsCapture.current == nil, !SettingsSupersede.maintenanceWrite,
                  let writer = manager.settingsWriterStorage, writer.host === manager,
                  SettingsClient.inProcessWriter === writer, writer.gate.admissionClosedReason == nil
            else { throw Failure.unavailable }
            return manager
        }

        func check() throws {
            guard AssistantProfile.isDefault, SettingsCapture.current == nil, !Task.isCancelled,
                  let activity, let lease else { throw Failure.unavailable }
            // Each of these can be held for an instant by a turn that
            // starts or ends. That is not a lost owner.
            guard SoloPublication.admitted, activity.admitted, lease.verifiesOwner(nonblocking: true)
            else { throw Failure.busy }
        }

        /// Does not require a complete registry. Journal recovery may need
        /// to resume a stopping or erasing operation before the first read.
        func prepare() throws -> DirectoryObservations {
            try check()
            if AssistantRegistry.exists() {
                guard let member = MemberEntry.current, member.sidecar.role == "assistant",
                      member.sidecar.profile == AssistantProfile.defaultName, member.verifiesCurrentProcess()
                else { throw Failure.unavailable }
            }
            return try DirectoryObservations(owner: self)
        }
    }

    private struct Main {
        let key: LinkPublicKey
        let name: String
        let stamp: String
        let epoch: String
        let replacement: String

        init() throws {
            let config = StoragePaths.configRoot
            let data = StoragePaths.dataRoot
            guard config.path == MachinePaths.defaultConfigRoot().path,
                  data.path == MachinePaths.defaultDataRoot().path else { throw Failure.unavailable }
            try PhonePrivateFile.directory(config)
            try PhonePrivateFile.directory(data)
            let reader = try PhonePrivateFile.lock(config.appendingPathComponent("secrets.lock"))
            defer { reader.release() }
            let physical = try PhonePhysicalStore.readOwn(.stored(in: config))
            guard let key = physical.key?.publicKey else {
                do { _ = try PhonePhysicalStore.lastReset(in: data) } catch { throw Failure.phoneReset }
                throw Failure.missingKey
            }
            guard AssistantName.isExact(physical.name) else { throw Failure.damaged }
            self.key = key
            name = physical.name
            stamp = physical.stamp
            epoch = try PhonePrivateFile.epoch(data)
            replacement = try DirectoryIdentity.replacement(data)
        }

        func reader() throws -> ProfileFileLock {
            let config = StoragePaths.configRoot
            let data = StoragePaths.dataRoot
            try PhonePrivateFile.directory(data)
            let reader = try PhonePrivateFile.lock(config.appendingPathComponent("secrets.lock"))
            guard try PhonePublicIdentity.stored(in: config).stamp() == stamp,
                  try PhonePrivateFile.epoch(data) == epoch,
                  try DirectoryIdentity.replacement(data) == replacement else { throw Failure.stale }
            return reader
        }
    }

    let computer: LinkPublicKey
    private let owner: Owner
    private let executable = UpgradeService.executableURL.path
    private var main: Main
    private let lock = HostContext.LaunchLock()

    private init(owner: Owner) throws {
        self.owner = owner
        let proof = try Main()
        computer = proof.key
        main = proof
    }

    private func checked() throws -> Main {
        let (proof, reader) = try held()
        reader.release()
        return proof
    }

    /// The settings stay readable, and unchanged, while the reader is held.
    /// Any ordinary save replaces their file. It does not touch what this
    /// request depends on, so look again instead of refusing.
    private func held() throws -> (Main, ProfileFileLock) {
        try owner.check()
        guard lock.tryRead() else { throw Failure.busy }
        let proof = main
        lock.unlock()
        do { return (proof, try proof.reader()) } catch Failure.stale {}
        let fresh = try Main()
        guard fresh.key == computer, fresh.epoch == proof.epoch, fresh.replacement == proof.replacement,
              fresh.name.utf8.elementsEqual(proof.name.utf8) else { throw Failure.stale }
        guard let reader = try? fresh.reader(), lock.tryWrite() else { throw Failure.busy }
        main = fresh
        lock.unlock()
        return (fresh, reader)
    }

    /// The main spelling mirror is itself a settings replacement. Only
    /// after a committed edit can this request re-pin the very same key.
    private func mirrored(_ spelling: String) throws {
        let proof = try Main()
        guard lock.tryWrite() else { throw Failure.busy }
        defer { lock.unlock() }
        guard proof.key == computer, proof.epoch == main.epoch, proof.replacement == main.replacement,
              RuntimeFS.sha256(Data(proof.name.utf8)) == spelling else { throw Failure.stale }
        main = proof
    }

    private var directory: Directory {
        Directory(readName: { try self.checked().name }, readMain: {
            guard let proof = try? self.checked() else { return .unreadable }
            return .value(proof.key)
        })
    }

    /// Initial discovery can upgrade a legacy directory, never a key.
    func read() throws -> ComputerDirectory {
        _ = try checked()
        return try directory.build(initialize: true, resolving: inputs)
    }

    // A provisional extra must not prevent the lifecycle from recovering
    // its journal. Resolve just the active primary outside publication.
    func creationPrimary() throws -> AssistantIdentity {
        let proof = try checked()
        var doc = try AssistantRegistry.read(.live) ?? Directory.solo(.live, name: proof.name, initialize: false)
        try Directory.assign(&doc)
        guard let main = doc.record(AssistantProfile.defaultName), main.state == "active",
              main.addingOp == nil, main.removingOp == nil, MemberEntry.generation == nil
        else { throw Failure.stale }
        return try AssistantIdentity(id: main.name, generation: main.generation, key: computer)
    }

    func lifecycle() -> AssistantLifecycle {
        var service = AssistantLifecycle(directory: directory, inputs: inputs)
        service.mainMirrored = mirrored
        return service
    }

    /// No manager call, peer request or blocking admission. The registry is
    /// only asked whether an extra that never ran is switched off.
    /// The immutable argument also represents the pre-change roster during
    /// first activation and between stop and irreversible removal.
    func inputs(_ roster: Directory.Roster) throws -> Directory.Inputs {
        // Same order as the account writer. Hold shared, nonblocking
        // admissions through the entire sample, including the last row.
        let (proof, reader) = try held()
        var readers = [reader]
        defer { for reader in readers { reader.release() } }
        guard (1...AssistantProfile.maxProfiles).contains(roster.members.count),
              let first = roster.members.first, first.id == AssistantProfile.defaultName,
              Set(roster.members.map(\.id)).count == roster.members.count,
              Set(roster.members.map(\.generation)).count == roster.members.count,
              Directory.validGeneration(first.generation), first.name.utf8.elementsEqual(proof.name.utf8)
        else { throw Failure.stale }
        var observations: [Directory.Observation] = []
        for row in roster.members {
            let key: LinkPublicKey?
            let state: ComputerDirectory.State
            if row.id == first.id {
                key = computer
                state = owner.activity?.current() ?? .unknown
            } else {
                let extra = DirectoryIdentity(profile: row.id, generation: row.generation,
                                              main: first.generation, name: row.name)
                do { key = try extra.resolve(holding: &readers) } catch {
                    guard !AssistantChanges.passing(error) else { throw error }
                    // Not started since an update from 0.2.86, or its
                    // settings came back from a backup. It renews its
                    // evidence itself, and hides none of the others.
                    key = try extra.unprovenKey()
                }
                state = DirectoryActivity.extra(extra, executable: executable)
            }
            let identity = try AssistantIdentity(id: row.id, generation: row.generation, key: key)
            observations.append(.init(identity: identity, state: state))
        }
        return .init(computer: computer, name: ComputerName.current, creation: try Self.admission(), observations: observations)
    }

    /// For proofs that compare two readings of the same list. What the user
    /// calls the computer can change in between and proves nothing.
    static let label = ComputerName.fallback

    /// Without the Mac app Briglia starts the other assistants itself,
    /// whatever an app left behind here earlier. Under the app, recheck the
    /// adopted launch and its parent under the intent lock.
    static func creation(managed: (HostContext.State) -> Bool = HostPeer.liveRunnerHost) -> Directory.Creation {
        (try? admission(managed: managed)) ?? .unavailable
    }

    /// Throws busy while the app or a status answer holds the intent. A
    /// guess would change the list, and with it its revision.
    private static func admission(managed: (HostContext.State) -> Bool = HostPeer.liveRunnerHost) throws -> Directory.Creation {
        guard let (launch, hosted) = HostContext.directoryLaunch else {
            if HostContext.isAdopted { throw Failure.busy }
            return .unavailable
        }
        guard launch.hostValue != nil else { return .available }
        guard hosted, launch.features.contains("runner_v1") else { return .updateHost }
        do {
            try PhonePrivateFile.directory(StoragePaths.dataRoot)
            guard try HostDir.openedIfPresent() != nil else { return .unavailable }
            try PhonePrivateFile.inner(HostFiles.directory)
            guard let bytes = try PhonePrivateFile.read(HostFiles.intent, limit: 4096),
                  let intent = ExtrasRunner.Admission.record(.value(bytes)) else { return .unavailable }
            let lock = try PhonePrivateFile.lock(HostFiles.intentLock)
            defer { lock.release() }
            guard try PhonePrivateFile.read(HostFiles.intent, limit: 4096) == bytes,
                  managed(launch) else { return .unavailable }
            return intent.desired == HostIntent.running ? .available : .busy
        } catch let error as PhonePrivateFile.Unknown where error.busy { throw Failure.busy }
        catch { return .unavailable }
    }
}
