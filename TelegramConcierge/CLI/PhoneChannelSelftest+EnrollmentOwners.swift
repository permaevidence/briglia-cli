import ArgumentParser
import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

extension PhoneChannelSelftest {
    // Both genuine owner socket paths must fit sockaddr_un, even on a
    // machine with a long TMPDIR. Keep this installation in its own child.
    static func reexecManagerEnrollment(stopAfter: String?) throws {
        let fm = FileManager.default
        let root = try SelftestOwnerImage.phoneRoot()
        let domain = linkName + "-" + UUID().uuidString.prefix(8).lowercased()
        defer {
            try? fm.removeItem(at: root)
            TestPrefsDomains.purge(domain)
            TestPrefsDomains.finalSweep()
        }
        let ended = try runChild(only: ["manager-enrollment"], stopAfter: stopAfter, phone: true, root: root, domain: domain)
        if ended.status != 0 || ended.signalled { throw ExitCode(1) }
    }

    @MainActor static func managerEnrollment(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        var phase: StaticString = "scratch layout"
        do {
            let home = UpgradeService.installDir
            let process = ProcessInfo.processInfo
            let scratch = home.appendingPathComponent("home").path
            guard adaCLIVersion.hasSuffix("-dev"), process.processName.hasPrefix(linkName),
                  home.lastPathComponent.hasPrefix(rootPrefix),
                  process.environment["HOME"] == scratch, process.environment["CFFIXED_USER_HOME"] == scratch,
                  process.environment["XDG_CONFIG_HOME"] == scratch + "/.config",
                  process.environment["XDG_DATA_HOME"] == scratch + "/.local/share",
                  home.deletingLastPathComponent().path == (try SelftestOwnerImage.phoneParent()).path,
                  [StoragePaths.configRoot, StoragePaths.dataRoot, MachinePaths.defaultDataRoot(),
                   MachinePaths.defaultConfigRoot(), MachinePaths.sharedRoot(), AssistantProfile.extraDataRoot("work"),
                   AssistantProfile.extraConfigRoot("work")].allSatisfy({
                      $0.resolvingSymlinksInPath().path.hasPrefix(home.path + "/home/")
                  }), PhoneExperiment.forcedOn() else { throw PhonePrivateFile.Unknown() }
            _ = try PhoneOperationStore.openRoot(home)
            if AssistantProfile.isDefault {
                guard process.environment["BRIGLIA_RELEASE_TRUST_FILE"] ==
                    home.appendingPathComponent("enrollment-trust/release_trust.json").path else {
                    throw PhonePrivateFile.Unknown()
                }
            }
            phase = "publication and owner leases"
            try StoragePaths.ensureRootsChecked()
            guard SoloPublication.enter() else { throw PhonePrivateFile.Unknown() }
            let lease = try InstanceLease.acquire(label: "daemon").get()
            defer { lease.release() }
            let folder = AssistantProfile.isDefault ? MemberLeases.defaultDirectory() :
                MemberLeases.extraDirectory("work", generation: ManagerEnrollmentLab.generation)
            let member = try MemberLease.create(in: folder, role: "assistant", sessionKind: "daemon",
                                                profile: AssistantProfile.selectedName)
            MemberEntry.setTestMember(member)
            defer { MemberEntry.setTestMember(nil); member.release() }
            try SelftestOwnerImage.verifySidecar(member)
            phase = "loopback relays"
            let world = ChannelWorld(log, group, tick: 3_600_000, ownerRoot: StoragePaths.dataRoot)
            await world.startRelays()
            guard !world.addresses.isEmpty else { throw PhonePrivateFile.Unknown() }
            do {
                if AssistantProfile.isExtra {
                    phase = "extra owner"
                    try await enrollmentExtra(world)
                } else {
                    phase = "main manager"
                    HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
                    defer { HostContext.setForTesting(nil) }
                    let lab = try ManagerEnrollmentLab(world, lease)
                    do { try await lab.run() }
                    catch { log.check("ME main exchange completed", false, String(describing: lab.phase)) }
                    await lab.finish()
                }
            } catch { log.check("ME owner setup completed", false, phase.description) }
            // The installation owns these roots until both leases end.
            world.store.release()
            for phone in world.phones { await phone.simulator.stop() }
            await world.service.stop()
            for server in world.servers { await server.stop() }
        } catch { log.check("ME isolated installation and leases", false, phase.description) }
    }

