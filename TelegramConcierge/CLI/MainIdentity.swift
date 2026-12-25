import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension DirectoryObservations.Owner {
    /// Explicit local Create only. Call before preparing the directory and
    /// outside any settings, lifecycle, membership or publication transaction.
    /// No offer, Link recovery, directory publication or caller grant here.
    @MainActor func provisionForLocalCreation(_ request: MainIdentity.LocalCreation) async throws -> LinkPublicKey {
        try await provision(.local(request))
    }

    #if os(macOS)
    @MainActor func provisionForHostPrepare(_ prepare: HostLocalCreation.CheckedPrepare) async throws -> LinkPublicKey {
        try await provision(.hostPrepare(prepare))
    }
    #endif

    @MainActor private func provision(_ admission: MainIdentity.Admission) async throws -> LinkPublicKey {
        typealias Failure = MachineDirectory.Failure
        let request = admission.request
        do {
            try request.claim()
            defer { request.cancel() }
            let main = try runningMain()
            guard let image = LiveEnrollment.registeredImage, let lease = main.upgradeOwner,
                  let writer = main.settingsWriterStorage,
                  !main.enrollmentPending, main.mainIdentityRequest == nil,
                  !writer.gate.isHeld, writer.gate.queued == 0,
                  let token = await writer.gate.acquire() else { throw Failure.busy }
            defer { writer.gate.release(token) }
            let service = main.phoneLink
            let cached = try service?.mainIdentity(for: main)
            guard try runningMain() === main, !main.enrollmentPending, main.mainIdentityRequest == nil
            else { throw Failure.busy }
            // The token excludes settings commits and upgrade parking.
            // This also excludes solo restore and conversion to membership.
            main.enrollmentPending = true
            main.mainIdentityRequest = request
            let ticket = main.upgradeShutdown.begin()
            defer {
                main.upgradeShutdown.finish(ticket)
                main.mainIdentityRequest = nil
                main.enrollmentPending = false
            }
            writer.gate.setCancelHandler(token) { request.cancel() }
            let worker = MainIdentity(owner: self, admission: admission, lease: lease, image: image, cached: cached,
                                      monitor: main.upgradeMonitorTask, media: ConversationManager.phoneMediaFileName)
            let key = try await worker.perform()
            guard try runningMain() === main, main.mainIdentityRequest === request,
                  main.phoneLink === service, try service?.mainIdentity(for: main) == cached,
                  cached == nil || cached == key, request.live else { throw Failure.stale }
            return key
        } catch {
            // Including a rename with uncertain durability. A new authorized
            // attempt must read disk again. Never undo or disclose the write.
            throw Failure.unavailable
        }
    }
}

struct MainIdentity {
    typealias File = PhonePrivateFile
    typealias Denied = PhonePrivateFile.Unknown

    /// There may be no Link service and no directory digest yet. Remember
    /// the first observed public identity for this running registration so
    /// losing the key in that interval cannot trigger another first write.
    /// A reset of the phone link (a new epoch) starts again.
    final class Registration: @unchecked Sendable {
        private let lock = NSLock()
        private var known: (key: LinkPublicKey, epoch: String)?

        fileprivate func requireMatch(_ key: LinkPublicKey?, epoch: String) throws {
            try lock.withLock {
                if let known, known.epoch == epoch, known.key != key { throw Denied() }
            }
        }

        fileprivate func remember(_ key: LinkPublicKey, epoch: String) {
            lock.withLock { if known?.epoch != epoch { known = (key, epoch) } }
        }
    }

    /// A single in-process admission. The dispatcher must authenticate the
    /// local installation and caller, bind this exact user-initiated create,
    /// and cancel on disconnect. The callback must be a nonblocking, fresh
    /// check safe under the writer locks. It cannot call the manager, read
    /// settings or reacquire any of the transaction's locks.
    final class LocalCreation: @unchecked Sendable {
        private let caller: AssistantLifecycle.Caller
        private let operationID: String
        private let authorized: @Sendable (AssistantLifecycle.Caller, String) -> Bool
        private let lock = NSLock()
        private var claimed = false
        private var cancelled = false

        init(caller: AssistantLifecycle.Caller, operationID: String,
             authorized: @escaping @Sendable (AssistantLifecycle.Caller, String) -> Bool) {
            self.caller = caller
            self.operationID = operationID
            self.authorized = authorized
        }

        func cancel() { lock.withLock { cancelled = true } }

        fileprivate func claim() throws {
            guard case .local(let installation, let principal) = caller,
                  [installation, principal, operationID].allSatisfy({
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  }), !Task.isCancelled else { throw Denied() }
            try lock.withLock {
                guard !claimed, !cancelled else { throw Denied() }
                claimed = true
            }
        }

