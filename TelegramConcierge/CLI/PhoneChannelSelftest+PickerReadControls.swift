import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func pickerReadArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", pickerReadControlsGroup], by: LinkText.same)
    }

    /// Exercise the callback's decision and gate with public inputs only.
    /// No Link registration, manager, settings store, relay or owner override.
    @MainActor static func pickerReadControls(_ log: TransportLog) async throws {
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        var marked = env
        marked["BRIGLIA_SELFTEST_ROLE"] = "1"
        log.check("PRC01 private singleton excludes batches, children and peer roles",
            pickerReadArguments(args, image: image, environment: env) &&
            !pickerReadArguments(args + ["--child"], image: image, environment: env) &&
            !pickerReadArguments(args, image: image, environment: marked) &&
            !pickerReadArguments(args, image: image, environment: [:]) &&
            !groups.contains(pickerReadControlsGroup))
        let discovery = PhoneDiscovery()
        log.check("PRC02 no default opt-in or discovery admission",
            discovery.active == nil && discoveryService == nil)
        let sample = try PickerReadSample()
        try sample.responses(log)
        try sample.refusals(log)
        try await sample.lifetimes(log)
    }
}

@MainActor
private struct PickerReadSample {
    typealias Query = PhonePickerRead.Query
    typealias Window = PhonePickerRead.Window
    typealias Signal = PhoneRequestValidity
    typealias Denied = PhoneRequestValidity.Revoked
    let computer: LinkPublicKey
    let assistant: LinkPublicKey
    let device: LinkPublicKey
    let other: LinkPublicKey
    let scope: PickerService.Scope
    let request: ControlMessage
    let original: ControlMessage
    let caller: PhoneRequestContext
    let access: PickerService.Access
    let receipt: PickerReceipt
    let snapshot: PickerSnapshot

