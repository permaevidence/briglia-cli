import Foundation
#if os(macOS) && SWIFT_PACKAGE
import BrigliaLink
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension ExtrasRunner {
    struct Ticket: Codable, Equatable {
        let scope: String
        let runner: String
        let mainGeneration: String
        let profile: String
        let generation: String
        let id: String
        var reservation: String? = nil

        func seal(_ launch: Launch) -> String {
            launch.proof("reserve/\(runner)/\(id)/\(profile)/\(generation)")
        }

        /// A hosted starter gives a worker only its own stop capability.
        /// A standalone launch uses its unique ticket for local shutdown.
        func grant(_ launch: Launch?) -> Grant {
            let key = launch?.proof("worker/\(runner)/\(id)/\(profile)/\(generation)") ?? id
            return Grant(ticket: self, authorization: key)
        }

        func matches(_ doc: AssistantRegistry.Document) -> Bool {
            guard AssistantProfile.isUsableExtraName(profile),
                  doc.record(AssistantProfile.defaultName)?.generation == mainGeneration,
                  let r = doc.record(profile), r.generation == generation else { return false }
            return r.state == "active"
        }
    }

    struct Grant: Codable {
        let ticket: Ticket
        let authorization: String
        var binding: Binding? = nil

        func stopProof(instance: String, counter: Int?) -> String {
            guard let counter else { return authorization }
            return authenticate(authorization, "stop/\(instance)/\(counter)")
        }
    }

    struct Worker: Codable, Equatable {
        let pid: Int32
        let start: String
        let instance: String
        var lease: String?
        var incarnation: String?
        var proof = ""

        func signature(_ grant: Grant) -> String {
            authenticate(grant.authorization, "claim/\(pid)/\(start)/\(instance)/\(lease ?? "")/\(incarnation ?? "")")
        }

        /// Absence of a readable stamp alone is never evidence of exit.
        var gone: Bool {
            if let current = ProcessIdentity.startTime(pid), current != start { return true }
            if getpgid(pid) == -1 { return errno == ESRCH }
            #if os(Linux)
            // An orphaned zombie may wait for init in a container.
            guard let line = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
                  let end = line.lastIndex(of: ")") else { return false }
            return line[line.index(after: end)...].hasPrefix(" Z ")
            #else
            return false
            #endif
        }

        func enrolled(_ ticket: Ticket, paths: AssistantRegistry.Paths) -> Bool {
            guard let lease, let incarnation, ProcessIdentity.startTime(pid) == start else { return false }
            let directory = paths.root.appendingPathComponent("members/\(ticket.profile)/\(ticket.generation)")
            let users = MemberLeases.users(directory, assistantsOnly: true)
            guard let entry = users.first(where: { $0.uuid == lease }), entry.probe == .live,
                  let s = entry.sidecar, s.profile == ticket.profile, s.sessionKind == "daemon",
                  s.incarnation == incarnation, s.pid == pid, s.processStartTime == start else { return false }
            let root = AssistantProfile.extraDataRoot(ticket.profile)
            return UnleasedInstances.probe(root) == .held && UnleasedInstances.holderPid(root) == pid
        }
    }

    struct Slot: Codable, Equatable {
        let ticket: Ticket
        var worker: Worker?
        var stopAuthorization: String?
        var stopCounter: Int?
        /// The stop waits until this assistant has finished its task.
        var whenIdle: Bool?
        var stop: Bool { stopAuthorization != nil }
        var cleanExit = false
    }

    typealias Slots = [String: Slot]
    static let ledger = "extras-workers.json"

    static func workers(in dir: HostDir) throws -> Slots? {
        guard let slots = try read(Slots.self, ledger, in: dir) else { return nil }
        guard slots.allSatisfy({ name, slot in
            let t = slot.ticket
            return name == t.profile && AssistantProfile.isUsableExtraName(name)
                && HostContext.isInstanceID(t.id) && HostContext.isInstanceID(t.runner)
                && UUID(uuidString: t.generation) != nil && UUID(uuidString: t.mainGeneration) != nil
                && (slot.worker.map { $0.pid > 1 && !$0.start.isEmpty && HostContext.isInstanceID($0.instance) } ?? true)
        }) else { throw Failure.unavailable }
        return slots
    }

    /// A look shares the ledger's lock, a change takes it alone. Busy says
    /// only that somebody else has it now, never anything about a worker.
    static func lockWorkers(_ dir: HostDir, wait: Double, shared: Bool = false) throws -> ProfileFileLock {
        switch dir.lockOutcome("extras-workers.lock", waitSeconds: wait, create: true, shared: shared) {
        case .acquired(let lock): return lock
        case .busy: throw Failure.busy
        case .failed: throw Failure.unavailable
        }
    }

    /// Reserve before spawn. The final session leader claims the ticket
    /// before member entry. A new runner can cancel an unclaimed ticket
    /// under the same lock, even if the old trampoline is still starting.
    static func edit<T>(_ dir: HostDir, initialize: Bool = false, wait: Double = 2,
                        _ body: (inout Slots) throws -> T) throws -> T {
        let lock = try lockWorkers(dir, wait: wait)
        defer { lock.release() }
        let stored = try workers(in: dir)
        if stored == nil {
            guard initialize, case .absent = dir.read(address) else { throw Failure.unavailable }
        }
        var slots = stored ?? [:]
        let result = try body(&slots)
        guard dir.stillNamed() else { throw Failure.stale }
        if stored != slots { try dir.replace(ledger, with: JSONEncoder().encode(slots)) }
        return result
    }
}

