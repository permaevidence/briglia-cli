import ArgumentParser
import BrigliaLink
import Foundation
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A phone's changes to the assistants of a computer, over real files, the
/// real private-folder children and a loopback relay. First a chain of
/// processes that are killed inside a change: each one finds what the last
/// one left behind, as after a crash. Then one running first assistant with
/// two phones, while its status is asked for all the time.
extension PhoneChannelSelftest {
    static let assistantChangesGroup = "phone-assistant-changes"
    static let assistantChangesStepKey = "BRIGLIA_SELFTEST_CHANGES_STEP"

    static func reexecAssistantChanges(stopAfter: String?) throws {
        try withCrashChain(assistantChangesGroup, code: "AC0", kills: ChangeCrash.all.count) { root, domain in
            try? FileManager.default.removeItem(at: root.appendingPathComponent(domain))
            try FileManager.default.removeItem(at: root.appendingPathComponent("home"))
            let ended = try runChild(only: [assistantChangesGroup], stopAfter: stopAfter, phone: true, root: root, domain: domain)
            if ended.status != 0 || ended.signalled { throw ExitCode(1) }
        }
    }

    /// One process after the other over one scratch home: `kills` that end
    /// inside a change, then one that ends by itself.
    static func withCrashChain(_ group: String, code: String, kills: Int, then: (URL, String) throws -> Void = { _, _ in }) throws {
        let fm = FileManager.default
        let root = try SelftestOwnerImage.phoneRoot()
        let domain = linkName + "-" + UUID().uuidString.prefix(8).lowercased()
        let image = root.appendingPathComponent(domain)
        defer {
            try? fm.removeItem(at: root)
            TestPrefsDomains.purge(domain)
            TestPrefsDomains.finalSweep()
        }
        for step in 1...kills + 1 {
            try? fm.removeItem(at: image)
            let ended = try runChild(only: [group], stopAfter: nil, phone: true, root: root, domain: domain,
                                     adding: [assistantChangesStepKey: String(step)])
            let last = step > kills
            guard last ? ended.status == 0 && !ended.signalled : ended.signalled && ended.status == SIGKILL else {
                print("✖ \(code) process \(step) of the crash chain ended as planned (status \(ended.status), by a signal: \(ended.signalled))")
                print("\n1 of 1 phone channel check(s) FAILED")
                throw ExitCode(1)
            }
        }
        try then(root, domain)
    }

    /// Every folder that a change creates or removes lies in this run's own
    /// scratch home, and every preference domain is a test one.
    static func assistantChangesRoot() throws -> URL {
        let process = ProcessInfo.processInfo
        let env = process.environment
        let root = UpgradeService.installDir
        let home = root.appendingPathComponent("home").path
        let extra = "a-" + String(repeating: "0", count: 22)
        func inside(_ url: URL) -> Bool {
            let path = url.path.hasPrefix("/tmp/") && home.hasPrefix("/private/tmp/") ? "/private" + url.path : url.path
            return path.hasPrefix(home + "/")
        }
        guard adaCLIVersion.hasSuffix("-dev"), AssistantProfile.isDefault, PhoneExperiment.forcedOn(),
              process.processName.hasPrefix(linkName + "-"), root.lastPathComponent.hasPrefix(rootPrefix),
              root.deletingLastPathComponent().path == (try SelftestOwnerImage.phoneParent()).path,
              env["HOME"] == home, env["CFFIXED_USER_HOME"] == home, env[ReleaseSequence.testKey] == "1",
              env[LandingZone.testRootKey] == root.appendingPathComponent("landing").path,
              env["BRIGLIA_RELEASE_TRUST_FILE"] == root.appendingPathComponent("changes-trust/release_trust.json").path,
              [StoragePaths.configRoot, StoragePaths.dataRoot, MachinePaths.defaultConfigRoot(), MachinePaths.defaultDataRoot(),
               MachinePaths.sharedRoot(), AssistantProfile.extraConfigRoot(extra), AssistantProfile.extraDataRoot(extra),
               LandingZone.defaultExtraHome(extra)].allSatisfy(inside),
              Prefs.suiteName(profile: extra)?.hasPrefix(linkName + "-") == true,
              BlobHTTP.networkGuard, PhoneLinkService.productionLinksMade == 0
        else { throw ChangeProblem("the scratch layout is not private") }
        try SelftestOwnerImage.verify()
        return root
    }

