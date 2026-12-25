import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func extraPickerLiveArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", extraPickerLiveGroup], by: LinkText.same)
    }

    // Public inputs and in-memory documents only. No registration, live
    // service, provider configuration, settings owner or activation ticket.
    @MainActor static func extraPickerLive(_ log: TransportLog) async throws {
        typealias Grant = PhoneExtraPicker.Grant
        typealias Query = PhonePickerRead.Query
        typealias Access = PickerService.Access
        typealias Validity = PhoneRequestValidity
        let image = UpgradeService.executableURL.path
        let args = CommandLine.arguments
        let env = ProcessInfo.processInfo.environment
        log.check("EPL01 private direct invocation only",
            extraPickerLiveArguments(args, image: image, environment: env) &&
            !extraPickerLiveArguments(args + ["--child"], image: image, environment: env) &&
            !extraPickerLiveArguments(args, image: image, environment: [:]) &&
            !extraPickerLiveArguments(["/tmp/briglia"] + args.dropFirst(), image: "/tmp/briglia", environment: env) &&
            !mainPickerHostedArguments(args, image: image, environment: env) &&
            !groups.contains(extraPickerLiveGroup))

        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let assistant = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let parent = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let device = try LinkPublicKey(hex: "e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13")
        let other = try LinkPublicKey(hex: "2f8bde4d1a07209355b4a7250a5c5128e88b84bddc619ab7cba8d569b240efe4")
        let target = try AssistantIdentity(id: "desk", generation: "desk-1", key: assistant)
        let next = try AssistantIdentity(id: target.id, generation: "desk-2", key: assistant)
        let peer = try AssistantIdentity(id: "side", generation: "side-1", key: other)
        let main = try AssistantIdentity(id: "default", generation: "first", key: computer)
        let scope = PickerService.Scope(computer: computer, target: target)
        let link = try LinkAssociation(computer: computer, mainPhone: parent, mainPairing: 7, target: target, device: device)
        let repaired = try LinkAssociation(computer: computer, mainPhone: parent, mainPairing: 8, target: target, device: device)
        let authority = UpgradeAuthority.phone(device: device.hex, pairing: String(repeating: "a", count: 32),
                                               generation: 3, link: assistant.hex, wipe: 2)
        func caller(_ id: String, _ token: Validity = Validity(), signer: LinkPublicKey? = nil,
                    pairing: Int64 = 3, wipe: Int64 = 2) -> PhoneRequestContext {
            .init(device: signer ?? device, requestID: id, pairingGeneration: pairing, wipeGeneration: wipe, validity: token)
        }
        func grant(_ context: PhoneRequestContext, _ association: LinkAssociation?) -> Grant {
            Grant(computer: computer, assistant: assistant, profile: target.id, generation: target.generation,
                  association: association, context: context)
        }
        let pairing = Validity()
        let read = caller("providers", Validity(permission: PhonePermission(check: { pairing.isValid })))
        let request = try AssistantDiscovery.pickerRequest(id: read.requestID)
        let access = try Access.phone(scope: scope, authority: authority, context: read)
        let standalone = grant(read, nil)
        let delegated = grant(read, link)
        let query = try Query.extra(request, context: read, grant: standalone, selected: nil, access: access)
        let inherited = try Query.extra(request, context: read, grant: delegated, selected: link, access: access)
        log.check("EPL02 both extra grants resolve only the selected chat", query.scope == scope && inherited.scope == scope &&
            !PhoneDiscovery.preparationRequest(request, read) && !AssistantDiscovery.wantsDirectory(request))
        log.check("EPL03 no promotion to main or app access",
            (try? Query.main(request, context: read, assistant: assistant, access: access)) == nil &&
            !standalone.accepts(Access(scope: scope, authority: .app), context: read, selected: nil))
        log.check("EPL04 neither loss nor substitution of delegation can become standalone",
            !delegated.accepts(access, context: read, selected: nil) &&
            !delegated.accepts(access, context: read, selected: repaired) &&
            !standalone.accepts(access, context: read, selected: link))
        let wrong = [caller("providers"), caller("other", read.validity), caller("providers", read.validity, signer: other),
                     caller("providers", read.validity, pairing: 4), caller("providers", read.validity, wipe: 3)]
        log.check("EPL05 original transport, id, signer, pairing and wipe required",
            wrong.allSatisfy { !delegated.accepts(access, context: $0, selected: link) })
        let replacement = try Access.phone(scope: .init(computer: computer, target: next), authority: authority, context: read)
        let foreign = try Access.phone(scope: .init(computer: other, target: target), authority: authority, context: read)
        log.check("EPL06 replacement generation and foreign delegation refused",
            !standalone.accepts(replacement, context: read, selected: nil) &&
            !standalone.accepts(foreign, context: read, selected: nil) &&
            !delegated.accepts(foreign, context: read, selected: link))
        let legacy = try ControlMessage(content: #"{"t":"state_get","id":"providers","sections":["providers"]}"#)
        let state = try ControlMessage(content: #"{"t":"state","id":"providers","v":1,"sections":{"providers":{"list":[]}}}"#)
        let directory = try AssistantDiscovery.directoryRequest(id: read.requestID)
        let mixed = try ControlMessage(content: #"{"t":"state_get","id":"providers","sections":["providers"],"caps":["picker_v2","computer_v1"]}"#)
        log.check("EPL07 legacy, mixed and directory requests cannot start the extra picker",
            [legacy, mixed, directory].allSatisfy {
                (try? Query.extra($0, context: read, grant: standalone, selected: nil, access: access)) == nil &&
                    PhonePickerHosts.exact($0) == nil
            })
        let basis = try PickerBasis(computer: computer, target: target, basis: String(repeating: "b", count: 64))
        let model = try PickerModel(id: "sample", label: "Sample", efforts: [.low, .high], defaultEffort: .low)
        let row = try PickerProvider(id: "openai", label: "OpenAI", model: model.id, effort: .low, models: [model])
        let snapshot = try PickerSnapshot(context: basis, providers: [row], active: row.id)
        let op = try HostContractPickerV2.operation("choice", snapshot, row.id, model.id, .high)
        let submit = caller("apply")
        let writer = try Access.phone(scope: scope, authority: authority, context: submit)
        let command = try op.request(id: submit.requestID, pairing: 3)
        let decoded = try AssistantOperation(request: command, assistant: assistant, pairing: 3)
        let ready = try PhoneOperationStore.record("ready")
        let wrongSeal = try PhoneOperationStore.record("other")
        let unfinished = try PhoneOperationStore.record("preparing")
        func matches(_ operation: AssistantOperation, _ original: LinkAssociation?, _ selected: LinkAssociation?,
                     _ first: Data, _ reopened: Data) -> Bool {
            grant(submit, original).matches(operation, original: decoded, context: submit, access: writer,
                                            selected: selected, seal: first, reopened: reopened)
        }
        log.check("EPL08 standalone and delegated Apply need the ready seal and the extra key",
            matches(decoded, nil, nil, ready, ready) && matches(decoded, link, link, ready, ready) &&
            !PhonePickerDispatch.matches(decoded, context: submit, access: writer, seal: ready, reopened: ready))
        log.check("EPL09 absent, unfinished, unknown and replaced seals fail",
            !matches(op, nil, nil, Data(), Data()) && !matches(op, nil, nil, unfinished, unfinished) &&
            !matches(op, link, link, wrongSeal, wrongSeal) && !matches(op, link, link, ready, wrongSeal))
        let others = try [next, peer, main].map {
            try AssistantOperation(operationID: op.operationID, computer: computer, target: $0, revision: nil, action: op.action)
        }
        let changed = try HostContractPickerV2.operation(op.operationID, snapshot, row.id, model.id, .low)
        log.check("EPL10 no sibling, main, new generation, changed body or lost association dispatch",
            !matches(changed, nil, nil, ready, ready) &&
            others.allSatisfy { !matches($0, nil, nil, ready, ready) } && !matches(op, link, nil, ready, ready) &&
            !matches(op, link, repaired, ready, ready))
        let intent = PickerIntent(op, authority: authority)
        guard let id = intent.receiptID(for: op) else { throw Validity.Revoked() }
        let receipt = PickerReceipt(id: id, body: intent.body)
        let pending = try PickerSnapshot(context: basis, providers: [row], active: row.id, change: receipt.change(for: scope))
        let result = query.reply(to: state, for: request, assistant: assistant, association: nil,
                                 context: read, access: access, lifetime: Validity(), check: {}) { pending }
        let shown = try AssistantDiscovery.snapshot(in: result, for: request, assistant: assistant,
                                                     computerKey: computer, target: target)
        log.check("EPL11 current effort and waiting effort are distinct without computer discovery",
            shown == pending && shown?.change?.selection.effort == .high && shown?.providers.first?.effort == .low &&
            result.value("sections")?.member("assistants") == nil)
        log.check("EPL12 pending selection stays on the original generation",
            try [next, peer, main].allSatisfy { try receipt.change(for: .init(computer: computer, target: $0)) == nil })
        let old = query.reply(to: state, for: legacy, assistant: assistant, association: nil,
                              context: read, access: access, lifetime: Validity(), check: {}) { pending }
        let unregistered = inherited.reply(to: state, for: request, assistant: assistant, association: link,
                                          context: read, access: access, lifetime: Validity(), check: {}) { pending }
        log.check("EPL13 legacy bytes and unregistered association stay untouched", old == state && unregistered == state)
        try extraPickerJournal(log, intent: intent, operation: op, seal: ready, command: command, assistant: assistant)
        let proposal = try PickerHostQuery(context: basis, model: "vendor/proposed")
        let ask = try proposal.request(id: read.requestID)
        let original = try ControlMessage(.state, [.init("id", .string(read.requestID)), .init("v", .integer(1)),
            .init("sections", .object([.init("hosts", PhoneStateSnapshot.hosts(store: [:]))]))])
        guard let hosts = PhonePickerHosts(ask, context: read, assistant: assistant, access: access) else { throw Validity.Revoked() }
        let proposed = try PickerService.routerModel(proposal.model, [:])
        let listing = try PickerHosts(query: proposal, model: proposed,
            rows: [.init(slug: "sample", name: "Sample", degraded: true)])
        let answer = await hosts.reply(to: original, lifetime: Validity(), current: { basis }) { _ in listing }
        log.check("EPL18 proposed model only on its original extra",
            try AssistantDiscovery.hosts(in: answer, for: ask, assistant: assistant) == listing &&
            PhonePickerHosts(ask, context: read, assistant: computer, access: access) == nil &&
            PhonePickerHosts(ask, context: read, assistant: assistant, access: replacement) == nil)
        let route = Validity()
        let dropped = await hosts.reply(to: original, lifetime: route, current: { basis }) { _ in
            await Task.yield()
            route.revoke()
            return listing
        }
        log.check("EPL19 route loss during lookup keeps original bytes", !route.isValid && dropped == original)
        let membership = Validity()
        let live = PhoneLinkService.pickerPermission(PhonePermission(check: { route.isValid }), association: link,
                                                    delegated: PhonePermission(check: { membership.isValid }))
        let fresh = Validity()
        let veto = PhonePermission(check: { fresh.isValid })
        let both = PhoneLinkService.pickerPermission(veto, association: link,
                                                    delegated: PhonePermission(check: { membership.isValid }))
        let before = both.allows() && !live.allows()
        membership.revoke()
        log.check("EPL20 both vetoes survive relay handoff", before && !both.allows() &&
            !PhoneLinkService.pickerPermission(veto, association: link, delegated: nil).allows() &&
            PhoneLinkService.pickerPermission(veto, association: nil, delegated: nil).allows())
        let denied = await hosts.reply(to: original, lifetime: Validity(), current: { basis }) { _ in
            await Task.yield()
            pairing.revoke()
            return listing
        }
        let withdrawn = query.reply(to: state, for: request, assistant: assistant, association: nil,
                                    context: read, access: access, lifetime: Validity(), check: {}) { pending }
        log.check("EPL21 lost pairing during suspension withholds listing and snapshot",
            !pairing.isValid && denied == original && withdrawn == state &&
            !delegated.accepts(access, context: read, selected: link))
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return matches(decoded, link, link, ready, ready)
        }.value
        let restored = matches(decoded, link, link, ready, ready)
        submit.validity.revoke()
        log.check("EPL22 cancellation and revocation veto dispatch independently",
            !cancelled && restored && !matches(decoded, nil, nil, ready, ready) &&
            !matches(decoded, link, link, ready, ready))
        extraPickerRoster(log)
    }

    /// The list of assistants is written for many reasons. Only what it says
    /// about the first one and this one can end a choice that is on its way.
    private static func extraPickerRoster(_ log: TransportLog) {
        typealias Record = AssistantRegistry.Record
        typealias Document = AssistantRegistry.Document
        func row(_ name: String, _ shown: String) -> Record {
            Record(name: name, generation: name + "-1", state: "active", removingOp: nil, autostart: true,
                   displayName: shown, activeTx: [:], bot: .init(), inbox: .init())
        }
        let doc = Document(version: 1, records: [row(AssistantProfile.defaultName, "First"), row("desk", "Desk"), row("side", "Side")])
        func stamp(_ change: (inout Document) -> Void) -> String? {
            var other = doc
            change(&other)
            return PhoneExtraPicker.Pin.roster(in: other, profile: "desk")
        }
        let now = stamp { _ in }
        let harmless: [(inout Document) -> Void] = [
            { $0.directory = .init(number: 9, digest: "") }, { $0.records[0].startRevision = 4 }, { $0.records[0].displayName = "Bree" },
            { $0.records[1].autostart = false }, { $0.records[1].bot.current = "bot" }, { $0.records[2].state = "removing" },
            { $0.records.removeLast() }, { $0.records.append(row("late", "Late")) }
        ]
        let ending: [(inout Document) -> Void] = [
            { $0.records[0].generation = "first-2" }, { $0.records[1].generation = "desk-2" }, { $0.records[1].displayName = "Office" },
            { $0.records[1].state = "removing" }, { $0.records.remove(at: 1) }, { $0.records.remove(at: 0) }
        ]
        log.check("EPL23 a list that changes for others leaves a choice alone, and one that changes for this assistant ends it",
            now != nil && harmless.allSatisfy { stamp($0) == now } && ending.allSatisfy { stamp($0) != now } &&
            PhoneExtraPicker.Pin.roster(in: doc, profile: AssistantProfile.defaultName) == nil &&
            PhoneExtraPicker.Pin.roster(in: nil, profile: "desk") == nil)
    }

    private static func extraPickerJournal(_ log: TransportLog, intent: PickerIntent, operation: AssistantOperation,
                                           seal: Data, command: ControlMessage, assistant: LinkPublicKey) throws {
        let encoded = try JSONEncoder().encode(["digest": String(repeating: "c", count: 64)])
        let proof = try JSONDecoder().decode(PhonePickerOwner.Proof.self, from: encoded)
        let binding = PhonePickerBinding(proof: proof, installation: RuntimeFS.sha256(seal))
        let staged = PickerIntent(operation, authority: intent.authority, phone: binding)
        let journal = try PhonePickerReservation(staged)
        let at = Date(timeIntervalSince1970: 123)
        let ticket = "AC000001-1234-4567-8123-456789ABCDEF"
        let attempt = "AC000002-1234-4567-8123-456789ABCDEF"
        func initial() -> SettingsPendingStore.Document {
            var doc = SettingsPendingStore.Document()
            doc.callerRequests = [.init(id: journal.id, digest: intent.digest, phonePicker: binding, state: "in_flight", at: at)]
            return doc
        }
        var doc = initial()
        try journal.stage(in: &doc, ticket: ticket)
        var waiting = PreparedChange(id: journal.id, origin: "picker_v2", label: "AI selection", epoch: 0)
        waiting.routePickerProvider = "openai"
        waiting.acceptPending = true
        waiting.routeDigest = "route"
        waiting.storeDigest = "store"
        waiting.pickerIntent = staged
        waiting.requestDigest = staged.digest
        waiting.version = .phonePicker
        doc.picker = PickerReceipt(id: journal.id, body: staged.body)
        doc.slots["ai"] = .init(staged: .init(ticket: ticket, change: waiting, stagedAt: at))
        log.check("EPL14 busy journal reports pending with no prepared writes", try journal.outcome(in: doc) == .pending)
        var swapped = doc
        swapped.slots["ai"]?.staged?.ticket = attempt
        log.check("EPL15 a different idle ticket cannot claim the pending decision", (try? journal.outcome(in: swapped)) == nil)
        doc.slots["ai"] = .init(active: .init(ticket: ticket, attempt: attempt, change: waiting, state: "claimed", claimedAt: at))
        try journal.begin(in: &doc, attempt: attempt, ticket: ticket)
        doc.slots["ai"] = nil
        doc.appendResult(.init(ticket: ticket, clientRequestId: journal.id, category: "ai", label: "AI selection",
                               state: "applied", message: nil, at: at), confirmedAttempt: attempt)
        let restored = try JSONDecoder().decode(SettingsPendingStore.Document.self, from: JSONEncoder().encode(doc))
        let replay = try journal.outcome(in: restored)
        log.check("EPL16 independent settlement survives lost reply and cannot start again",
            replay == .applied && (try? journal.begin(in: &doc, attempt: attempt, ticket: nil)) == nil)
        var immediate = initial()
        try journal.begin(in: &immediate, attempt: attempt, ticket: nil)
        immediate.appendResult(.init(ticket: nil, clientRequestId: journal.id, category: "ai", label: "AI selection",
                                     state: "applied", message: nil, at: at), confirmedAttempt: attempt)
        let retry = try operation.request(id: "retry", pairing: 3)
        let result = try AssistantOperationResult(for: operation, code: journal.outcome(in: immediate)).reply(to: retry)
        let response = try AssistantOperationResult(reply: result, for: retry, assistant: assistant, pairing: 3)
        log.check("EPL17 immediate Apply and retry correlate only to the new request on this link",
            response.code == replay && (try? AssistantOperationResult(reply: result, for: command, assistant: assistant, pairing: 3)) == nil &&
            (try? AssistantOperationResult(reply: result, for: retry, assistant: operation.computer, pairing: 3)) == nil)
    }
}
