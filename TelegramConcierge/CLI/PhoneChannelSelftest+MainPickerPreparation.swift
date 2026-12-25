import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func mainPickerPreparationArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainPickerPreparationGroup],
                               by: LinkText.same)
    }

    // No manager, service, registration or settings owner. Exercise the
    // wire predicates and the existing descriptor-based activation fixture.
    @MainActor static func mainPickerPreparationControls(_ log: TransportLog) async throws {
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        log.check("MPP01 preparation is a separate direct invocation",
            mainPickerPreparationArguments(args, image: image, environment: env) &&
            !mainPickerPreparationArguments(args + ["--child"], image: image, environment: env) &&
            !mainPickerArguments(args, image: image, environment: env) &&
            !groups.contains(mainPickerPreparationGroup))

        let home = try operationFixtureBase().appendingPathComponent("picker-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try PickerPreparationFixture(home.appendingPathComponent("restart"))
        try fixture.messages(log)
        try await fixture.installation(log)
        let fresh = try PickerPreparationFixture(home.appendingPathComponent("first"))
        try await fresh.firstUse(log)
    }
}

private struct PickerPreparationFixture: Sendable {
    typealias Activation = PhoneOperationActivation
    typealias Store = PhoneOperationStore
    typealias Denied = PhonePrivateFile.Unknown
    let computer: LinkPublicKey
    let phone: LinkPublicKey
    let root: URL
    let config: URL
    let pick: AssistantOperation
    var seal: URL { config.appendingPathComponent(Store.installation) }
    var folder: URL { root.appendingPathComponent("machine").appendingPathComponent(Store.folder) }
    var index: URL { folder.appendingPathComponent(Store.index) }
    var head: URL { root.appendingPathComponent(Store.confirmed) }

    init(_ home: URL) throws {
        computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        root = home.appendingPathComponent("data")
        config = home.appendingPathComponent("config")
        try PrivateStorage.ensureDirectory(root.appendingPathComponent("machine/upgrade"))
        try PrivateStorage.ensureDirectory(config)
        let document = """
        {"v":1,"wipe":2,"pairings":4,"retired":[],"devices":[
        {"key":"\(phone.hex)","paired":5,"name":"Phone","pairing":4,
        "counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":2}]}
        """
        try PhonePrivateFile.write(Data(document.utf8), root.appendingPathComponent(LinkFile.pairings.rawValue))
        let target = try AssistantIdentity(id: "default", generation: "ac000001-1234-4567-8123-456789abcdef", key: computer)
        pick = try AssistantOperation(operationID: "selection", computer: computer, target: target, revision: nil,
            action: .pick(.init(basis: String(repeating: "a", count: 64),
                                selection: .init(provider: "openai", model: "sample", effort: .high))))
    }

    func caller(_ id: String = "directory", pairing: Int64 = 4, wipe: Int64 = 2) -> PhoneRequestContext {
        .init(device: phone, requestID: id, pairingGeneration: pairing, wipeGeneration: wipe, validity: PhoneRequestValidity())
    }