/// A worker never accepts a pid, executable, path or signal from its
/// runner. It checks its own launch, instance, generation and live lease
/// and takes the ordinary confirmed quit path, including settings drain.
enum ExtrasWorker {
    typealias Runner = ExtrasRunner
    nonisolated(unsafe) private static var current: Runner.Grant?

    static func enter() {
        guard let raw = ProcessInfo.processInfo.environment[Runner.workerKey] else { return }
        unsetenv(Runner.workerKey)
        do {
            let grant = try JSONDecoder().decode(Runner.Grant.self, from: Data(raw.utf8))
            let ticket = grant.ticket
            guard HostContext.ownerKind == .supervised, AssistantProfile.isExtra,
                  AssistantProfile.selectedName == ticket.profile,
                  let start = ProcessIdentity.startTime(getpid()) else { throw Runner.Failure.stale }
            let dir = try Runner.directory(.live)
            try Runner.edit(dir) { slots in
                guard var slot = slots[ticket.profile], slot.ticket == ticket,
                      grant.binding?.allowsWorker(running: true, reexec: HostContext.image > 1) != false,
                      let doc = Runner.registry(.live), ticket.matches(doc),
                      doc.record(ticket.profile)?.autostart == true else { throw Runner.Failure.stale }
                var me = Runner.Worker(pid: getpid(), start: start, instance: HostContext.instanceID)
                if let old = slot.worker {
                    guard old.pid == me.pid, old.start == me.start, old.instance == me.instance,
                          HostContext.image > 1 else { throw Runner.Failure.stale }
                }
                me.proof = me.signature(grant)
                slot.worker = me
                slots[ticket.profile] = slot
            }
            current = grant
        } catch { fail("The assistant launch is no longer current.", error) }
    }

    /// Code 75 asks the supervisor to try again shortly. A busy ledger is
    /// not a crash of this assistant.
    static func exitCode(_ error: Error) -> Int32 { (error as? Runner.Failure) == .busy ? 75 : 2 }

    private static func fail(_ message: String, _ error: Error) -> Never {
        MemberEntry.fail(message, code: exitCode(error))
    }

    static func prepareForReexec() {
        guard let grant = current, let data = try? JSONEncoder().encode(grant) else { return }
        setenv(Runner.workerKey, String(decoding: data, as: UTF8.self), 1)
    }

    static func checkAdmission() {
        guard let t = current?.ticket else { return }
        guard MemberEntry.generation == t.generation, let doc = Runner.registry(.live),
              current?.binding?.allowsWorker(running: true, reexec: HostContext.image > 1) != false,
              t.matches(doc), doc.record(t.profile)?.autostart == true else {
            MemberEntry.fail("This assistant changed or was disabled during startup.")
        }
    }

