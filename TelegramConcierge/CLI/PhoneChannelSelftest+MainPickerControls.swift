import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func mainPickerArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainPickerControlsGroup],
                               by: LinkText.same)
    }

    // Public, synthetic inputs only. Exercise the comparisons on either side
    // of the writer without constructing a service, registration or ticket.
    @MainActor static func mainPickerControls(_ log: TransportLog) throws {
        typealias Query = PhonePickerRead.Query
        typealias Access = PickerService.Access
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        log.check("MPC01 direct private invocation only",
            mainPickerArguments(args, image: image, environment: env) &&
            !mainPickerArguments(args + ["--child"], image: image, environment: env) &&
            !mainPickerArguments(args, image: image, environment: [:]) &&
            !groups.contains(mainPickerControlsGroup))

        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let other = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let target = try AssistantIdentity(id: "default", generation: "ac000001-1234-4567-8123-456789abcdef", key: computer)
        let scope = PickerService.Scope(computer: computer, target: target)
        let authority = UpgradeAuthority.phone(device: phone.hex, pairing: String(repeating: "a", count: 32),
                                               generation: 4, link: computer.hex, wipe: 2)
        func caller(_ id: String) -> PhoneRequestContext {
            .init(device: phone, requestID: id, pairingGeneration: 4, wipeGeneration: 2, validity: PhoneRequestValidity())
        }
        let read = caller("read")
        let request = try AssistantDiscovery.pickerRequest(id: read.requestID)
        let original = try ControlMessage(content: #"{"t":"state","id":"read","v":1,"sections":{"providers":{"list":[]}}}"#)
        let reader = try Access.phone(scope: scope, authority: authority, context: read)
        let query = try Query.main(request, context: read, assistant: computer, access: reader)
        let basis = try PickerBasis(computer: computer, target: target, basis: String(repeating: "b", count: 64))
        let model = try PickerModel(id: "sample", label: "Sample", efforts: [.low, .high], defaultEffort: .low)
        let row = try PickerProvider(id: "openai", label: "OpenAI", model: model.id, effort: .low, models: [model])
        let initial = try PickerSnapshot(context: basis, providers: [row], active: row.id)
        func reply(_ value: PickerSnapshot, during: () -> Void = {}) -> ControlMessage {
            query.reply(to: original, for: request, assistant: computer, association: nil,
                        context: read, access: reader, lifetime: PhoneRequestValidity(), check: {}) {
                during()
                return value
            }
        }
        let state = reply(initial)
        let shown = try AssistantDiscovery.snapshot(in: state, for: request, assistant: computer,
                                                     computerKey: computer, target: target)
        log.check("MPC02 the selected main owner supplies the exact picker scope",
            shown == initial && query.scope == scope && state.value("sections")?.member("assistants") == nil)

        let submit = caller("choose")
        let writer = try Access.phone(scope: scope, authority: authority, context: submit)
        let choice = try HostContractPickerV2.operation("choice", initial, row.id, model.id, .high)
        let command = try choice.request(id: submit.requestID, pairing: submit.pairingGeneration)
        let decoded = try AssistantOperation(request: command, assistant: computer, pairing: submit.pairingGeneration)
        let ready = try PhoneOperationStore.record("ready")
        func matches(_ access: Access, _ current: Data, _ reopened: Data) -> Bool {
            PhonePickerDispatch.matches(decoded, context: submit, access: access, seal: current, reopened: reopened)
        }
        log.check("MPC03 a separate numbered callback matches the advertised choice and reopened seal",
            decoded.matches(initial) && matches(writer, ready, ready))

        let intent = PickerIntent(decoded, authority: authority)
        guard let id = intent.receiptID(for: decoded) else { throw PhoneRequestValidity.Revoked() }
        let waiting = PickerReceipt(id: id, body: intent.body)
        let pending = try PickerSnapshot(context: basis, providers: [row], active: row.id, change: waiting.change(for: scope))
        let busy = try AssistantDiscovery.snapshot(in: reply(pending), for: request, assistant: computer)
        let result = try AssistantOperationResult(for: decoded, code: .pending).reply(to: command)
        let received = try AssistantOperationResult(reply: result, for: command, assistant: computer, pairing: 4)
        log.check("MPC04 a staged choice stays pending while the current effort remains active",
            received.code == .pending && busy?.change?.operationID == decoded.operationID &&
            busy?.change?.status == .pending && busy?.change?.selection.effort == .high &&
            busy?.providers.first?.effort == .low)

        let next = try AssistantIdentity(id: target.id, generation: "ac000002-1234-4567-8123-456789abcdef", key: computer)
        let changed = PickerService.Scope(computer: computer, target: next)
        let replacement = try Access.phone(scope: changed, authority: authority, context: submit)
        let retry = try decoded.request(id: "retry", pairing: 4)
        let wrongChange = try waiting.change(for: changed)
        log.check("MPC05 a replacement generation and another submission cannot inherit the first result",
            !matches(replacement, ready, ready) && wrongChange == nil &&
            (try? AssistantOperationResult(reply: result, for: retry, assistant: computer, pairing: 4)) == nil)
        let preparing = try PhoneOperationStore.record("preparing")
        log.check("MPC06 absent, unfinished and replaced seals fail closed",
            !matches(writer, Data(), Data()) && !matches(writer, preparing, preparing) &&
            !matches(writer, ready, preparing) && !matches(writer, preparing, ready))
        let unbound = Access(scope: scope, authority: authority)
        let extra = try AssistantIdentity(id: "work", generation: next.generation, key: other)
        let extraScope = PickerService.Scope(computer: computer, target: extra)
        let extraGrant = UpgradeAuthority.phone(device: phone.hex, pairing: String(repeating: "c", count: 32),
                                                generation: 4, link: other.hex, wipe: 2)
        let extraReader = try Access.phone(scope: extraScope, authority: extraGrant, context: read)
        let extraWriter = try Access.phone(scope: extraScope, authority: extraGrant, context: submit)
        let extraChoice = try AssistantOperation(operationID: choice.operationID, computer: computer,
                                                 target: extra, revision: nil, action: choice.action)
        log.check("MPC07 public fields alone and a copied callback cannot authorize either half",
            (try? Query.main(request, context: read, assistant: computer, access: unbound)) == nil &&
            (try? Query.main(request, context: caller("read"), assistant: computer, access: reader)) == nil &&
            !matches(unbound, ready, ready) && !PhonePickerDispatch.matches(decoded, context: caller("choose"),
                access: writer, seal: ready, reopened: ready) &&
            (try? Query.main(request, context: read, assistant: other, access: extraReader)) == nil &&
            !PhonePickerDispatch.matches(extraChoice, context: submit, access: extraWriter, seal: ready, reopened: ready))

        let connection = PhoneRequestValidity()
        let route = PhoneRequestValidity()
        func current(_ now: PhoneRequestValidity?) -> Bool {
            PhoneLinkService.pickerRouteCurrent(connection: connection, current: now, route: route)
        }
        let connected = current(connection)
        let replaced = current(PhoneRequestValidity())
        let disconnected = current(nil)
        route.revoke()
        log.check("MPC08 delivery requires the same uninterrupted connection and route",
            connected && !replaced && !disconnected && !current(connection))
        let legacy = try ControlMessage(content: #"{"t":"state_get","id":"read","sections":["providers"]}"#)
        let hosts = try PickerHostQuery(context: basis, model: "vendor/model").request(id: read.requestID)
        log.check("MPC09 no old-phone opt-in or proposed host lookup",
            [legacy, hosts].allSatisfy { (try? Query.main($0, context: read, assistant: computer, access: reader)) == nil })
        let stale = reply(initial) { read.validity.revoke() }
        submit.validity.revoke()
        log.check("MPC10 late revocation preserves the original state and stops Apply",
            stale == original && !matches(writer, ready, ready))
    }
}