    /// The ids that have private folders on disk.
    static func assistantFolders() -> Set<String> {
        var found = Set<String>()
        for folder in [AssistantProfile.extraDataRoot("a"), AssistantProfile.extraConfigRoot("a")] {
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)
            found.formUnion((names ?? []).filter { $0.hasPrefix("a-") })
        }
        return found
    }

    static func purgeAssistant(_ id: String) {
        if let suite = Prefs.suiteName(profile: id) { TestPrefsDomains.purge(suite) }
    }

    // MARK: Killed inside a change, then started again

    /// The first assistant as after its start, over what the last process
    /// left. The phone's rights are simulated, so no phone link takes part.
    @MainActor static func startForChanges(first: Bool) async throws
        -> (lease: InstanceLease, manager: ConversationManager, access: AssistantLifecycle.Access, owner: DirectoryObservations.Owner) {
        try StoragePaths.ensureRootsChecked()
        guard SoloPublication.enter() else { throw ChangeProblem("the installation is in use") }
        let lease = try InstanceLease.acquire(label: "daemon").get()
        HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
        let key = try LinkSecretKey(bytes: Array(repeating: 3, count: 32))
        if first {
            try KeychainHelper.saveBatch([KeychainHelper.assistantNameKey: "First",
                                          KeychainHelper.phoneLinkKeyKey: LinkHex.encode(key.secretBytes())])
        }
        if AssistantRegistry.exists() {
            MemberEntry.setTestMember(try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant",
                                                             sessionKind: "daemon", profile: AssistantProfile.defaultName))
        }
        ConversationManager.phoneLinkConfigurationForTesting = ChannelWorld.configuration()
        let manager = ConversationManager()
        // The stored key started a phone link.
        await manager.stopPhoneLink()
        manager.runMode = .full
        manager.isPolling = true
        manager.startupRecoveryDone = true
        manager.startUpgradeMonitor()
        manager.activateUpgradeWorker(lease, kind: "daemon")
        SettingsClient.inProcessWriter = manager.settingsWriter
        SettingsSupersede.install()
        let phone = PhoneRequestContext(device: try LinkSecretKey(bytes: Array(repeating: 9, count: 32)).publicKey,
                                        requestID: "crash", pairingGeneration: 1, wipeGeneration: 0,
                                        validity: PhoneRequestValidity())
        let access = AssistantLifecycle.Access(computer: key.publicKey, caller: .phone(phone)) { _, _ in true }
        return (lease, manager, access, try DirectoryObservations.Owner(manager))
    }

    /// One process of the chain. It settles what the last one left, as at
    /// every start, checks it, and is killed inside its own change.
    @MainActor static func assistantChangesStep(_ step: Int) async throws {
        BlobHTTP.networkGuard = true
        func say(_ ok: Bool, _ what: String) throws {
            print((ok ? "✔ " : "✖ ") + what)
            fflush(stdout)
            if !ok { throw ExitCode(1) }
        }
        do {
            let root = try assistantChangesRoot()
            let saved = root.appendingPathComponent("changes-request")
            let start = try await startForChanges(first: step == 1)
            defer { start.lease.release() }
            let (manager, access, owner) = (start.manager, start.access, start.owner)
            let computer = access.computer

            if step > 1 {
                let crash = ChangeCrash.all[step - 2]
                let text = try String(contentsOf: saved, encoding: .utf8)
                let op = try AssistantOperation(request: ControlMessage(content: text), assistant: computer, pairing: 1)
                manager.settleAssistantChanges()
                let settled = await transportEventually(40) {
                    AssistantLifecycle.Journal.standing(op, caller: access.caller, computer: computer) == .closed(crash.end)
                }
                let again = try await changeAssistants(op, owner, access)
                let extras = try await listAssistants(owner).entries.dropFirst()
                let ids = Set(extras.map(\.identity.id))
                let names = extras.map(\.name)
                let sound = settled && again == crash.end && names == crash.names && assistantFolders() == ids
                let detail = sound ? "" : " — \(settled) \(again.rawValue) \(names) \(assistantFolders().count)"
                try say(sound, "AC-K\(step - 1) killed \(crash.title): the next start settles it as \(crash.end.rawValue), and asking again changes nothing\(detail)")
                if op.action.kind == .delete, crash.names.isEmpty {
                    let file = LandingZone.defaultExtraHome(op.target.id).appendingPathComponent("mine.txt")
                    try say((try? String(contentsOf: file, encoding: .utf8)) == "mine",
                            "AC-K\(step - 1)a the user's own folder of the deleted assistant is still there")
                    purgeAssistant(op.target.id)
                }
            }

            let view = try await listAssistants(owner)
            guard step <= ChangeCrash.all.count else {
                let op = try AssistantOperation(operationID: "after", computer: computer, target: view.entries[0].identity,
                                                revision: view.revision,
                                                action: .create(name: "Work", character: .ginger, choice: nil))
                let code = try await changeAssistants(op, owner, access)
                let extras = try await listAssistants(owner).entries.dropFirst()
                extras.forEach { purgeAssistant($0.identity.id) }
                TestPrefsDomains.finalSweep()
                let made = code == .applied && extras.map(\.name) == ["Work"]
                return try say(made, "AC-K\(step) after all of them a new assistant can be created\(made ? "" : " — " + code.rawValue)")
            }
            let crash = ChangeCrash.all[step - 1]
            let (target, action) = try crash.change(view)
            let op = try AssistantOperation(operationID: "crash-\(step)", computer: computer, target: target,
                                            revision: view.revision, action: action)
            try op.request(id: "crash", pairing: 1).encoded().write(to: saved, atomically: true, encoding: .utf8)
            if action.kind == .delete {
                let home = LandingZone.defaultExtraHome(target.id)
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                try "mine".write(to: home.appendingPathComponent("mine.txt"), atomically: true, encoding: .utf8)
            }
            let code = try await changeAssistants(op, owner, access, dying: crash.place)
            try say(false, "AC-K\(step) killed \(crash.title) — it went on: \(code.rawValue)")
        } catch let end as ExitCode {
            throw end
        } catch {
            try say(false, "AC-K\(step) every step was possible — \(error)")
        }
    }

    static func die() -> Never {
        kill(getpid(), SIGKILL)
        while true { sleep(1) }
    }

    // Off the main actor, like the product's own changes.
    private static func changeAssistants(_ op: AssistantOperation, _ owner: DirectoryObservations.Owner,
                                         _ access: AssistantLifecycle.Access,
                                         dying place: ChangeCrash.Place? = nil) async throws -> AssistantLifecycle.Code {
        let source = try AssistantChanges.wait { try owner.prepare() }
        var service = source.lifecycle()
        switch place {
        case nil: break
        case .home?: service.home = { _ in die() }
        case .provisional?: AssistantControl.afterProvisionalForTesting = { _ in die() }
        case .checkpoint(let point)?: service.checkpoint = { if $0 == point { die() } }
        }
        return try await service.apply(op, access: access).code
    }

    static func listAssistants(_ owner: DirectoryObservations.Owner) async throws -> ComputerDirectory {
        try AssistantChanges.wait { try owner.prepare().read() }
    }

    // MARK: Two phones and a running first assistant

    @MainActor static func phoneAssistantChanges(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await changesAskedOfAnotherAssistant(log, group)
        do {
            _ = try assistantChangesRoot()
            try StoragePaths.ensureRootsChecked()
            guard SoloPublication.enter(), try KeychainHelper.strictSnapshot().isEmpty, !AssistantRegistry.exists()
            else { throw ChangeProblem("the installation is not new") }
            let lease = try InstanceLease.acquire(label: "daemon").get()
            defer { lease.release() }
            HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
            ConversationManager.phoneSecurityNoticesMutedForTesting = true
            defer {
                ConversationManager.phoneSecurityNoticesMutedForTesting = false
                HostContext.setForTesting(nil)
            }
            let world = ChannelWorld(log, group, ownerRoot: StoragePaths.dataRoot)
            let first = try ManagerEnrollmentLab(world, lease)
            let manager = first.manager
            let polling = TransportFlag()
            let lab = AssistantChangesLab(first, polling)
            do {
                // An address where nobody listens: no model is ever asked.
                try KeychainHelper.saveBatch([KeychainHelper.llmProviderKey: "openai_compatible",
                                              KeychainHelper.openAICompatibleBaseURLKey: "http://127.0.0.1:9/v1",
                                              KeychainHelper.openAICompatibleModelKey: "mock-model",
                                              KeychainHelper.openAICompatibleApiKeyKey: "k"])
                manager.serviceConfigStamp = ConversationManager.serviceCredentialDigest(try KeychainHelper.strictSnapshot())
                world.service = PhoneLinkService(disk: world.disk, keys: .secretStore, loop: group.next(),
                                                 clock: world.clock, configuration: world.configured(), carriers: manager)
                manager.phoneLink = world.service
                manager.channels[.phone] = world.service
                discoveryService = world.service
                guard await world.startPaired(), await world.pairPhone() else { throw ChangeProblem("the phones did not pair") }
                lab.startPolling()
                try await lab.exercise()
                polling.turnOff()
                await transportPause(0.3)
                try await lab.rules()
            } catch { log.check("AC every step was possible", false, "\(lab.phase): \(error)") }
            polling.turnOff()
            AssistantControl.afterProvisionalForTesting = nil
            manager.turnResponseForTesting = nil
            _ = await transportEventually(10) { world.service.requestsInFlightForTesting == 0 }
            lab.seen.union(assistantFolders()).forEach(purgeAssistant)
            discoveryService = nil
            await first.finish()
            MemberEntry.current?.release()
            MemberEntry.setTestMember(nil)
            for phone in world.phones { await phone.simulator.stop() }
            await world.service.stop()
            for server in world.servers { await server.stop() }
            TestPrefsDomains.finalSweep()
        } catch { log.check("AC the first assistant started", false, "\(error)") }
    }
}