    @MainActor static func ready(_ manager: ConversationManager) {
        guard let grant = current else { return }
        let t = grant.ticket
        checkAdmission()
        guard let member = MemberEntry.current, member.held, InstanceLease.isHeldInThisProcess,
              let dir = try? Runner.directory(.live) else { MemberEntry.fail("Cannot confirm the assistant launch.") }
        do {
            try Runner.edit(dir) { slots in
                guard var slot = slots[t.profile], slot.ticket == t, var worker = slot.worker,
                      worker.instance == HostContext.instanceID else { throw Runner.Failure.stale }
                worker.lease = member.uuid
                worker.incarnation = member.sidecar.incarnation
                worker.proof = worker.signature(grant)
                slot.worker = worker
                slots[t.profile] = slot
            }
        } catch { fail("Cannot publish the assistant launch.", error) }

        #if os(macOS) && SWIFT_PACKAGE
        if grant.binding != nil {
            pickerManager = manager
            pickerImage = FirstAddAdmission.executableIdentity
            pickerState = HostContext.directoryLaunch?.state
        }
        #endif

        Task { @MainActor [weak manager] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let manager, !HostQuit.shared.accepted, !HostQuit.shared.sealed else { return }
                guard let slots = try? Runner.read(Runner.Slots.self, Runner.ledger, in: dir),
                      let slot = slots[t.profile], slot.ticket == t,
                      slot.stopAuthorization == grant.stopProof(instance: HostContext.instanceID, counter: slot.stopCounter),
                      let worker = slot.worker, worker.instance == HostContext.instanceID, worker.proof == worker.signature(grant),
                      worker.lease == member.uuid, member.held, InstanceLease.isHeldInThisProcess,
                      grant.binding == nil || (member.verifiesCurrentProcess() && InstanceLease.verifiedLocalOwner),
                      MemberEntry.generation == t.generation, let doc = Runner.registry(.live), t.matches(doc),
                      !manager.admissionPaused,
                      UpgradeBarrier.current()?.isActive != true else { continue }
                // No worker ledger lock is held here. Serialize the final
                // decision with a newer On. A supervised quit never writes
                // the default's intent.
                let intentLock: ProfileFileLock?
                if let binding = grant.binding {
                    let host = UpgradeIntentStore.live.root.appendingPathComponent("host")
                    guard let folder = try? UpgradeFiles.folder(host, create: false),
                          let lock = try? Runner.Admission.lock("intent.lock", in: folder, create: false),
                          (try? Runner.Binding.identity(lock.fd)) == binding.intentLock,
                          binding.allowsWorker(running: false, stoppedAt: slot.stopCounter),
                          lock.verifyName() else { continue }
                    intentLock = lock
                } else { intentLock = nil }
                defer { intentLock?.release() }
                let last = HostQuit.shared.latest?.seq ?? 0
                guard last < Int64.max else { continue }
                let request = HostQuit.Request(attempt: t.id, seq: last + 1, instanceID: worker.instance,
                                               stop: true, confirmed: slot.whenIdle != true)
                if HostQuit.shared.quit(request, on: .live(manager)) == .accepted {
                    HostQuit.shared.carryOut(manager: manager) {}
                    return
                }
            }
        }
    }

    static func finished() {
        guard let t = current?.ticket, let dir = try? Runner.directory(.live) else { return }
        try? Runner.edit(dir) { slots in
            if slots[t.profile]?.ticket == t { slots[t.profile]?.cleanExit = true }
        }
    }
}

#if os(macOS) && SWIFT_PACKAGE
extension ExtrasWorker {
    @MainActor private static weak var pickerManager: ConversationManager?
    @MainActor private static var pickerImage: HostDir.FileIdentity?
    @MainActor private static var pickerState: HostContext.State?

    @MainActor static func ownsPicker(_ manager: ConversationManager, _ image: HostDir.FileIdentity) -> Bool {
        guard let pickerState, pickerLaunch(pickerState) else { return false }
        return pickerManager === manager && pickerImage == image && manager.upgradeOwner == nil &&
            manager.appFolder.path == StoragePaths.dataRoot.path && !SettingsSupersede.maintenanceWrite
    }

    /// The app's runner started this assistant, not Briglia's own.
    static var underApp: Bool { current?.binding != nil }

    static func pickerLaunch(_ launch: HostContext.State) -> Bool {
        guard let (state, hosted) = HostContext.directoryLaunch, !hosted, state.supervised, state.headless,
              state.hostValue == nil, !state.inherited, state.instanceID == launch.instanceID,
              state.image == launch.image, AssistantProfile.isExtra,
              let grant = current, grant.binding != nil, grant.ticket.profile == AssistantProfile.selectedName,
              grant.ticket.generation == MemberEntry.generation else { return false }
        return true
    }