        fileprivate var live: Bool { !Task.isCancelled && lock.withLock { claimed && !cancelled } }

        fileprivate func check() throws {
            guard live, authorized(caller, operationID), live else { throw Denied() }
        }
    }

    fileprivate enum Admission: Sendable {
        case local(LocalCreation)
        #if os(macOS)
        case hostPrepare(HostLocalCreation.CheckedPrepare)
        #endif

        var request: LocalCreation {
            switch self {
            case .local(let request): return request
            #if os(macOS)
            case .hostPrepare(let prepare): return prepare.request
            #endif
            }
        }

        var requiresEnabledSwitch: Bool {
            switch self {
            case .local: return true
            #if os(macOS)
            case .hostPrepare: return false
            #endif
            }
        }
    }

    fileprivate let owner: DirectoryObservations.Owner
    fileprivate let admission: Admission
    fileprivate let lease: InstanceLease
    fileprivate let image: HostDir.FileIdentity
    fileprivate let cached: LinkPublicKey?
    fileprivate let monitor: Task<Void, Never>?
    fileprivate let media: String

    /// Only this worker can construct the synchronous writer capability.
    struct Commit {
        let stamp: String
        let existing: LinkPublicKey?
        let validate: () throws -> Void
        let remember: (LinkPublicKey) -> Void

        fileprivate init(_ basis: PhonePhysicalStore, _ registration: Registration, epoch: String,
                         validate: @escaping () throws -> Void) {
            stamp = basis.stamp
            existing = basis.key?.publicKey
            self.validate = validate
            remember = { registration.remember($0, epoch: epoch) }
        }
    }

    /// Runs on the generic executor in the calling task. Cancellation and
    /// task-local settings fences survive the hop. No suspension under locks.
    fileprivate func perform() async throws -> LinkPublicKey {
        let request = admission.request
        try request.check()
        try owner.check()
        let paths = AssistantRegistry.Paths.live
        let roots = try Roots()
        let replacement = try File.lock(MemoryReplacementLock.url)
        defer { replacement.release() }
        let upgrade = try FirstAddAdmission(owner: lease, image: image)
        try upgrade.checkRecordedInstallation()
        let identity = try File.lock(paths.identityLock)
        defer { identity.release() }
        let multi = AssistantRegistry.presence() == .present
        var shared = stat()
        if lstat(paths.root.path, &shared) == 0 {
            try File.directory(paths.root)
        } else if multi || errno != ENOENT { throw Denied() }
        let registry = multi ? try File.lock(paths.lock) : nil
        defer { registry?.release() }
        let member = MemberEntry.current
        let settings = PhonePublicIdentity.stored(in: StoragePaths.configRoot)
        let basis = try PhonePhysicalStore.readOwn(settings)
        let existing = basis.key?.publicKey
        try owner.registration.requireMatch(existing, epoch: roots.epoch)
        guard AssistantName.isExact(basis.name), cached == nil || cached == existing,
              basis.enabled == nil || PhoneAppSwitch.parse(basis.enabled) != nil else { throw Denied() }
        let switchStamp: String?
        if existing == nil {
            if admission.requiresEnabledSwitch {
                guard PhoneExperiment.isEnabled(), basis.enabled != "false" else { throw Denied() }
            }
            switchStamp = try checkUnpaired(paths)
        } else { switchStamp = nil }
        // After a reset there is a history, and no key again.
        let first = existing == nil && roots.epoch == PhoneLinkEpoch.none
        let row = try directory(paths, multi: multi, name: basis.name, creating: first)
        return try UpgradeIntentStore.live.withFiles { files in
            let snapshot = try files.snapshot(now: Int(Date().timeIntervalSince1970), prune: false)
            guard snapshot.active == nil, UpgradeAuthority.publication.try() else { throw Denied() }
            defer { UpgradeAuthority.publication.unlock() }
            let commit = Commit(basis, owner.registration, epoch: roots.epoch) {
                try roots.check()
                try upgrade.checkLocks()
                try upgrade.checkRecordedInstallation()
                try files.verify()
                guard case .absent = files.directory.read("pending-wipe"),
                      let generation = try files.read(UpgradeGeneration.self, "generation"), generation.valid,
                      generation.generation == snapshot.epoch.generation, generation.seed == snapshot.epoch.seed,
                      !HostExitPlan.closing,
                      try Self.named(replacement), try Self.named(identity),
                      try registry.map(Self.named) ?? true,
                      try directory(paths, multi: multi, name: basis.name, creating: first) == row
                else { throw Denied() }
                try checkMember(member)
                if existing == nil {
                    if admission.requiresEnabledSwitch {
                        guard PhoneAppSwitch.forced(ProcessInfo.processInfo.environment) != false else { throw Denied() }
                    }
                    guard try checkUnpaired(paths) == switchStamp else { throw Denied() }
                }
                try owner.check()
                try request.check()
            }
            return try KeychainHelper.mainIdentity(commit)
        }
    }

