import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func mainDirectoryArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainDirectoryGroup], by: LinkText.same)
    }

    @MainActor static func mainDirectory(_ log: TransportLog) async throws {
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        log.check("MDR01 private direct invocation only",
            mainDirectoryArguments(args, image: image, environment: env) &&
            !mainDirectoryArguments(args + ["--child"], image: image, environment: env) &&
            !mainDirectoryArguments(args, image: image, environment: [:]) &&
            !mainDirectoryArguments(["/tmp/briglia"] + args.dropFirst(), image: "/tmp/briglia", environment: env) &&
            !groups.contains(mainDirectoryGroup))
        let home = try operationFixtureBase().appendingPathComponent("directory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try SelftestFolders.use(home)
        let controls = try MainDirectoryControls(home)
        controls.launch(log)
        try await controls.installation(log)
        try controls.listing(log)
    }
}

// Deterministic public identities and disposable files. No running manager,
// service, request registration, host process or network endpoint.
private struct MainDirectoryControls {
    typealias Activation = PhoneOperationActivation
    typealias Store = PhoneOperationStore
    typealias Registry = AssistantRegistry
    typealias Read = PhoneDirectoryRead
    typealias Denied = PhoneRequestValidity.Revoked
    let computer: LinkPublicKey
    let phone: LinkPublicKey
    let data: URL
    let config: URL
    let paths: Registry.Paths
    let request: ControlMessage
    let original: ControlMessage