    // The launcher capability stays private. Compare the exact reservation
    // admitted at entry and the signed claim published by ready(). The
    // runner may be a later one: it takes a living assistant over with this
    // claim unchanged, and gives its address only after it has checked it.
    private static func pickerClaim(_ grant: Runner.Grant, slot: Runner.Slot, endpoint: Runner.Endpoint,
                                    member: MemberLease, doc: AssistantRegistry.Document) -> Bool {
        let t = grant.ticket
        guard let binding = grant.binding, binding.generation == t.mainGeneration,
              t.profile == AssistantProfile.selectedName, t.generation == MemberEntry.generation,
              t.matches(doc), doc.record(t.profile)?.autostart == true,
              let reservation = t.reservation, reservation.utf8.count == 64, LinkHex.decode(reservation) != nil,
              grant.authorization.utf8.count == 64, LinkHex.decode(grant.authorization) != nil,
              t.scope.utf8.count == 64, LinkHex.decode(t.scope) != nil,
              endpoint.scope == t.scope,
              let origin = endpoint.origin, HostContext.isInstanceID(origin),
              slot.ticket == t, !slot.stop, slot.stopCounter == nil, !slot.cleanExit,
              let worker = slot.worker, worker.pid == getpid(), worker.start == member.sidecar.processStartTime,
              worker.instance == HostContext.instanceID, worker.lease == member.uuid,
              worker.incarnation == member.sidecar.incarnation, worker.proof == worker.signature(grant),
              member.sidecar.profile == t.profile, member.sidecar.sessionKind == "daemon",
              member.sidecar.role == "assistant", !member.sidecar.coordinator, !member.sidecar.recovery
        else { return false }
        return true
    }