    @MainActor func messages(_ log: TransportLog) throws {
        let context = caller()
        let request = try AssistantDiscovery.directoryRequest(id: context.requestID)
        func accepts(_ value: ControlMessage) -> Bool { PhoneDiscovery.preparationRequest(value, context) }
        func valid(_ value: ControlMessage) -> Bool {
            PhoneDiscovery.validPreparationReply(value, for: request, context: context)
        }
        func state(_ sections: String, id: String = "directory", version: Int = 1) throws -> ControlMessage {
            try ControlMessage(content: #"{"t":"state","id":"\#(id)","v":\#(version),"sections":\#(sections)}"#)
        }
        let solo = #"{"assistants":{"lines":[]}}"#
        let empty = try state(solo)
        let lines = try state(#"{"assistants":{"lines":["One · Two","Three"]}}"#)
        log.check("MPP02 exact directory inquiry accepts empty and populated legacy lines",
            accepts(request) && valid(empty) && valid(lines))

        let old = try ControlMessage(content: #"{"t":"state_get","id":"directory","sections":["assistants"]}"#)
        let read = try AssistantDiscovery.pickerRequest(id: context.requestID)
        let command = try pick.request(id: context.requestID, pairing: context.pairingGeneration)
        let basis = try PickerBasis(computer: computer, target: pick.target, basis: String(repeating: "a", count: 64))
        let host = try PickerHostQuery(context: basis, model: "vendor/model").request(id: context.requestID)
        log.check("MPP03 legacy, picker, numbered choice and host query cannot request preparation",
            [old, read, command, host].allSatisfy { !accepts($0) })

        let variants = [
            #"{"sections":["assistants","providers"],"caps":["computer_v1","picker_v2"]}"#,
            #"{"sections":["assistants","status"],"caps":["computer_v1"]}"#,
            #"{"sections":["assistants","assistants"],"caps":["computer_v1"]}"#,
            #"{"sections":["assistants"],"caps":["computer_v1","computer_v1"]}"#,
            #"{"sections":["assistants"],"caps":["computer_v1","updates_ui"]}"#,
            #"{"sections":["assistants"],"caps":["computer_v1"],"provider":"openai"}"#,
            #"{"sections":["assistants"],"caps":["computer_v1"],"server":"server"}"#
        ]
        let ambiguous = try variants.map { fields in
            try ControlMessage(content: #"{"t":"state_get","id":"directory","# + String(fields.dropFirst()))
        }
        log.check("MPP04 an included capability alone cannot prepare a store",
            ambiguous.allSatisfy { AssistantDiscovery.wantsDirectory($0) && !accepts($0) })
        let invalid = try [
            state(solo, id: "another"), state(solo, version: 2), state(#"{"assistants":{"omitted":"too_large"}}"#),
            state(#"{"assistants":{"lines":[1]}}"#), state(#"{"assistants":{"lines":[],"computer":{}}}"#),
            state(#"{"assistants":{"lines":[]},"providers":{"list":[]}}"#)
        ]
        log.check("MPP05 stale, omitted, malformed or decorated states are never preparation inputs",
            invalid.allSatisfy { !valid($0) } && !valid(request))
        let stale = try AssistantDiscovery.directoryRequest(id: "previous")
        let mismatched = !accepts(stale) && !PhoneDiscovery.preparationRequest(request, caller(pairing: 0))
        context.validity.revoke()
        log.check("MPP06 request correlation and a current caller are required through the reply",
            mismatched && !accepts(request) && !valid(lines))
    }

    func source(_ context: PhoneRequestContext,
                checkpoint: @escaping @Sendable (Activation.Phase) throws -> Void = { _ in }) throws -> Activation {
        try Activation.fixture(root: root, configuration: config, local: root, computer: computer,
                               context: context, checkpoint: checkpoint, owner: { try context.validity.check() })
    }

    func stamps() throws -> [String] {
        try [seal, index, head].map {
            guard let file = try PhonePrivateFile.info($0) else { throw Denied() }
            return PhonePublicIdentity.fileStamp(file)
        }
    }

    func installation(_ log: TransportLog) async throws {
        let fm = FileManager.default
        let read = try source(caller("read"))
        let choice = try source(caller("apply"))
        let firstRead: Void? = try? await read.reopen()
        let firstChoice = try? await choice.reopen(pick)
        log.check("MPP07 first use cannot come from a read or a numbered choice",
            try firstRead == nil && firstChoice == nil && Activation.needsPreparation(in: config) &&
                PhonePrivateFile.info(seal) == nil && !fm.fileExists(atPath: folder.path))

        let stale: Void? = try? await source(caller(pairing: 3)).prepare()
        let wiped: Void? = try? await source(caller(wipe: 1)).prepare()
        log.check("MPP08 previous pairing and wipe generations cannot start an intent",
            try stale == nil && wiped == nil && PhonePrivateFile.info(seal) == nil)

        let interrupted = caller()
        let attempt = try source(interrupted) { phase in
            if phase == .beforeReady { interrupted.validity.revoke() }
        }
        let stopped: Void? = try? await attempt.prepare()
        let incomplete = try? await source(caller("early")).reopen(pick)
        log.check("MPP09 loss at the ready rename leaves only a resumable intent",
            try stopped == nil && !interrupted.validity.isValid && incomplete == nil &&
                PhonePrivateFile.info(seal) != nil && Activation.needsPreparation(in: config))

        let fresh = caller("resume")
        try await source(fresh).prepare()
        fresh.validity.revoke()
        let ready = try Data(contentsOf: seal)
        let before = try stamps()
        log.check("MPP10 a new inquiry can finish the interrupted store and later inquiries skip it",
            try PhoneOperationStore.isReady(ready) && !Activation.needsPreparation(in: config))
        try await source(caller("standalone")).reopen(expectedSeal: ready)
        let submit = caller("numbered")
        let opened = try await source(submit).reopen(pick)
        guard let ticket = opened.store.activation else { throw Denied() }
        let key = PhoneEnrollmentKey(caller: phone, pairing: submit.pairingGeneration, computer: computer,
                                    operationID: pick.operationID, contents: Data(pick.json.encoded().utf8))
        try ticket.require(key, submit)
        log.check("MPP11 independent read and matching choice reopen the same installation without writes",
            try ticket.seal == ready && stamps() == before && (try? ticket.require(key, caller("numbered"))) == nil)

        // Use the fixture's sealed store to leave a real occupied page.
        // No settings writer, fallback authorizer or successful Apply is simulated.
        let binding = try PhoneOperationGuard.Binding(key, computer: computer)
        try opened.store.update(binding.slot, current: { submit.validity.isValid }) { saved -> (Void, Store.Entry?) in
            guard saved == nil else { throw Denied() }
            return ((), .init(slot: binding.slot, body: binding.body, scope: binding.body, state: .journal))
        }
        let occupied = try Data(contentsOf: index)
        let witness = try Data(contentsOf: head)
        try fm.removeItem(at: seal)
        let missing: Void? = try? await source(caller()).prepare()
        log.check("MPP12 missing seal on an occupied store cannot reset it",
            try missing == nil && PhonePrivateFile.info(seal) == nil && Data(contentsOf: index) == occupied)
        let broken = Data("damaged".utf8)
        try PhonePrivateFile.write(broken, seal)
        let corrupt: Void? = try? await source(caller()).prepare()
        log.check("MPP13 corrupt seal cannot be repaired by an inquiry",
            try corrupt == nil && (try? Activation.needsPreparation(in: config)) == nil &&
                Data(contentsOf: seal) == broken && Data(contentsOf: head) == witness)
        try PhonePrivateFile.write(ready, seal)
        try await copies(log, binding, ready)
    }

    /// The store in a new folder, as a backup or a move to another disk
    /// leaves it: first with all its pages, then with the index alone.
    func copies(_ log: TransportLog, _ picked: PhoneOperationGuard.Binding, _ ready: Data) async throws {
        let fm = FileManager.default
        let assistant = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let device = try LinkPublicKey(hex: "e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13")
        let connect = try AssistantOperation(operationID: "connect", computer: computer,
            target: .init(id: "work", generation: "row", key: nil), revision: 3, action: .enroll(device: device))
        let result = try AssistantOperationResult(for: connect, code: .applied,
            resolved: .init(id: "work", generation: "row", key: assistant), revision: 3)
        let key = PhoneEnrollmentKey(caller: phone, pairing: 4, computer: computer, operationID: connect.operationID,
                                    contents: Data(connect.json.encoded().utf8))
        func ledger(_ id: String) async throws -> DurablePhoneEnrollmentLedger {
            let context = caller(id)
            return try await DurablePhoneEnrollmentLedger(operations: source(context).reopen(connect), context: context)
        }
        let owner = try await ledger("connect")
        guard case .reserved = try owner.claim(key, current: { true }) else { throw Denied() }
        try owner.commit(key, result: result, current: { true })
        _ = try await source(caller("list")).reopenDirectory(expectedSeal: ready)

        let filled = try Data(contentsOf: index)
        let witness = try Data(contentsOf: head)
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        let slots = try [picked.slot, PhoneOperationGuard.Binding(key, computer: computer).slot]
        guard slots.allSatisfy({ files.contains("\($0.prefix(2)).json") }) else { throw Denied() }
        let previous = root.appendingPathComponent("previous")
        try fm.moveItem(at: folder, to: previous)
        func copy(_ names: [String]) throws {
            try PrivateStorage.ensureDirectory(folder)
            for name in names {
                try PhonePrivateFile.write(Data(contentsOf: previous.appendingPathComponent(name)),
                                           folder.appendingPathComponent(name))
            }
        }
        func unchanged() throws -> Bool {
            try Data(contentsOf: seal) == ready && Data(contentsOf: index) == filled && Data(contentsOf: head) == witness
        }

        try copy(files)
        let listed = try? await source(caller("restored")).reopenDirectory(expectedSeal: ready)
        var same = false
        if case .replay(let answer) = try await ledger("again").claim(key, current: { true }) { same = answer == result }
        let store = try await source(caller("choice")).reopen(pick).store
        let kept = try store.update(picked.slot, current: { true }) { saved -> (Bool, Store.Entry?) in
            (saved?.state == .journal && saved?.body == picked.body, nil)
        }
        log.check("MPP14 a complete copy opens and gives the same request its stored result, nothing runs twice",
            try listed != nil && same && kept && unchanged())

        try fm.removeItem(at: folder)
        try copy([Store.index])
        let partial = try? await source(caller("partial")).reopenDirectory(expectedSeal: ready)
        let claimed = try? await ledger("refused").claim(key, current: { true })
        var decided = false
        let bare = try? await source(caller("bare")).reopen(pick).store
        let chosen: Void? = try? bare?.update(picked.slot, current: { true }) { _ -> (Void, Store.Entry?) in
            decided = true
            return ((), nil)
        }
        let prepared: Void? = try? await source(caller("prepare")).prepare()
        log.check("MPP14a the index without its pages gives no list, decides nothing and is not set up anew",
            try partial == nil && claimed == nil && chosen == nil && !decided && unchanged() &&
                fm.contentsOfDirectory(atPath: folder.path) == [Store.index],
            "prepared=\(prepared != nil)")
    }

    @MainActor func firstUse(_ log: TransportLog) async throws {
        let context = caller()
        let request = try AssistantDiscovery.directoryRequest(id: context.requestID)
        let original = try ControlMessage(content: #"{"t":"state","id":"directory","v":1,"sections":{"assistants":{"lines":["One · Two"]}}}"#)
        let bytes = try Data(contentsOf: root.appendingPathComponent(LinkFile.pairings.rawValue))
        let stored = try AssistantLink.storedPairings(Array(bytes))
        guard let device = stored.devices.first, device.key == phone, try Activation.needsPreparation(in: config),
              PhoneDiscovery.validPreparationReply(original, for: request, context: context) else { throw Denied() }
        let grant = UpgradeAuthority.phone(device, link: computer.hex, epoch: PhoneLinkEpoch.none,
                                           wipe: stored.wipe, switchEpoch: nil)
        try await source(context).prepare()
        var publications = 0
        let reply = await PhoneDiscovery.Purpose.preparePicker(grant).reply(to: original) {
            publications += 1
            return request
        }
        context.validity.revoke()
        let ready = try Data(contentsOf: seal)
        let before = try stamps()
        try await source(caller("next")).reopen(expectedSeal: ready)
        log.check("MPP15 first use preserves the exact reply without publishing and survives callback exit",
            try publications == 0 && reply == original && !Activation.needsPreparation(in: config) && stamps() == before)
    }
}
