import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func mainPickerRefreshArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainPickerRefreshGroup], by: LinkText.same)
    }

    // Synthetic public pairings, an isolated operation store and the actual
    // non-queueing writer gate. No manager, Link registration or transport.
    @MainActor static func mainPickerRefresh(_ log: TransportLog) async throws {
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        log.check("MPR01 only the private direct invocation selects this group",
            mainPickerRefreshArguments(args, image: image, environment: env) &&
            !mainPickerRefreshArguments(args + ["--child"], image: image, environment: env) &&
            !mainPickerRefreshArguments(args, image: image, environment: [:]) &&
            !groups.contains(mainPickerRefreshGroup))

        let home = try operationFixtureBase().appendingPathComponent("refresh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try PickerRefreshFixture(home.appendingPathComponent("first"))
        let context = first.caller("directory")
        let request = try AssistantDiscovery.directoryRequest(id: context.requestID)
        let old = try ControlMessage(content: #"{"t":"state_get","id":"directory","sections":["assistants"]}"#)
        let picker = try AssistantDiscovery.pickerRequest(id: context.requestID)
        let original = try ControlMessage(content: #"{"t":"state","id":"directory","v":1,"sections":{"assistants":{"lines":[]}}}"#)
        log.check("MPR02 only the opted-in directory can prepare, never an old client or a picker",
            PhoneDiscovery.validPreparationReply(original, for: request, context: context) &&
            !PhoneDiscovery.validPreparationReply(original, for: old, context: context) &&
            !PhoneDiscovery.validPreparationReply(original, for: picker, context: context))

        let grant = UpgradeAuthority.phone(device: context.device.hex, pairing: String(repeating: "a", count: 32),
                                           generation: 4, link: first.computer.hex, wipe: 2)
        let purpose = PhoneDiscovery.Purpose.preparePicker(grant)
        let gate = SettingsCommitGate()
        typealias Window = PhonePickerRead.Window
        @MainActor func acquire() throws -> SettingsCommitGate.Token {
            guard let token = gate.acquireIfIdle() else { throw PhoneRequestValidity.Revoked() }
            return token
        }
        @MainActor func finish(_ token: SettingsCommitGate.Token, _ changed: Bool,
                               current: () -> Bool = { true }) -> [String] {
            var events: [String] = []
            var active = true
            purpose.finish(becameReady: changed) {
                gate.release(token)
                active = false
                events.append("released")
            } current: {
                events.append(active || gate.isHeld ? "early" : "checked")
                return current()
            } hint: {
                guard !active, let read = Window(gate, lifetime: PhoneRequestValidity()) else {
                    events.append("blocked")
                    return
                }
                events.append("hint")
                read.end()
            }
            return events
        }
        let success = ["released", "checked", "hint"]
        let silent = ["released"]
        let denied = ["released", "checked"]

        let early = first.caller("early")
        guard let window = Window(gate, lifetime: early.validity) else { throw PhoneRequestValidity.Revoked() }
        let missing: Void? = try? await first.source(early).reopen()
        window.end()
        log.check("MPR03 picker first cannot open the absent installation and leaves the writer free",
            try missing == nil && !gate.isHeld && PhoneOperationActivation.needsPreparation(in: first.config))

        let token = try acquire()
        let result = try await first.source(context).preparePickerDirectory()
        var publications = 0
        let response = await purpose.reply(to: original) { publications += 1; return request }
        let events = finish(token, result.becameReady) { context.validity.isValid }
        context.validity.revoke()
        log.check("MPR04 first preparation releases before one hint and preserves the original state",
            events == success && !gate.isHeld && publications == 0 && LinkText.same(response.encoded(), original.encoded()))
        try await first.source(first.caller("readback")).reopen()
        log.check("MPR05 independent readback succeeds and later directory inquiries skip preparation",
            try !PhoneOperationActivation.needsPreparation(in: first.config))
        // Even a stale preflight that reached the worker must not hint.
        let again = try await first.source(first.caller("again")).preparePickerDirectory()
        log.check("MPR06 a successful reopen cannot start a refresh loop",
            try !again.becameReady && finish(acquire(), again.becameReady) == silent)

        let second = try PickerRefreshFixture(home.appendingPathComponent("resume"))
        let interrupted = second.caller("interrupted")
        let failedToken = try acquire()
        let failed = try? await second.source(interrupted) { phase in
            if phase == .beforeReady { interrupted.validity.revoke() }
        }.preparePickerDirectory()
        let failure = finish(failedToken, failed?.becameReady == true)
        let intent = second.config.appendingPathComponent(PhoneOperationStore.installation)
        log.check("MPR07 refusal before the rename releases once and leaves a resumable intent without a hint",
            try failed == nil && !interrupted.validity.isValid && failure == silent &&
                PhonePrivateFile.info(intent) != nil && PhoneOperationActivation.needsPreparation(in: second.config))

        let directory = try acquire()
        let one = second.caller("one")
        let two = second.caller("two", other: true)
        log.check("MPR08 directory first excludes simultaneous picker reads without queuing",
            Window(gate, lifetime: one.validity) == nil && Window(gate, lifetime: two.validity) == nil && gate.queued == 0)
        let resumed = try await second.source(second.caller("resume")).preparePickerDirectory()
        let resumedEvents = finish(directory, resumed.becameReady)
        try await second.source(second.caller("next")).reopen()
        try await second.source(second.caller("another", other: true)).reopen()
        log.check("MPR09 a matching resume gives one hint and both phones can independently reopen",
            resumedEvents == success && !gate.isHeld)

        let last = try PickerRefreshFixture(home.appendingPathComponent("lost"))
        let owner = PhoneRequestValidity()
        let lost = try? await last.source(last.caller("lost"), owner: owner) { phase in
            if phase == .ready { owner.revoke() }
        }.preparePickerDirectory()
        log.check("MPR10 a visible rename followed by failed owner verification gives no hint",
            try !owner.isValid && lost == nil && !PhoneOperationActivation.needsPreparation(in: last.config) &&
                finish(acquire(), lost?.becameReady == true) == silent)
        log.check("MPR11 loss at the final authorization check suppresses even a successful transition",
            try finish(acquire(), true) { owner.isValid } == denied)
        let connection = PhoneRequestValidity()
        let route = PhoneRequestValidity()
        func current(_ now: PhoneRequestValidity) -> Bool {
            PhoneLinkService.pickerRouteCurrent(connection: connection, current: now, route: route)
        }
        let replaced = finish(try acquire(), true) { current(PhoneRequestValidity()) }
        route.revoke()
        log.check("MPR12 replaced connection and revoked route cannot broadcast",
            try replaced == denied && finish(acquire(), true) { current(connection) } == denied)
        let cancelled = try await Task { @MainActor in
            let held = try acquire()
            withUnsafeCurrentTask { $0?.cancel() }
            return finish(held, true)
        }.value
        let late = try await Task { @MainActor in
            try finish(acquire(), true) {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }.value
        log.check("MPR13 cancellation before or during the final check releases exactly once without a hint",
            cancelled == silent && late == denied && !gate.isHeld)
        let lab = PhoneDiscovery.Purpose.lab
        let published = await lab.reply(to: original) { publications += 1; return request }
        var labEvents: [String] = []
        lab.finish(becameReady: true) { labEvents.append("released") } current: { true } hint: { labEvents.append("hint") }
        log.check("MPR14 lab publication is unchanged and never triggers refresh",
            published == request && publications == 1 && labEvents == silent)
    }
}

private struct PickerRefreshFixture {
    let computer: LinkPublicKey
    let phone: LinkPublicKey
    let peer: LinkPublicKey
    let data: URL
    let config: URL

    init(_ home: URL) throws {
        computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        peer = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        data = home.appendingPathComponent("data")
        config = home.appendingPathComponent("config")
        try PrivateStorage.ensureDirectory(data.appendingPathComponent("machine/upgrade"))
        try PrivateStorage.ensureDirectory(config)
        let pairs = """
        {"v":1,"wipe":2,"pairings":5,"retired":[],"devices":[
        {"key":"\(phone.hex)","paired":5,"name":"Phone","pairing":4,"counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":2},
        {"key":"\(peer.hex)","paired":6,"name":"Peer","pairing":5,"counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":2}]}
        """
        try PhonePrivateFile.write(Data(pairs.utf8), data.appendingPathComponent(LinkFile.pairings.rawValue))
    }

    func caller(_ id: String, other: Bool = false) -> PhoneRequestContext {
        .init(device: other ? peer : phone, requestID: id, pairingGeneration: other ? 5 : 4,
              wipeGeneration: 2, validity: PhoneRequestValidity())
    }

    func source(_ context: PhoneRequestContext, owner: PhoneRequestValidity = PhoneRequestValidity(),
                checkpoint: @escaping @Sendable (PhoneOperationActivation.Phase) throws -> Void = { _ in }) throws
        -> PhoneOperationActivation {
        try .fixture(root: data, configuration: config, local: data, computer: computer, context: context,
                     checkpoint: checkpoint, owner: { try owner.check() })
    }
}