    init() throws {
        computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        assistant = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        device = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        other = try LinkPublicKey(hex: "e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13")
        let work = try AssistantIdentity(id: "work", generation: "ac000002-1234-4567-8123-456789abcdef", key: assistant)
        scope = .init(computer: computer, target: work)
        request = try AssistantDiscovery.pickerRequest(id: "read")
        original = try ControlMessage(content: #"{"t":"state","id":"read","v":1,"sections":{"providers":{"list":[{"id":"openai","active":true}]}}}"#)
        caller = PhoneRequestContext(device: device, requestID: "read", pairingGeneration: 3,
                                     wipeGeneration: 2, validity: Signal())
        let pairing = ConversationManager.pairingID(assistant: assistant.hex, phone: device, generation: 3,
                                                     pairedAt: 123, resetEpoch: PhoneLinkEpoch.none)
        let publicFields = UpgradeAuthority.phone(device: device.hex, pairing: pairing, generation: 3,
                                                   link: assistant.hex, wipe: 2)
        access = try .phone(scope: scope, authority: publicFields, context: caller)
        let basis = try PickerBasis(computer: computer, target: work, basis: String(repeating: "a", count: 64))
        let model = try PickerModel(id: "work-model", label: "Work model", efforts: [.low, .high], defaultEffort: .low)
        let provider = try PickerProvider(id: "openai", label: "OpenAI", model: model.id, effort: .low, models: [model])
        let choice = try PickerSelection(provider: provider.id, model: model.id, effort: .high)
        let operation = try AssistantOperation(operationID: "waiting", computer: computer, target: work, revision: nil,
            action: .pick(.init(basis: basis.basis, selection: choice)))
        receipt = PickerReceipt(id: "waiting", body: operation.json.encoded())
        snapshot = try PickerSnapshot(context: basis, providers: [provider], active: provider.id,
                                      change: receipt.change(for: scope))
    }

    func query(_ message: ControlMessage) -> Query {
        Query(request: message, device: device, pairing: 3, wipe: 2, scope: scope)
    }

    func responses(_ log: TransportLog) throws {
        let expected = try AssistantDiscovery.adding(snapshot, to: original, for: request)
        var reads = 0
        var checks = 0
        func answer(_ message: ControlMessage, _ state: ControlMessage) -> ControlMessage {
            query(message).reply(to: state, for: message, assistant: assistant, association: nil,
                                 context: caller, access: access, lifetime: Signal(), check: { checks += 1 }) {
                reads += 1
                return snapshot
            }
        }
        let result = answer(request, original)
        let decoded = try AssistantDiscovery.snapshot(in: result, for: request, assistant: assistant,
                                                       computerKey: computer, target: scope.target)
        log.check("PRC03 exact extra scope preserves the legacy list, efforts and pending selection",
            result == expected && decoded == snapshot && reads == 1 && checks == 2 &&
            result.value("sections")?.member("assistants") == nil)
        let old = try ControlMessage(content: #"{"t":"state_get","id":"read","sections":["providers"]}"#)
        let unknown = try ControlMessage(content: #"{"t":"state_get","id":"read","sections":["providers"],"caps":["picker_v1"]}"#)
        log.check("PRC04 old clients retain exact bytes without a snapshot read",
            answer(old, original) == original && answer(unknown, original) == original && reads == 1)

        let mixed = try ControlMessage(content: #"{"t":"state_get","id":"read","sections":["assistants","providers","status"],"caps":["picker_v2","push_route_v1"]}"#)
        let legacy = try ControlMessage(content: #"{"t":"state","id":"read","v":1,"sections":{"assistants":{"lines":[]},"providers":{"list":[]},"status":{"activity":"idle"}}}"#)
        let all = answer(mixed, legacy)
        let decorated = try AssistantDiscovery.adding(snapshot, to: legacy, for: mixed)
        let pushed = try AssistantDiscovery.addingPushRoute(to: all, for: mixed)
        log.check("PRC05 additional sections survive and push remains independently negotiable",
            all == decorated && reads == 2 && pushed.value("sections")?.member("assistants")?.member("computer") == nil)
        let both = try ControlMessage(content: #"{"t":"state_get","id":"read","sections":["assistants","providers","status"],"caps":["picker_v2","computer_v1"]}"#)
        let hosts = try PickerHostQuery(context: snapshot.context, model: "vendor/model").request(id: "read")
        log.check("PRC06 no computer admission, missing section or proposed host lookup",
            answer(both, legacy) == legacy && answer(mixed, original) == original &&
            !query(hosts).matches(hosts, caller, assistant: assistant, association: nil) && reads == 2)

        let stale = try ControlMessage(content: #"{"t":"state","id":"other","v":1,"sections":{"providers":{"list":[]}}}"#)
        let version = try ControlMessage(content: #"{"t":"state","id":"read","v":2,"sections":{"providers":{"list":[]}}}"#)
        let omitted = try ControlMessage(content: #"{"t":"state","id":"read","v":1,"sections":{"providers":{"omitted":"too_large"}}}"#)
        log.check("PRC07 stale, incompatible, omitted and already extended states stay byte identical",
            [stale, version, omitted, result].allSatisfy { answer(request, $0) == $0 } && reads == 2)
        let list = LinkJSON.array([.string(String(repeating: "x", count: 23_800))])
        let providers = LinkJSON.object([.init("list", list)])
        let large = try ControlMessage(.state, [.init("id", .string("read")), .init("v", .integer(1)),
            .init("sections", .object([.init("providers", providers)]))])
        log.check("PRC08 over budget returns the full original response",
            answer(request, large) == large && reads == 3 && (try? AssistantDiscovery.adding(snapshot, to: large, for: request)) == nil)
    }

    func refusals(_ log: TransportLog) throws {
        let read = query(request)
        let inherited = try LinkAssociation(computer: computer, mainPhone: other, mainPairing: 1,
                                             target: scope.target, device: device)
        let changed = try ControlMessage(content: #"{"t":"state_get","id":"read","sections":["providers"],"caps":["picker_v2"],"provider":"openai"}"#)
        log.check("PRC09 same id with different bytes, link or unsupported association fails",
            !read.matches(changed, caller, assistant: assistant, association: nil) &&
            !read.matches(request, caller, assistant: computer, association: nil) &&
            !read.matches(request, caller, assistant: assistant, association: inherited))
        func context(_ key: LinkPublicKey, id: String = "read", pairing: Int64 = 3, wipe: Int64 = 2) -> PhoneRequestContext {
            .init(device: key, requestID: id, pairingGeneration: pairing, wipeGeneration: wipe, validity: caller.validity)
        }
        let wrong = [context(other), context(device, id: "later"), context(device, pairing: 4), context(device, wipe: 3)]
        log.check("PRC10 signer, request id, pairing and wipe must all match",
            wrong.allSatisfy { !read.matches(request, $0, assistant: assistant, association: nil) })
        var reads = 0
        let copy = PhoneRequestContext(device: device, requestID: "read", pairingGeneration: 3, wipeGeneration: 2, validity: Signal())
        let copied = read.reply(to: original, for: request, assistant: assistant, association: nil, context: copy,
                                access: access, lifetime: Signal(), check: {}) { reads += 1; return snapshot }
        log.check("PRC11 equal context values cannot substitute another transport lifetime",
            copy == caller && copied == original && reads == 0)
        let first = try AssistantIdentity(id: "default", generation: "first", key: computer)
        let next = try AssistantIdentity(id: scope.target.id, generation: "next", key: assistant)
        func refused(_ computer: LinkPublicKey, _ target: AssistantIdentity) throws -> Bool {
            guard try receipt.change(for: .init(computer: computer, target: target)) == nil else { return false }
            let basis = try PickerBasis(computer: computer, target: target, basis: snapshot.context.basis)
            let foreign = try PickerSnapshot(context: basis, providers: snapshot.providers, active: snapshot.active)
            return read.reply(to: original, for: request, assistant: assistant, association: nil, context: caller,
                              access: access, lifetime: Signal(), check: {}) { reads += 1; return foreign } == original
        }
        let rejected = try refused(computer, first) && refused(computer, next) && refused(other, scope.target)
        log.check("PRC12 no cross-assistant, replacement generation or foreign computer snapshot",
            rejected && reads == 3)
        let denied = read.reply(to: original, for: request, assistant: assistant, association: nil, context: caller,
                                access: access, lifetime: Signal(), check: { throw Denied() }) { reads += 1; return snapshot }
        let missing = read.reply(to: original, for: request, assistant: assistant, association: nil, context: caller,
                                 access: access, lifetime: Signal(), check: {}) { throw PickerService.Refusal(.unavailable) }
        var current = true
        let stale = read.reply(to: original, for: request, assistant: assistant, association: nil, context: caller,
                               access: access, lifetime: Signal(), check: { if !current { throw Denied() } }) {
            current = false
            return snapshot
        }
        log.check("PRC13 owner denial, late withdrawal and unavailable projection keep original bytes",
            denied == original && missing == original && !current && stale == original && reads == 3)
    }

    func lifetimes(_ log: TransportLog) async throws {
        let read = query(request)
        let gate = SettingsCommitGate()
        let live = Signal()
        guard let window = Window(gate, lifetime: live) else { throw Denied() }
        defer { window.end() }
        let bytes = original.encoded()
        let before = snapshot.json.encoded()
        let busy = Window(gate, lifetime: Signal()) == nil
        let wrongTask = await Task { @MainActor in (try? window.check()) == nil }.value
        log.check("PRC14 nonqueueing gate belongs to the callback task",
            busy && wrongTask && gate.queued == 0 && (try? window.check()) != nil)

        var reads = 0
        func reply(_ lifetime: Signal, during: () -> Void) -> ControlMessage {
            read.reply(to: original, for: request, assistant: assistant, association: nil, context: caller,
                       access: access, lifetime: lifetime, check: window.check) {
                reads += 1
                during()
                return snapshot
            }
        }
        let lost = Signal()
        lost.revoke()
        let revoked = Signal()
        log.check("PRC15 revocation before or during a read withholds the picker",
            reply(lost, during: {}) == original && reads == 0 &&
            reply(revoked, during: { revoked.revoke() }) == original && reads == 1)
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return read.reply(to: original, for: request, assistant: assistant, association: nil,
                              context: caller, access: access, lifetime: live, check: {}) { snapshot }
        }.value
        log.check("PRC16 cancellation returns the original and does not cancel the parent",
            cancelled == original && !Task.isCancelled && live.isValid)
        let closed = reply(live) {
            gate.closeAdmission(reason: "replacement")
            gate.reopenAdmission()
        }
        log.check("PRC17 close and reopen cannot revive an in-flight reply",
            closed == original && !live.isValid && (try? window.check()) == nil && reads == 2)
        window.end()
        let pending = try receipt.change(for: scope)
        log.check("PRC18 no route change, message rewrite, leaked waiter or directory admission",
            !gate.isHeld && gate.queued == 0 && gate.reentryRefusals == 0 && caller.validity.isValid &&
            LinkText.same(bytes, original.encoded()) && LinkText.same(before, snapshot.json.encoded()) &&
            pending == snapshot.change && pending?.status == .pending && snapshot.providers.first?.effort == .low &&
            pending?.selection.effort == .high && !AssistantDiscovery.wantsDirectory(request))
    }
}