    init(_ home: URL) throws {
        computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        data = home.appendingPathComponent("sample-data")
        config = home.appendingPathComponent("sample-config")
        paths = Registry.Paths(root: home.appendingPathComponent("roster"))
        request = try AssistantDiscovery.directoryRequest(id: "list")
        original = try ControlMessage(content: #"{"t":"state","id":"list","v":1,"sections":{"assistants":{"lines":["Home","Desk"]}}}"#)
        try PrivateStorage.ensureDirectory(data.appendingPathComponent("machine/upgrade"))
        try PrivateStorage.ensureDirectory(config)
        let pairs = """
        {"v":1,"wipe":2,"pairings":4,"retired":[],"devices":[
        {"key":"\(phone.hex)","paired":5,"name":"Phone","pairing":4,"counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":2}]}
        """
        try PhonePrivateFile.write(Data(pairs.utf8), data.appendingPathComponent(LinkFile.pairings.rawValue))
    }

    func caller(_ id: String = "list", pairing: Int64 = 4, wipe: Int64 = 2) -> PhoneRequestContext {
        .init(device: phone, requestID: id, pairingGeneration: pairing, wipeGeneration: wipe, validity: PhoneRequestValidity())
    }

    func launch(_ log: TransportLog) {
        let parent = HostPeer.Parent(pid: 31, seconds: 123, micros: 7)
        let replaced = HostPeer.Parent(pid: 31, seconds: 123, micros: 8)
        let raw = "unified_updates,host_api_max=1,runner_v1"
        var host = HostContext.State()
        host.adopted = true
        host.headless = true
        host.hostValue = "mac-app/1"
        host.instanceID = String(repeating: "a", count: 32)
        host.nonce = "launch"
        host.parent = parent
        host.features = Set(raw.components(separatedBy: ","))
        let launch = Activation.Launch.picker(production: true, main: true, snapshot: (host, true))
        func accepts(_ value: Activation.Launch, _ state: HostContext.State,
                     _ current: HostPeer.Parent?, _ features: String?) -> Bool {
            value.admitsDirectory(state, hosted: true) { HostPeer.runnerHost($0, features: features, current: current) }
        }
        #if os(macOS)
        let supported = true
        #else
        let supported = false
        #endif
        log.check("MDR02 only the supported Mac runner can read",
            accepts(launch, host, parent, raw) == supported && !accepts(.standard, host, parent, raw) &&
            !Activation.Launch.standard.admits(host, hosted: true))
        log.check("MDR03 absent, laboratory and extra captures stay closed",
            !accepts(.picker(production: true, main: true, snapshot: nil), host, parent, raw) &&
            !accepts(.picker(production: false, main: true, snapshot: (host, true)), host, parent, raw) &&
            !accepts(.picker(production: true, main: false, snapshot: (host, true)), host, parent, raw))
        log.check("MDR04 parent loss, reuse and partial features fail",
            !accepts(launch, host, nil, raw) && !accepts(launch, host, replaced, raw) &&
            !accepts(launch, host, parent, "runner_v1") && !accepts(launch, host, parent, raw + ",runner_v1"))
        var changed = host
        changed.image += 1
        var other = host
        other.nonce = "other"
        var moved = host
        moved.parent = replaced
        log.check("MDR05 a current parent cannot adopt an older callback",
            !accepts(launch, changed, parent, raw) && !accepts(launch, other, parent, raw) &&
            !accepts(launch, moved, parent, raw) && !launch.admitsDirectory(host, hosted: false))
        host.features.insert(AssistantDiscovery.computer)
        log.check("MDR06 no feature opens a hosted standard launch and numbered launches remain separate",
            !Activation.Launch.standard.admits(host, hosted: true) && !accepts(launch, host, parent, raw) &&
            !accepts(.mainEnrollment(host), host, parent, raw))
    }

    func source(_ context: PhoneRequestContext, owner: PhoneRequestValidity = PhoneRequestValidity()) throws -> Activation {
        try .fixture(root: data, configuration: config, local: data, computer: computer, context: context,
                     checkpoint: { _ in }, owner: { try owner.check() })
    }

    @MainActor func installation(_ log: TransportLog) async throws {
        let context = caller()
        let old = try ControlMessage(content: #"{"t":"state_get","id":"list","sections":["assistants"]}"#)
        let mixed = try ControlMessage(content: #"{"t":"state_get","id":"list","sections":["assistants"],"caps":["computer_v1","picker_v2"]}"#)
        log.check("MDR07 exact original request required",
            PhoneDiscovery.validPreparationReply(original, for: request, context: context) &&
            !PhoneDiscovery.preparationRequest(old, context) && !PhoneDiscovery.preparationRequest(mixed, context) &&
            !PhoneDiscovery.preparationRequest(request, caller("different")))
        let sealURL = config.appendingPathComponent(Store.installation)
        let index = data.appendingPathComponent("machine").appendingPathComponent(Store.folder).appendingPathComponent(Store.index)
        let head = data.appendingPathComponent(Store.confirmed)
        let missing = try? await source(context).reopenDirectory(expectedSeal: Data())
        log.check("MDR08 missing installation can only prepare",
            try missing == nil && Activation.directoryStore(in: config) == .prepare && PhonePrivateFile.info(index) == nil)
        let grant = UpgradeAuthority.phone(device: phone.hex, pairing: "sample", generation: 4, link: computer.hex, wipe: 2)
        let preparation = PhoneDiscovery.Purpose.preparePicker(grant)
        let first = try await source(context).preparePickerDirectory()
        var samples = 0
        var hints = 0
        var releases = 0
        let response = await preparation.reply(to: original) { samples += 1; return request }
        preparation.finish(becameReady: first.becameReady, release: { releases += 1 }, current: { true }, hint: { hints += 1 })
        log.check("MDR09 first preparation preserves the original and sends one hint",
            response == original && samples == 0 && releases == 1 && hints == 1)
        guard case .installed(let seal) = try Activation.directoryStore(in: config) else { throw Denied() }
        let pin = PhoneDiscovery.Directory(seal: seal, grant: grant)
        let purpose = PhoneDiscovery.Purpose.mainDirectory(pin)
        let pending = try Store.record("preparing")
        let changed = try Store.encode(.array(["ready", "other"].map(LinkJSON.string)))
        log.check("MDR10 interrupted and substituted seals cannot select this read",
            try Activation.DirectoryStore(pending) == .prepare && pin.matches(seal) &&
            !pin.matches(changed) && !pin.matches(pending) && !pin.matches(Data()))
        func stamps() throws -> [String] {
            try [sealURL, index, head].map {
                guard let info = try PhonePrivateFile.info($0) else { throw Denied() }
                return PhonePublicIdentity.fileStamp(info)
            }
        }
        let before = try stamps()
        let opened = try await source(caller()).reopenDirectory(expectedSeal: seal)
        let again = try await source(caller("again")).reopenDirectory(expectedSeal: seal)
        log.check("MDR11 successive original inquiries reopen without rewriting any evidence",
            try !opened.becameReady && !again.becameReady && stamps() == before)
        let result = await purpose.reply(to: original) { samples += 1; return request }
        purpose.finish(becameReady: true, release: { releases += 1 }, current: { true }, hint: { hints += 1 })
        log.check("MDR12 directory publication releases without a preparation hint",
            result == request && samples == 1 && releases == 2 && hints == 1)
        let lab = await PhoneDiscovery.Purpose.lab.reply(to: original) { samples += 1; return request }
        log.check("MDR13 the isolated path still calls its publisher", lab == request && samples == 2)
        let wrong = try? await source(caller()).reopenDirectory(expectedSeal: changed)
        let paired = try? await source(caller(pairing: 3)).reopenDirectory(expectedSeal: seal)
        let wiped = try? await source(caller(wipe: 1)).reopenDirectory(expectedSeal: seal)
        log.check("MDR14 matching computer alone cannot replace a seal, pairing or wipe",
            wrong == nil && paired == nil && wiped == nil)
        let owner = PhoneRequestValidity()
        let held = try await source(caller(), owner: owner).reopenDirectory(expectedSeal: seal)
        let withdrawn = try await source(context).reopenDirectory(expectedSeal: seal)
        owner.revoke()
        context.validity.revoke()
        log.check("MDR15 lost owner or caller cannot reuse a read",
            (try? held.check()) == nil && (try? withdrawn.check()) == nil && !PhoneDiscovery.preparationRequest(request, context))
        let broken = Data("damaged".utf8)
        try PhonePrivateFile.write(broken, head)
        let invalid = try? await source(caller()).reopenDirectory(expectedSeal: seal)
        log.check("MDR16 broken high water mark is never repaired",
            try invalid == nil && Data(contentsOf: head) == broken)
        try FileManager.default.removeItem(at: index)
        let absent = try? await source(caller()).reopenDirectory(expectedSeal: seal)
        log.check("MDR17 missing index is never recreated", try absent == nil && PhonePrivateFile.info(index) == nil)
        try PhonePrivateFile.write(broken, sealURL)
        log.check("MDR18 unreadable receipt installation is not first use",
            (try? Activation.directoryStore(in: config)) == nil && (try? Data(contentsOf: sealURL)) == broken)
    }

    @MainActor func listing(_ log: TransportLog) throws {
        let context = caller()
        let main = Registry.newRecord(name: "default", displayName: "Home", generation: "ac000001-1234-4567-8123-456789abcdef")
        let extra = Registry.newRecord(name: "desk", displayName: "Desk", generation: "ac000002-1234-4567-8123-456789abcdef")
        var solo = Registry.Document(version: 1, records: [main])
        var registered = Registry.Document(version: 1, records: [main, extra])
        try MachineDirectory.assign(&solo)
        try MachineDirectory.assign(&registered)
        let directory = MachineDirectory(paths: paths, readName: { "Home" }, readMain: { .value(computer) })
        func publish(_ creation: MachineDirectory.Creation) throws -> ComputerDirectory {
            try directory.build(initialize: false) { _ in
                .init(computer: computer, name: "Studio", creation: creation)
            }
        }
        let empty = try ControlMessage(content: #"{"t":"state","id":"list","v":1,"sections":{"assistants":{"lines":[]}}}"#)
        func reply(_ listing: ComputerDirectory, _ legacy: ControlMessage) throws -> ControlMessage {
            try Read.adding(listing, to: legacy, for: request, context: context)
        }
        func decoded(_ reply: ControlMessage) throws -> ComputerDirectory? {
            try AssistantDiscovery.directory(in: reply, for: request, main: computer)
        }
        log.check("MDR21 discovery cannot invent a missing first identity",
            (try? publish(.available)) == nil && (try? PhonePrivateFile.info(paths.firstAssistant)) == nil)
        try PhonePrivateFile.write(MachineDirectory.encodedSolo(solo), paths.firstAssistant)
        let first = try publish(.available)
        let firstReply = try reply(first, empty)
        let settled = try MachineDirectory.solo(paths, name: "Home", initialize: false)
        log.check("MDR22 first add uses the published solo generation, revision and availability",
            try first.canCreate && first.entries.first?.identity.generation == main.generation &&
            first.revision == settled.directory?.number &&
            first.revision == directory.status().revision && decoded(firstReply) == first && !firstReply.carriesSecret)
        try Registry.write(registered, paths)
        let listed = try publish(.available)
        let wire = try reply(listed, original)
        guard let saved = try Registry.read(paths) else { throw Denied() }
        log.check("MDR23 registered reply preserves original lines, order and exact revision",
            try listed.canCreate && listed.entries.map { $0.identity.id } == ["default", "desk"] &&
            listed.revision == saved.directory?.number && decoded(wire) == listed &&
            wire.value("sections")?.member("assistants")?.member("lines") ==
                original.value("sections")?.member("assistants")?.member("lines"))
        let repeated = try publish(.available)
        log.check("MDR24 duplicate reads preserve the published basis",
            try repeated == listed && reply(repeated, original).encoded() == wire.encoded())
        let busy = try publish(.busy)
        let busyReply = try reply(busy, original)
        guard let disabled = try Registry.read(paths) else { throw Denied() }
        log.check("MDR25 a real disabled reason and the corresponding revision travel together",
            try !busy.canCreate && busy.reason == .busy && busy.revision > listed.revision &&
            busy.revision == disabled.directory?.number &&
            busy.revision == directory.status().revision && decoded(busyReply) == busy)
        let omitted = try ControlMessage(content: #"{"t":"state","id":"list","v":1,"sections":{"assistants":{"omitted":"too_large"}}}"#)
        log.check("MDR26 omitted and already extended states cannot be decorated",
            (try? reply(listed, omitted)) == nil && (try? reply(listed, wire)) == nil)
        let sample = "sample-private-value"
        let store = [ProviderProfiles.openaiApiKeyKey: sample]
        var unsafe = registered
        unsafe.records[1].displayName = sample
        try Registry.write(unsafe, paths)
        let exposed = try publish(.available)
        let named = try ComputerDirectory(computer: computer, revision: listed.revision, name: "\(sample)-box",
                                          reason: listed.reason, entries: listed.entries)
        log.check("MDR27 credential text in an assistant name excludes the extension, the computer's own name does not",
            Read.safe(listed, store: store) && !Read.safe(exposed, store: store) && Read.safe(named, store: store) &&
            !wire.encoded().contains(sample) && !wire.carriesSecret)
        context.validity.revoke()
        log.check("MDR28 a revoked caller cannot decorate even an unchanged reply",
            (try? reply(listed, original)) == nil)
        var full = registered
        for index in 2..<8 {
            var row = Registry.newRecord(name: "desk\(index)", displayName: "Desk \(index)",
                                         generation: "ac00000\(index + 1)-1234-4567-8123-456789abcdef")
            row.character = AssistantCharacter.allCases[index].rawValue
            full.records.append(row)
        }
        try Registry.write(full, paths)
        let complete = try publish(.available)
        let fullReply = try Read.adding(complete, to: original, for: request, context: caller())
        guard let last = try Registry.read(paths) else { throw Denied() }
        log.check("MDR31 all eight rows preserve the published full reason",
            try complete.entries.count == 8 && !complete.canCreate && complete.reason == .full &&
            complete.revision == last.directory?.number && decoded(fullReply) == complete)
        let previous = PhoneStateSnapshot.maximumBytesForTesting
        defer { PhoneStateSnapshot.maximumBytesForTesting = previous }
        PhoneStateSnapshot.maximumBytesForTesting = original.value("sections")?.member("assistants")?.encoded().utf8.count
        log.check("MDR32 legacy lines take precedence when the extension exceeds the section budget",
            (try? Read.adding(complete, to: original, for: request, context: caller())) == nil)
    }
}