    private func checkMember(_ member: MemberLease?) throws {
        guard MemberEntry.current === member else { throw Denied() }
        if CoordinationMode.active {
            guard let member, let monitor, !monitor.isCancelled,
                  member.directory == MemberLeases.defaultDirectory(),
                  member.sidecar.role == "assistant", !member.sidecar.coordinator, !member.sidecar.recovery,
                  member.sidecar.profile == AssistantProfile.defaultName,
                  ["daemon", "chat"].contains(member.sidecar.sessionKind),
                  try File.info(member.lockURL) != nil, try File.info(member.sidecarURL) != nil,
                  member.verifiesCurrentProcess() else { throw Denied() }
        } else if member != nil || monitor != nil { throw Denied() }
    }

    private func directory(_ paths: AssistantRegistry.Paths, multi: Bool, name: String, creating: Bool) throws -> String {
        guard AssistantRegistry.presence(paths) == (multi ? .present : .absent),
              let info = try File.info(multi ? paths.registry : paths.firstAssistant) else { throw Denied() }
        var doc: AssistantRegistry.Document
        if multi {
            guard let saved = try AssistantRegistry.read(paths) else { throw Denied() }
            doc = saved
            try MachineDirectory.assign(&doc)
        } else {
            doc = try MachineDirectory.solo(paths, name: name, initialize: false)
        }
        let roster = try MachineDirectory.roster(doc)
        // Names, characters and assistants from the menu or Telegram need no
        // key. A digest or a receipt shows there was one.
        let keyless = doc.lifecycle == nil && doc.directory?.digest.isEmpty == true
        guard roster.members.first?.name.utf8.elementsEqual(name.utf8) == true, !creating || keyless else { throw Denied() }
        return PhonePublicIdentity.fileStamp(info)
    }

    private func checkUnpaired(_ paths: AssistantRegistry.Paths) throws -> String? {
        let reset = try PhonePhysicalStore.lastReset(in: StoragePaths.dataRoot, also: [
            PhoneMainMembership.lockName, PhoneBlobs.hostsFileName, PhoneDelivery.pushOverrideFileName, media])
        // The assistants stay after a reset, and so does what is known about their changes.
        for name in [PhoneOperationStore.folder, PhoneOperationStore.mutex, "assistant-operations"] where reset == nil {
            guard try File.info(paths.machine.appendingPathComponent(name)) == nil else { throw Denied() }
        }
        // Saving Off writes a revocation epoch even before the first pairing,
        // and On leaves it there. Pin that private file through the rename.
        guard let info = try File.info(PhoneGrantEpoch.url) else { return nil }
        let stamp = PhonePublicIdentity.fileStamp(info)
        guard let data = try File.read(PhoneGrantEpoch.url, limit: 32),
              let value = String(data: data, encoding: .utf8), UpgradeGeneration.hex(value),
              try File.info(PhoneGrantEpoch.url).map(PhonePublicIdentity.fileStamp) == stamp else { throw Denied() }
        return stamp + ":" + value
    }

    static func named(_ lock: ProfileFileLock) throws -> Bool {
        var held = stat()
        guard fstat(lock.fd, &held) == 0, let named = try File.info(URL(fileURLWithPath: lock.path))
        else { return false }
        return HostDir.FileIdentity(held) == HostDir.FileIdentity(named)
    }

    private struct Roots: Equatable {
        let folders: [HostDir.FileIdentity]
        let replacement: String
        let epoch: String
        let secretsLock: HostDir.FileIdentity

        init() throws {
            let config = StoragePaths.configRoot
            let data = StoragePaths.dataRoot
            guard config.path == StoragePaths.resolveConfigRoot().path, data.path == StoragePaths.resolveDataRoot().path,
                  UpgradeIntentStore.live.sameDataRoot else { throw Denied() }
            folders = try [config, data].map(File.directory)
                + [MachinePaths.machineDir(), data.appendingPathComponent("upgrade")].map(File.inner)
            guard let lock = try File.info(config.appendingPathComponent("secrets.lock")) else { throw Denied() }
            secretsLock = HostDir.FileIdentity(lock)
            replacement = try DirectoryIdentity.replacement(data)
            epoch = try File.epoch(data)
        }

        func check() throws {
            guard try Roots() == self else { throw Denied() }
        }
    }
}