struct ChangeProblem: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Where a process is killed, and what the next start must make of it.
private struct ChangeCrash {
    enum Place { case home, provisional, checkpoint(AssistantLifecycle.Checkpoint) }
    typealias Change = (ComputerDirectory) throws -> (AssistantIdentity, AssistantOperation.Action)

    let title: String
    let place: Place
    let end: AssistantLifecycle.Code
    let names: [String]
    let change: Change

    static var all: [ChangeCrash] {
        func extra(_ view: ComputerDirectory) throws -> ComputerDirectory.Entry {
            guard view.entries.count == 2 else { throw ChangeProblem("there is not one other assistant") }
            return view.entries[1]
        }
        let create: Change = { ($0.entries[0].identity, .create(name: "Work", character: .ginger, choice: nil)) }
        let rename: Change = { (try extra($0).identity, .edit(name: "Office", character: nil)) }
        let delete: Change = { let row = try extra($0); return (row.identity, .delete(confirmedName: row.name)) }
        return [
            .init(title: "before a new assistant has an entry", place: .home, end: .failed, names: [], change: create),
            .init(title: "after its entry, before its folders", place: .provisional, end: .failed, names: [], change: create),
            .init(title: "before it is published", place: .checkpoint(.beforePublication), end: .failed, names: [], change: create),
            .init(title: "after it was published", place: .checkpoint(.afterPublication), end: .applied, names: ["Work"], change: create),
            .init(title: "before a new name is published", place: .checkpoint(.beforePublication), end: .failed, names: ["Work"], change: rename),
            .init(title: "after a new name was published", place: .checkpoint(.afterPublication), end: .applied, names: ["Office"], change: rename),
            .init(title: "before a deletion is final", place: .checkpoint(.beforePublication), end: .failed, names: ["Office"], change: delete),
            .init(title: "between the two folders of a deletion", place: .checkpoint(.afterFirstRoot), end: .applied, names: [], change: delete),
        ]
    }
}

