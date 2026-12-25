import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func pickerAssociationArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", pickerAssociationControlsGroup],
                               by: LinkText.same)
    }

    /// Public values only. Compare the same scope and pairing predicates as
    /// the reader without manufacturing a registration or a settings owner.
    @MainActor static func pickerAssociationControls(_ log: TransportLog) throws {
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        var marked = env
        marked["BRIGLIA_SELFTEST_ROLE"] = "1"
        log.check("PAC01 association controls require their own private process",
            pickerAssociationArguments(args, image: image, environment: env) &&
            !pickerAssociationArguments(args, image: image, environment: marked) &&
            !pickerAssociationArguments(args + ["--child"], image: image, environment: env) &&
            !pickerReadArguments(args, image: image, environment: env) &&
            !groups.contains(pickerAssociationControlsGroup))

        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let assistant = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let phone = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let device = try LinkPublicKey(hex: "e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13")
        let other = try LinkPublicKey(hex: "2f8bde4d1a07209355b4a7250a5c5128e88b84bddc619ab7cba8d569b240efe4")
        let target = try AssistantIdentity(id: "desk", generation: "desk-1", key: assistant)
        let scope = PickerService.Scope(computer: computer, target: target)
        let link = try LinkAssociation(computer: computer, mainPhone: phone, mainPairing: 7, target: target, device: device)
        func matches(_ original: LinkAssociation?, _ selected: LinkAssociation?, profile: String = "desk",
                     generation: String? = "desk-1", key: LinkPublicKey? = nil, signer: LinkPublicKey? = nil) -> Bool {
            PhoneOperationActivation.matchesPicker(scope, profile: profile, generation: generation,
                assistant: key ?? assistant, device: signer ?? device, original: original, selected: selected)
        }

        let active = try associationMembership(computer, phone, pairing: 7)
        let local = associationPairings(link)
        @Sendable func committed(_ main: MainMembership, _ association: LinkAssociation,
                                 pairing: Int64 = 3, wipe: Int64 = 2) -> Bool {
            AssistantLink.matchesDelegatedPairing(local, authority: .init(main: main, target: target),
                assistant: assistant, association: association, device: device, pairing: pairing, wipe: wipe)
        }
        let standalone = try AssistantLink.storedPairings(local)
        log.check("PAC02 exact extra and independent main and local pairing epochs match",
            matches(link, link) && committed(active, link) && standalone.devices.isEmpty && standalone.wipe == 2)
        let removed = try associationMembership(computer, phone, pairing: nil)
        log.check("PAC03 main removal defeats an unchanged extra record and a prior positive decision",
            removed.retired.contains(phone) && !committed(removed, link))
        let later = try associationMembership(computer, phone, pairing: 8)
        let repaired = try LinkAssociation(computer: computer, mainPhone: phone, mainPairing: 8, target: target, device: device)
        log.check("PAC04 new main epoch cannot replace the original or reuse the local record",
            !matches(link, repaired) && !committed(later, link) && !committed(later, repaired))
        let switched = try LinkAssociation(computer: computer, mainPhone: other, mainPairing: 7, target: target, device: device)
        let alternate = try associationMembership(computer, other, pairing: 7)
        log.check("PAC05 even an active replacement main signer cannot take over this inquiry",
            !matches(link, switched) && !committed(alternate, link) && !committed(alternate, switched))
        let next = try AssistantIdentity(id: target.id, generation: "desk-2", key: assistant)
        let stale = try LinkAssociation(computer: computer, mainPhone: phone, mainPairing: 7, target: next, device: device)
        log.check("PAC06 profile and generation bind both the running extra and the association",
            !matches(link, link, profile: "other") && !matches(link, link, generation: nil) &&
            !matches(link, link, generation: next.generation) && !matches(stale, stale))
        let foreign = try LinkAssociation(computer: other, mainPhone: phone, mainPairing: 7, target: target, device: device)
        let first = try AssistantIdentity(id: "default", generation: "main-1", key: computer)
        log.check("PAC07 no computer, main or assistant key substitution",
            !matches(foreign, foreign) && !matches(link, link, key: other) &&
            !PhoneOperationActivation.matchesPicker(.init(computer: computer, target: first), profile: first.id,
                generation: first.generation, assistant: computer, device: device, original: link, selected: link))
        let replaced = try LinkAssociation(computer: computer, mainPhone: phone, mainPairing: 7, target: target, device: other)
        log.check("PAC08 replacement extra device cannot borrow an unchanged parent",
            !matches(link, replaced) && !matches(replaced, replaced) && !matches(link, link, signer: other))
        log.check("PAC09 neither a different local pairing nor a new wipe is current",
            !committed(active, link, pairing: 7) && !committed(active, link, wipe: 3))
        log.check("PAC10 standalone stays separate in both directions",
            matches(nil, nil) && !matches(nil, link) && !matches(link, nil))

        let request = try AssistantDiscovery.pickerRequest(id: "inherited")
        let legacy = #"{"t":"state","id":"inherited","v":1,"sections":{"providers":{"list":[]}}}"#
        let original = try ControlMessage(content: legacy)
        let basis = try PickerBasis(computer: computer, target: target, basis: String(repeating: "b", count: 64))
        let model = try PickerModel(id: "desk-model", label: "Desk model", efforts: [.low], defaultEffort: .low)
        let provider = try PickerProvider(id: "openai", label: "OpenAI", model: model.id, effort: .low, models: [model])
        let cached = try PickerSnapshot(context: basis, providers: [provider], active: provider.id)
        let decorated = try AssistantDiscovery.adding(cached, to: original, for: request)
        let decoded = try AssistantDiscovery.snapshot(in: decorated, for: request, assistant: assistant,
                                                       computerKey: link.computer, target: link.target)
        let beforeRemoval = TransportFlag()
        let beforeRestore = TransportFlag()
        let validity = PhoneRequestValidity(permission: PhonePermission(check: {
            committed(beforeRemoval.isOn || !beforeRestore.isOn ? active : removed, link)
        }))
        let context = PhoneRequestContext(device: device, requestID: "inherited", pairingGeneration: 3,
                                          wipeGeneration: 2, validity: validity)
        let authority = UpgradeAuthority.phone(device: device.hex, pairing: String(repeating: "a", count: 32),
                                               generation: 3, link: assistant.hex, wipe: 2)
        let access = try PickerService.Access.phone(scope: scope, authority: authority, context: context)
        let query = PhonePickerRead.Query(request: request, device: device, pairing: 3, wipe: 2, scope: scope)
        var reads = 0
        var checks = 0
        func unregistered(_ claim: LinkAssociation?) -> ControlMessage {
            query.reply(to: original, for: request, assistant: assistant, association: claim, context: context,
                        access: access, lifetime: PhoneRequestValidity(), check: { checks += 1 }) {
                reads += 1
                return cached
            }
        }
        log.check("PAC11 matching public evidence cannot authorize even a correctly scoped cached snapshot",
            decoded == cached && [link, repaired, switched, stale, replaced, foreign].allSatisfy {
                LinkText.same(unregistered($0).encoded(), legacy)
            } && checks == 0 && reads == 0)
        beforeRemoval.turnOff()
        let revoked = (try? access.stillValid()) == nil
        beforeRestore.turnOff()
        log.check("PAC12 restored membership cannot revive the callback by stripping its association",
            revoked && committed(active, link) && !context.validity.isValid && unregistered(nil) == original &&
            unregistered(link) == original && checks == 0 && reads == 0 && cached.change == nil &&
            cached.providers == [provider] && cached.active == provider.id && !AssistantDiscovery.wantsDirectory(request))
    }

    private static func associationMembership(_ computer: LinkPublicKey, _ phone: LinkPublicKey,
                                               pairing: Int64?) throws -> MainMembership {
        let rows = pairing.map {
            #"{"key":"\#(phone.hex)","name":"Main","paired":10,"pairing":\#($0),"counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":1}"#
        } ?? ""
        let retired = pairing == nil ? "\"\(phone.hex)\"" : ""
        let document = #"{"v":1,"wipe":1,"pairings":8,"devices":[\#(rows)],"retired":[\#(retired)]}"#
        return try MainMembership(computer: computer, pairings: Array(document.utf8))
    }

    private static func associationPairings(_ link: LinkAssociation) -> [UInt8] {
        let fields = LinkJSON.object([
            .init("computer", .string(link.computer.hex)), .init("mainPhone", .string(link.mainPhone.hex)),
            .init("mainPairing", .integer(link.mainPairing)), .init("target", link.target.json),
            .init("device", .string(link.device.hex))
        ])
        let pairing = LinkJSON.object([.init("value", .integer(3)), .init("association", fields)])
        let checksum = RuntimeFS.sha256(Data(LinkJSON.array([pairing]).encoded().utf8))
        let row = #"{"key":"\#(link.device.hex)","name":"Extra","paired":20,"pairing":\#(pairing.encoded()),"counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":2}"#
        return Array(#"{"v":1,"wipe":2,"pairings":3,"devices":[\#(row)],"retired":[],"bindings":"\#(checksum)"}"#.utf8)
    }
}