    // In the selected extra process use the laboratory's loopback transport
    // and key-store adapter. Back the adapter with the real physical CAS
    // so the owner's directory evidence changes on first issuance.
    @MainActor private static func enrollmentExtra(_ world: ChannelWorld) async throws {
        typealias File = PhonePrivateFile
        let owners = try PhoneEnrollmentOwners.live(profile: "work", generation: ManagerEnrollmentLab.generation, main: false)
        let identity = PhonePublicIdentity.stored(in: StoragePaths.configRoot)
        let store = StoragePaths.configRoot.appendingPathComponent("secrets.json")
        guard try File.info(store) == nil else { throw File.Unknown() }
        try File.write(try JSONEncoder().encode([KeychainHelper.assistantNameKey: "Work"]), store)
        try File.lock(StoragePaths.configRoot.appendingPathComponent("secrets.lock"), create: true).release()
        DirectoryIdentity.refresh()
        let keys = PhoneLinkKeyStore(load: {
            do {
                guard let key = try PhonePhysicalStore.readOwn(identity).key else { return .absent }
                return .value(key)
            }
            catch { return .unreadable }
        }, save: { key in
            try KeychainHelper.installFirstPhoneKey(LinkHex.encode(key.secretBytes()), stamp: identity.stamp()) {
                InstanceLease.verifiedLocalOwner && MemberEntry.current?.verifiesCurrentProcess() == true
            }
        })
        var config = world.configured()
        config.extraMembership = PhoneExtraMembership(main: .live, root: world.directory, profile: "work",
                                                      identity: identity, config: nil)
        world.service = PhoneLinkService(disk: world.disk, keys: keys, loop: world.group.next(), clock: world.clock,
                                        configuration: config, carriers: world.store)
        world.service.start()
        let listener = AppChatSocketServer()
        try listener.startForEnrollmentTesting(.init(owners: owners, service: world.service, defaults: world.addresses),
                                                path: owners.extra.socket.path)
        defer { listener.stop() }
        let end = UpgradeService.installDir.appendingPathComponent("end-extra")
        var sent = false
        guard await transportEventually(90, {
            if !sent, world.store.saveCalls["inherited"] == 1,
               let phone = world.service.pairedPhones()?.first, phone.association != nil {
                sent = world.service.post("inherited reply", only: phone.key) == .taken
            }
            return FileManager.default.fileExists(atPath: end.path)
        }) else { throw File.Unknown() }
        world.log.check("ME extra accepted the inherited message once", sent && world.store.saveCalls["inherited"] == 1)
    }
}

@MainActor
final class ManagerEnrollmentLab {
    typealias File = PhonePrivateFile
    static let generation = "00000000-0000-4000-8000-000000000022"
    let world: ChannelWorld
    let manager: ConversationManager
    let computer: LinkPublicKey
    let operations: PhoneOperationGuard
    typealias Checkpoint = @Sendable (PhoneOperationStore.Phase) throws -> Void
    typealias Opened = @MainActor (PhoneOperationGuard) async throws -> Checkpoint
    var beforeOpen: (@MainActor (PhoneOperationRequest, PhoneDiscovery.Admission) throws -> Opened)?
    let listener = AppChatSocketServer()
    let child = Process()
    private var childStarted = false
    var phase = "main pairing and discovery"
    var log: TransportLog { world.log }
    var service: PhoneLinkService { world.service }
    var serial = 0