/// Holds a create between its new entry and its private folders, for less
/// than the time one request may take.
final class ChangeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var profile: String?

    var arrived: String? { lock.withLock { profile } }
    func open() { lock.withLock { isOpen = true } }

    func pass(_ id: String) async {
        lock.withLock { profile = id }
        for _ in 0..<300 {
            if lock.withLock({ isOpen }) { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

@MainActor
final class AssistantChangesLab {
    typealias Code = AssistantOperationResult.Code
    let manager: ConversationManager
    let world: ChannelWorld
    /// Its key: another one after a reset of the phone link.
    var computer: LinkPublicKey
    var phase = "the list"
    var seen = Set<String>()
    private let polling: TransportFlag
    private let polls = LockedCounter()
    private var serial = 0
    var service: PhoneLinkService { world.service }
    var log: TransportLog { world.log }

    init(_ first: ManagerEnrollmentLab, _ polling: TransportFlag) {
        manager = first.manager
        world = first.world
        computer = first.computer
        self.polling = polling
    }

    /// What a Mac app's window and other programs ask all the time.
    func startPolling() {
        Task.detached { [polling] in
            while polling.isOn {
                _ = UpgradeIntentStore.live.read(now: Int(Date().timeIntervalSince1970))
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        Task { @MainActor [polling, polls, manager] in
            while polling.isOn {
                _ = HostStatus.reply(manager: manager)
                if let owner = try? DirectoryObservations.Owner(manager) {
                    await Task.detached { _ = try? owner.prepare().read() }.value
                }
                polls.increment()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    // MARK: What a phone sends and gets

    /// The list as the phone gets it; nil: the ordinary answer without one.
    private func ask(_ index: Int) async throws -> ComputerDirectory? {
        serial += 1
        let request = try AssistantDiscovery.directoryRequest(id: "list-\(serial)")
        let phone = world.phones[index]
        func answer() -> ControlMessage? {
            for case .notice(let text) in phone.reports.reports {
                if let value = try? ControlMessage(content: text), value.type == .state,
                   value.requestID == request.requestID { return value }
            }
            return nil
        }
        try await phone.simulator.request(request)
        guard await transportEventually(10, { answer() != nil }), let value = answer()
        else { throw ChangeProblem("no answer to a request for the list") }
        return try AssistantDiscovery.directory(in: value, for: request, main: computer)
    }

    /// The app asks again when it is told that something changed.
    func list(_ index: Int = 0) async throws -> ComputerDirectory {
        for _ in 0..<20 {
            if let view = try await ask(index) { return view }
            await transportPause(0.25)
        }
        throw ChangeProblem("the phone never got the list")
    }

    func names(_ index: Int = 0) async throws -> [String] { try await list(index).entries.map(\.name) }

    private func entry(_ name: String, _ view: ComputerDirectory) throws -> ComputerDirectory.Entry {
        guard let found = view.entries.first(where: { $0.name == name }) else { throw ChangeProblem("\(name) is not in the list") }
        return found
    }

    func operation(_ id: String, _ action: AssistantOperation.Action, _ view: ComputerDirectory,
                           _ target: AssistantIdentity? = nil) throws -> AssistantOperation {
        try AssistantOperation(operationID: id, computer: computer, target: target ?? view.entries[0].identity,
                               revision: view.revision, action: action)
    }

    /// Every send has its own request id, also when the operation is an
    /// earlier one.
    func submit(_ op: AssistantOperation, _ index: Int = 0) async throws -> ControlMessage {
        guard let key = await world.device(index),
              let device = service.pairedPhones()?.first(where: { $0.key == key }) else { throw ChangeProblem("the phone is not paired") }
        serial += 1
        let request = try op.request(id: "change-\(serial)", pairing: device.pairingGeneration)
        try await world.phones[index].simulator.request(request)
        return request
    }

    /// The numbered results that the phone has for one request. This is what the app goes by.
    func replies(_ request: ControlMessage, _ index: Int = 0) -> [Code] {
        guard let pairing = request.number("pairing") else { return [] }
        return world.shown(index).compactMap { text in
            guard let reply = try? ControlMessage(content: text),
                  let result = try? AssistantOperationResult(reply: reply, for: request, assistant: computer, pairing: pairing)
            else { return nil }
            return result.code
        }
    }

    /// How the request itself ended for the phone: the code of its result,
    /// or "accepted" if a new connection only told it that the computer has it.
    func ends(_ request: ControlMessage, _ index: Int = 0) -> [String] {
        world.phones[index].reports.reports.compactMap { report in
            guard case .outcome(let id, let word, _, let code, _) = report, id == request.requestID else { return nil }
            return word == "result" ? code : word == "accepted" ? word : nil
        }
    }

    /// The numbered results, each with the matching end of the request.
    func results(_ request: ControlMessage, _ index: Int = 0) -> [Code] {
        let ended = ends(request, index)
        return replies(request, index).filter { ended.contains($0.rawValue) }
    }

    func result(_ request: ControlMessage, _ index: Int = 0, within seconds: Double = 25) async -> Code? {
        _ = await transportEventually(seconds) { !self.results(request, index).isEmpty }
        return results(request, index).first
    }

    /// A create, with `meanwhile` while it stands half done.
    func create(_ op: AssistantOperation, _ index: Int = 0,
                        meanwhile: (String) async throws -> Void) async throws -> ControlMessage {
        let gate = ChangeGate()
        AssistantControl.afterProvisionalForTesting = { await gate.pass($0) }
        defer {
            AssistantControl.afterProvisionalForTesting = nil
            gate.open()
        }
        let request = try await submit(op, index)
        guard await transportEventually(20, { gate.arrived != nil }), let id = gate.arrived
        else { throw ChangeProblem("the create did not begin: \(results(request, index).map(\.rawValue))") }
        seen.insert(id)
        try await meanwhile(id)
        return request
    }

    func row(_ id: String) throws -> AssistantRegistry.Record? { try AssistantRegistry.read(.live)?.record(id) }
    func isGone(_ id: String) -> Bool {
        do { return try row(id) == nil && !hasFolders(id) } catch { return false }
    }
    func hasFolders(_ id: String) -> Bool { PhoneChannelSelftest.assistantFolders().contains(id) }

    // MARK: The cases

    func exercise() async throws {
        let solo = try await list()
        _ = try await list(1)
        // (A list on a test link never offers a create; AC1 shows that it works.)
        guard solo.entries.count == 1, !AssistantRegistry.exists() else { throw ChangeProblem("not a first create") }
        manager.turnResponseForTesting = {
            ConversationManager.ToolAwareResponse(
                finalText: "offline answer", finalReasoning: nil, finalReasoningDetails: nil, compactToolLog: nil,
                toolInteractions: [], accessedProjects: nil, measuredToolTokens: nil, measuredUserTokens: nil,
                measuredAssistantTokens: nil, measuredAssistantCompletionTokens: nil, editedFilePaths: [],
                generatedFilePaths: [], subagentSessionEvents: [])
        }

        phase = "the first create"
        let work = try operation("work", .create(name: "Work", character: .ginger, choice: nil), solo)
        var other: ComputerDirectory?
        var asked = false
        var answered = false
        var repeated: ControlMessage?
        let first = try await create(work) { _ in
            other = try await ask(1)
            asked = true
            try await world.phones[0].simulator.say("Are you there?")
            answered = await transportEventually(4) { self.world.shown().contains("offline answer") }
            repeated = try await submit(work)
            _ = await transportEventually(2.5) { self.service.requestsInFlightForTesting >= 2 }
        }
        let made = await result(first)
        var same: Code?
        if let repeated { same = await result(repeated) }
        let after = try await list()
        log.check("AC1 the first create from a phone, and the same request sent again meanwhile, give one new assistant",
                  made == .applied && same == .applied && after.entries.map(\.name) == ["First", "Work"]
                      && PhoneChannelSelftest.assistantFolders().count == 1,
                  "\(made?.rawValue ?? "none") \(same?.rawValue ?? "none") \(after.entries.map(\.name))")
        let second = try await list(1)
        log.check("AC2 another phone that asks for the list meanwhile gets an answer, and the new assistant afterwards",
                  asked && other?.entries.count != 2 && second.entries.map(\.name) == ["First", "Work"])
        log.check("AC3 a chat message is answered while the create waits", answered)

        phase = "a repeated operation"
        let conflict = await result(try await submit(try operation("work", .create(name: "Else", character: .tofu, choice: nil), after)))
        let stored = await result(try await submit(work))
        let unchanged = try await names()
        log.check("AC4 the same operation with other content is refused, and a late repeat gets the stored result",
                  conflict == .conflict && stored == .applied && unchanged == ["First", "Work"],
                  "\(conflict?.rawValue ?? "none") \(stored?.rawValue ?? "none") \(unchanged)")

        phase = "a lost reply"
        let lost = try await create(try operation("second", .create(name: "Second", character: .tofu, choice: nil), try await list())) { _ in
            await world.relaysDown()
        }
        let ended = await transportEventually(25) { self.service.requestsInFlightForTesting == 0 }
        let silent = replies(lost).isEmpty
        await world.relaysUp()
        for _ in 0..<6 where replies(lost).isEmpty || ends(lost).isEmpty {
            world.resendDue()
            _ = await transportEventually(5) { !self.replies(lost).isEmpty && !self.ends(lost).isEmpty }
        }
        let late = replies(lost)
        let over = ends(lost)
        let three = try await names()
        log.check("AC5 a result that found no connection arrives once, later, and for one new assistant",
                  ended && silent && late == [.applied] && (over.contains("applied") || over.contains("accepted"))
                      && three == ["First", "Work", "Second"],
                  "\(ended) \(silent) reply \(late.map(\.rawValue)) end \(over) \(three)")

        phase = "a phone removed halfway"
        guard let phone = await world.device(1) else { throw ChangeProblem("the second phone has no key") }
        var removed = false
        var stopped = ""
        _ = try await create(try operation("third", .create(name: "Third", character: .domino, choice: nil), try await list(1)), 1) { id in
            stopped = id
            removed = service.unpair(phone) == .taken
        }
        let undone = await transportEventually(25) {
            self.service.requestsInFlightForTesting == 0 && self.isGone(stopped)
        }
        let kept = try await names()
        log.check("AC6 a phone that is removed halfway creates nothing",
                  removed && undone && kept == ["First", "Work", "Second"], "\(removed) \(undone) \(kept)")

        phase = "a new name"
        let before = try await list()
        let old = try entry("Work", before).identity
        let renamed = await result(try await submit(try operation("rename", .edit(name: "Office", character: .hugo), before, old)))
        guard let office = try await list().entries.first(where: { $0.name == "Office" }) else {
            return log.check("AC7 an assistant that is off takes a new name and character", false, renamed?.rawValue ?? "none")
        }
        log.check("AC7 an assistant that is off takes a new name and character",
                  renamed == .applied && office.character == .hugo && office.identity.id == old.id, renamed?.rawValue ?? "none")

        phase = "a deletion"
        let id = office.identity.id
        let home = LandingZone.defaultExtraHome(id)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try "mine".write(to: home.appendingPathComponent("mine.txt"), atomically: true, encoding: .utf8)
        // This process holds its place, as a program that does not stop.
        let running = try MemberLease.create(in: MemberLeases.extraDirectory(id, generation: office.identity.generation),
                                             role: "assistant", sessionKind: "daemon", profile: id)
        defer { running.release() }
        func delete(_ name: String) async throws -> Code? {
            let view = try await list()
            return await result(try await submit(try operation(name, .delete(confirmedName: "Office"), view,
                                                               try entry("Office", view).identity)))
        }
        let refused = try await delete("delete-1")
        let still = try row(id)
        log.check("AC8 an assistant that does not stop is not deleted",
                  refused == .stopFailed && hasFolders(id) && still?.state == "active", refused?.rawValue ?? "none")
        running.release()
        let gone = try await delete("delete-2")
        let left = try await names()
        let mine = try? String(contentsOf: home.appendingPathComponent("mine.txt"), encoding: .utf8)
        log.check("AC9 once it has stopped it is deleted, and the user's own folder stays",
                  gone == .applied && left == ["First", "Second"] && isGone(id) && mine == "mine",
                  "\(gone?.rawValue ?? "none") \(left)")
        log.check("AC10 the status was asked for all the time", polls.value > 20, "\(polls.value)")
    }
}