    // Off actor, once before the request (or idle apply) and independently
    // on the socket write queue. No reader survives either sample.
    static func pickerEvidence() throws -> HostLocalPicker.Evidence {
        typealias Evidence = HostLocalPicker.Evidence
        typealias File = PhonePrivateFile
        guard let grant = current, let binding = grant.binding,
              let member = MemberEntry.current, let (launch, _) = HostContext.directoryLaunch,
              pickerLaunch(launch), SoloPublication.admitted, UpgradeWork.shared.participating
        else { throw Runner.Failure.stale }
        let t = grant.ticket
        let paths = AssistantRegistry.Paths.live
        let homes = try PhoneEnrollmentOwners.live(profile: t.profile, generation: t.generation, main: false)
        let main = PhoneMainMembership.live
        let upgrade = UpgradeBarrier.Paths.live
        let updates = main.root.appendingPathComponent("upgrade")
        let mirror = homes.extra.config.appendingPathComponent(DirectoryIdentity.fileName)
        let local = PhonePublicIdentity.stored(in: homes.extra.config)
        let roots = [homes.extra.config, homes.extra.data, homes.main.config, homes.main.data, paths.root]
        let ids = try roots.map(PhonePickerAuthority.directoryID)
        let files = [paths.registry, paths.lock, paths.root.appendingPathComponent(Runner.ledger),
                     paths.root.appendingPathComponent(Runner.address), paths.root.appendingPathComponent(Runner.lockName),
                     member.lockURL, member.sidecarURL, InstanceLease.lockURL, SoloPublication.path,
                     main.root.appendingPathComponent("host/intent.json"), main.root.appendingPathComponent("host/intent.lock"),
                     upgrade.barrier, upgrade.journal, upgrade.installed, updates.appendingPathComponent("intents"),
                     updates.appendingPathComponent("generation"), updates.appendingPathComponent("pending-wipe"),
                     ReplacementEpoch.url, PhoneLinkEpoch.url(homes.extra.data), ExtraBacklogWipe.marker,
                     homes.extra.config.appendingPathComponent("secrets.lock"), AssistantProfile.metadataURL(t.profile)]
        var stamps: [URL: String] = [:]
        for file in files { stamps[file] = try Evidence.stamp(file) }
        let mirrorStamp = try Evidence.stamp(mirror)
        let dir = try Runner.directory(paths)
        guard try File.info(paths.registry) != nil, try File.info(paths.lock) != nil,
              ProviderAccounts.distinctFromMain(homes.extra.config) else { throw Runner.Failure.stale }
        // During an update, and from a runner's end until the next one has
        // taken this assistant over, the app can only try again.
        guard UpgradeBarrier.current()?.isActive != true, case .absent = UpgradeBarrier.journal(),
              case .value(let view) = UpgradeIntentStore.live.read(now: Int(Date().timeIntervalSince1970)),
              view.active == nil, let endpoint = try Runner.read(Runner.Endpoint.self, Runner.address, in: dir),
              endpoint.live(in: dir) else { throw Runner.Failure.busy }
        guard binding.allowsWorker(running: true), let slot = try Runner.workers(in: dir)?[t.profile]
        else { throw Runner.Failure.stale }
        switch UpgradeBarrier.recordOfRunning(upgrade) {
        case .absent: break
        case .value(let disk) where disk.sequence == ReleaseSequence.compiled && disk.version == adaCLIVersion &&
            disk.executable == UpgradeService.executableURL.path: break
        default: throw Runner.Failure.stale
        }
        var doc = try Runner.checkedRegistry(dir)
        guard doc.directory != nil, try AssistantRegistry.read(paths) == doc,
              pickerClaim(grant, slot: slot, endpoint: endpoint, member: member, doc: doc)
        else { throw Runner.Failure.stale }
        try MachineDirectory.assign(&doc)
        let roster = try MachineDirectory.roster(doc)
        guard StoragePaths.dataRoot == homes.extra.data, StoragePaths.configRoot == homes.extra.config,
              member.directory == homes.extra.members, member.verifiesCurrentProcess(), InstanceLease.verifiedLocalOwner,
              slot.worker?.enrolled(t, paths: paths) == true, let record = doc.record(t.profile),
              try Runner.occupants(record).map(\.uuid) == [member.uuid],
              try File.read(InstanceLease.lockURL, limit: 128) == Data("\(getpid()) daemon\n".utf8),
              let row = roster.members.first(where: { $0.id == t.profile }),
              AssistantProfile.readMetadata(t.profile)?.displayName.utf8.elementsEqual(row.name.utf8) == true,
              try File.info(ExtraBacklogWipe.marker) == nil,
              try File.info(SettingsPendingStore.url) == nil || File.info(SettingsPendingStore.lockURL) != nil
        else { throw Runner.Failure.stale }

        // Only a public projection of the first assistant's phone key and
        // reset epoch can identify this computer. That key is read only to
        // compare it, when its settings were saved after the projection.
        let publication = try WorkerPickerPublic.read(generation: t.mainGeneration)
        for (file, stamp) in publication.stamps {
            guard stamps[file] == nil || stamps[file] == stamp else { throw Runner.Failure.stale }
            stamps[file] = stamp
        }
        let computer = publication.computer
        let identity = DirectoryIdentity(profile: t.profile, generation: t.generation, main: t.mainGeneration, name: row.name)
        let pending = try SettingsPendingStore.read()
        guard pending.attempts.isEmpty, pending.slots["ai"]?.active == nil else { throw Runner.Failure.stale }
        var readers: [ProfileFileLock] = []
        defer { for reader in readers { reader.release() } }
        let key = try identity.resolve(holding: &readers)
        let physical = try PhonePhysicalStore.readOwn(local)
        guard physical.key?.publicKey == key, key != computer, physical.name.utf8.elementsEqual(row.name.utf8)
        else { throw Runner.Failure.stale }
        let target = try AssistantIdentity(id: t.profile, generation: t.generation, key: key)
        let scope = PickerService.Scope(computer: computer, target: target)
        let result = Evidence(scope: scope, member: member, stamps: stamps,
                              settings: physical.stamp, mirror: (mirror, mirrorStamp)) {
            InstanceLease.isHeldInThisProcess && ProcessIdentity.startTime(endpoint.pid) == endpoint.start &&
                SupervisorScan.holds(endpoint.pid, endpoint.file) == true &&
                publication.primaryRunning &&
                (try? roots.map(PhonePickerAuthority.directoryID)) == ids
        }
        guard result.current, result.sameSettings, dir.stillNamed() else { throw Runner.Failure.stale }
        return result
    }
}
#endif