    init(_ world: ChannelWorld, _ lease: InstanceLease) throws {
        self.world = world
        ConversationManager.phoneLinkConfigurationForTesting = world.configured()
        let main = ConversationManager()
        manager = main
        guard main.phoneLink == nil else { throw File.Unknown() }
        let key = try LinkSecretKey(bytes: Array(repeating: 3, count: 32))
        computer = key.publicKey
        operations = PhoneOperationGuard(computer: computer, store: PhoneOperationStore(root: world.directory))
        try KeychainHelper.saveBatch([KeychainHelper.assistantNameKey: "First",
                                      KeychainHelper.phoneLinkKeyKey: LinkHex.encode(key.secretBytes())])
        world.keys.put(key)
        world.adjust = { $0.mainMembership = .live }
        main.runMode = .full
        main.isPolling = true
        main.startupRecoveryDone = true
        main.activateUpgradeWorker(lease, kind: "daemon")
        SettingsClient.inProcessWriter = main.settingsWriter
        SettingsSupersede.install()
    }

    func attach() async {
        await world.restart()
        manager.phoneLink = service
        manager.channels[.phone] = service
    }

    func startExtra() async throws {
        phase = "extra profile preparation"
        let profile = "work"
        let sockets = [AppChatSocketServer.socketURL, AssistantProfile.extraDataRoot(profile).appendingPathComponent("app-chat.sock")]
        guard sockets.allSatisfy({ $0.path.utf8CString.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) })
        else { throw File.Unknown() }
        let home = UpgradeService.installDir.appendingPathComponent("work-files")
        let meta = AssistantProfile.Metadata(version: 1, name: profile, displayName: "Work", createdAt: Date(),
                                             homeFolder: home.path, template: nil)
        var files = ProfileProvisioning.ProvisionalFiles(profile)
        try files.prepare(AssistantProfile.encodeMetadata(meta), home: home)
        phase = "extra roster publication"
        try AssistantRegistry.withLock(.live) { doc in
            guard doc == nil else { throw File.Unknown() }
            var roster = try MachineDirectory.solo(.live, name: "First", initialize: false)
            var row = AssistantRegistry.newRecord(name: profile, displayName: "Work", generation: Self.generation)
            row.character = try MachineDirectory.available(nil, in: roster).rawValue
            roster.records.append(row)
            try roster.directory?.advance()
            doc = roster
        }
        PhoneMainMembership.live.refresh(key: computer)
        phase = "main listener"
        listener.start(manager: manager)
        guard FileManager.default.fileExists(atPath: AppChatSocketServer.socketURL.path) else { throw File.Unknown() }
        phase = "extra launch"
        child.executableURL = UpgradeService.executableURL
        child.arguments = ["--profile", profile, "__phone-channel-selftest", "--child", "--only", "manager-enrollment"]
        var environment = ProcessInfo.processInfo.environment
        environment[AssistantProfile.experimentalKey] = "1"
        environment.removeValue(forKey: AssistantProfile.environmentKey)
        child.environment = environment
        try child.run()
        childStarted = true
        phase = "owner configuration"
        let owners = try PhoneEnrollmentOwners.live(profile: profile, generation: Self.generation, main: true)
        phase = "extra listener readiness"
        guard await transportEventually(15, {
            !self.child.isRunning || FileManager.default.fileExists(atPath: owners.extra.socket.path)
        }), child.isRunning else { throw File.Unknown() }
        phase = "live owner inspection"
        _ = try owners.inspect()
        phase = "two-owner discovery"
    }

    func finish() async {
        world.store.operationHandler = nil
        world.store.release()
        if childStarted {
            try? File.write(Data([1]), UpgradeService.installDir.appendingPathComponent("end-extra"))
            let ended = await transportEventually(10) { !self.child.isRunning }
            if !ended { child.terminate() }
            child.waitUntilExit()
            log.check("ME extra owner completed", ended && child.terminationStatus == 0)
        }
        listener.stop()
        manager.isPolling = false
        manager.sealUpgradeWork(exiting: false)
        SettingsSupersede.uninstall()
        SettingsClient.inProcessWriter = nil
        ConversationManager.phoneLinkConfigurationForTesting = nil
    }
}
