import BrigliaLink
import Foundation

extension PhoneChannelSelftest.ComputerPeer {
    static let declineControlCount = 30

    // Fixed public examples only. No service, event loop, listener, offer,
    // scratch writes or signing material are needed for these decisions.
    @MainActor static func declineControls(_ log: TransportLog) throws {
        let image = "/image/briglia-mw-p0123456789abcd"
        let prefix = [image, "__phone-channel-selftest", "--only"]
        let modes: [Self] = [.decline, .declineControl]
        log.check("DC01 exact independent singletons", modes.allSatisfy { mode in
            let args = prefix + [mode.rawValue]
            return mode.exact(args, image: image) && !mode.exact(args + ["--stop-after", "LD01"], image: image) &&
                !mode.exact([image, "__phone-channel-selftest", "--child", "--only", mode.rawValue], image: image) &&
                !mode.exact(args + ["--smoke-batch", "main"], image: image) &&
                allCases.allSatisfy { !mode.exact(prefix + [mode.rawValue + "," + $0.rawValue], image: image) }
        })
        log.check("DC02 excluded from ordinary runs and old selectors", modes.allSatisfy {
            selected($0.rawValue) && !PhoneChannelSelftest.groups.contains($0.rawValue) &&
                !loopback.exact(prefix + [$0.rawValue], image: image) && !control.exact(prefix + [$0.rawValue], image: image)
        })

        let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let phone = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let session = Reads(main: main, phone: phone, pairing: 1, wipe: 0)
        var fixture = try Decline(session)
        func invalid(_ key: LinkPublicKey, _ pairing: Int64, _ wipe: Int64) -> Bool {
            (try? Decline(Reads(main: main, phone: key, pairing: pairing, wipe: wipe))) == nil
        }
        log.check("DC03 only a fresh standalone pairing", invalid(main, 1, 0) && invalid(phone, 2, 0) && invalid(phone, 1, 1))

        let first = try Reads.document("0123456789abcdef")
        let directory = try AssistantDiscovery.directoryRequest(id: "ad.12345678-ABCD-4012-8555-123456789011")
        let picker = try AssistantDiscovery.pickerRequest(id: "ad.12345678-ABCD-4012-8555-123456789012")
        let next = try Reads.document("fedcba9876543210")
        let again = try AssistantDiscovery.directoryRequest(id: "ad.12345678-ABCD-4012-8555-123456789013")
        let options = try AssistantDiscovery.pickerRequest(id: "ad.12345678-ABCD-4012-8555-123456789014")
        let attempt = "ao.12345678-ABCD-4012-8555-123456789015"
        let logical = "12345678-ABCD-4012-8555-123456789016"
        let target = try AssistantIdentity(id: "default", generation: "first", key: main)
        let action = AssistantOperation.Action.create(name: "Work", character: .ginger, choice: nil)
        let create = try AssistantOperation(operationID: logical, computer: main, target: target, revision: 1, action: action)
        let command = try create.request(id: attempt, pairing: 1)
        func context(_ id: String, device: LinkPublicKey? = nil, pairing: Int64 = 1,
                     wipe: Int64 = 0, revoked: Bool = false) -> PhoneRequestContext {
            let validity = PhoneRequestValidity()
            if revoked { validity.revoke() }
            return PhoneRequestContext(device: device ?? phone, requestID: id, pairingGeneration: pairing,
                                       wipeGeneration: wipe, validity: validity)
        }
        func read(_ request: ControlMessage) throws -> ControlMessage {
            try fixture.answer(request, context: context(request.requestID ?? ""))
        }
        func rejects(_ message: ControlMessage, _ provided: PhoneRequestContext? = nil) -> Bool {
            var copy = fixture
            return (try? copy.answer(message, context: provided ?? context(message.requestID ?? ""))) == nil
        }
        func denies(_ operation: AssistantOperation, _ provided: PhoneRequestContext? = nil,
                    assistant: LinkPublicKey? = nil, device: String? = nil, generation: Int64 = 0, number: Int64 = 1) -> Bool {
            var copy = fixture
            return (try? copy.refuse(operation, context: provided ?? context(attempt), assistant: assistant ?? main,
                                     device: device ?? phone.hex, generation: generation, number: number)) == nil
        }

        log.check("DC04 no detached, stale or mismatched read",
                  rejects(first, context(attempt)) && rejects(first, context(first.requestID ?? "", device: main)) &&
                  rejects(first, context(first.requestID ?? "", revoked: true)) && denies(create))
        let ordinary = try read(first)
        let sections = ordinary.value("sections")
        log.check("DC05 ordinary document remains plain", ordinary.type == .state && ordinary.requestID == first.requestID &&
                  ordinary.number("v") == 1 && sections?.member("status")?.member("activity") == .string("working") &&
                  sections?.member("assistants")?.member("lines") == .array([.string("First")]) &&
                  sections?.member("assistants")?.member("computer") == nil && sections?.member("providers") == nil)
        let listing = try read(directory)
        let roster = try AssistantDiscovery.directory(in: listing, for: directory, main: main)
        let entry = roster?.entries.first
        log.check("DC06 one creation-enabled working main", roster?.name == "Desktop" && roster?.revision == 1 &&
                  roster?.canCreate == true && roster?.entries.count == 1 && entry?.identity == target &&
                  entry?.name == "First" && entry?.character == .bree && entry?.state == .working)
        log.check("DC07 missing picker prevents submission", !fixture.ready && denies(create) && rejects(directory))
        let catalog = try read(picker)
        let snapshot = try AssistantDiscovery.snapshot(in: catalog, for: picker, assistant: main, computerKey: main, target: target)
        let provider = snapshot?.providers.first
        let model = provider?.models.first
        log.check("DC08 picker bound to the initial main and basis", fixture.ready && !fixture.complete &&
                  snapshot?.context.target == target && snapshot?.context.computer == main &&
                  snapshot?.context.basis == String(repeating: "a", count: 64) && snapshot?.change == nil &&
                  (try? AssistantDiscovery.snapshot(in: catalog, for: picker, assistant: phone)) == nil)
        log.check("DC09 static inherited selection only", snapshot?.providers.count == 1 && snapshot?.active == "chatgpt" &&
                  provider?.id == "chatgpt" && provider?.label == "ChatGPT" && provider?.effort == .high &&
                  provider?.model == "small" && provider?.models.count == 1 && model?.id == "small" &&
                  model?.label == "Small" && model?.efforts == [.high] && model?.defaultEffort == .high && model?.host == nil)
        let push = try AssistantDiscovery.pushRouteRequest(id: "ad.12345678-ABCD-4012-8555-123456789017")
        let stop = try ControlMessage(.stop, [.init("id", .string("other"))])
        log.check("DC10 no push, unrelated actions or grants", [push, stop, command].allSatisfy { rejects($0) } &&
                  [ordinary, listing, catalog].allSatisfy {
                      !$0.carriesSecret && !$0.has("grant") &&
                          $0.value("sections")?.member("assistants")?.member(AssistantDiscovery.pushRoute) == nil
                  })
        log.check("DC11 no replay or premature refresh", [first, directory, picker, next, again, options].allSatisfy { rejects($0) })
        log.check("DC12 callback owner and signer", denies(create, assistant: phone) && denies(create, device: main.hex) &&
                  denies(create, context(attempt, device: main)))
        log.check("DC13 stale pairing, wipe or revoked lifetime", denies(create, context(attempt, pairing: 2)) &&
                  denies(create, context(attempt, wipe: 1)) && denies(create, context(attempt, revoked: true)))
        log.check("DC14 only the first numbered command", denies(create, number: 0) && denies(create, number: 2) &&
                  denies(create, generation: 1) && denies(create, context("ao." + logical)) && denies(create, context("other")))
        let changed = try AssistantIdentity(id: "default", generation: "later", key: main)
        let foreign = try AssistantIdentity(id: "default", generation: "first", key: phone)
        func proposal(_ change: AssistantOperation.Action, to row: AssistantIdentity? = nil,
                      revision: Int64? = 1, id: String? = nil) throws -> AssistantOperation {
            try AssistantOperation(operationID: id ?? logical, computer: main, target: row ?? target,
                                   revision: revision, action: change)
        }
        let wrong = try [proposal(action, to: changed), proposal(action, revision: 2), proposal(action, id: "other"),
                         AssistantOperation(operationID: logical, computer: phone, target: foreign, revision: 1, action: action)]
        log.check("DC15 immutable target, revision, computer and logical ID", wrong.allSatisfy { denies($0) })
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
                                                   selection: PickerSelection(provider: "chatgpt", model: "small", effort: .high))
        let variants = try [proposal(.create(name: "work", character: .ginger, choice: nil)),
                            proposal(.create(name: "Work", character: .tofu, choice: nil)),
                            proposal(.create(name: "Work", character: .ginger, choice: choice))]
        log.check("DC16 exact name, character and implicit choice", variants.allSatisfy { denies($0) })
        let extra = try AssistantIdentity(id: "work", generation: "second", key: nil)
        let other = try [proposal(.edit(name: "Work", character: nil)), proposal(.delete(confirmedName: "Work"), to: extra),
                         proposal(.enroll(device: phone), to: extra), proposal(.pick(choice), revision: nil)]
        log.check("DC17 no edits, deletion, enrollment or picker mutation", other.allSatisfy { denies($0) })
        let result = try fixture.refuse(create, context: context(attempt), assistant: main, device: phone.hex,
                                        generation: 0, number: 1)
        let reply = try result.reply(to: command)
        let decoded = try AssistantOperationResult(reply: reply, for: command, assistant: main, pairing: 1)
        log.check("DC18 correlated typed refusal only", fixture.command == command && decoded == result &&
                  decoded.matches(create) && decoded.code == .nameTaken && decoded.target == target && decoded.revision == nil &&
                  reply.type == .providerResult && reply.flag("ok") == false && reply.text("code") == "name_taken")
        let fields = Set(reply.json.members?.map(\.name) ?? [])
        let inner = Set(reply.value("operation")?.members?.map(\.name) ?? [])
        log.check("DC19 public receipt contains no draft, grant or account", !reply.carriesSecret &&
                  fields == ["t", "id", "ok", "code", "pairing", "operation"] &&
                  inner == ["v", "action", "op_id", "computer", "target", "code"] &&
                  ["Work", "ginger", "chatgpt", "small", phone.hex].allSatisfy { !reply.encoded().contains($0) })
        let retry = try create.request(id: "ao.12345678-ABCD-4012-8555-123456789018", pairing: 1)
        log.check("DC20 foreign or uncorrelated reply refused",
                  (try? AssistantOperationResult(reply: reply, for: command, assistant: phone, pairing: 1)) == nil &&
                  (try? AssistantOperationResult(reply: reply, for: command, assistant: main, pairing: 2)) == nil &&
                  (try? AssistantOperationResult(reply: reply, for: retry, assistant: main, pairing: 1)) == nil)
        log.check("DC21 no retry, reused read or early completion", !fixture.complete && denies(create) &&
                  denies(create, context(retry.requestID ?? "")) && [first, directory, picker].allSatisfy { rejects($0) })
        let secondPicker = try read(options)
        let secondState = try read(next)
        log.check("DC22 no premature completion or duplicate kind", !fixture.complete && rejects(next) && rejects(options))
        let secondDirectory = try read(again)
        log.check("DC23 three fresh answers preserve the entire reading", fixture.complete &&
                  secondState.value("sections") == ordinary.value("sections") &&
                  secondDirectory.value("sections") == listing.value("sections") &&
                  secondPicker.value("sections") == catalog.value("sections"))
        let surplus = try Reads.document("abababababababab")
        log.check("DC24 terminal state refuses further activity", denies(create) && rejects(surplus) && rejects(push) &&
                  rejects(next) && rejects(again) && rejects(options))

        let now = LinkTime(seconds: 1_800_000_000)
        func frame(_ message: ControlMessage, _ prefix: Int64) -> LinkEnvelope {
            LinkEnvelope(body: .control(message), sentAt: now, acknowledges: prefix)
        }
        let submission = LinkEnvelope(body: .control(command), sentAt: now, messageID: attempt,
                                      number: 1, generation: 0, acknowledges: 0)
        let ack = try ControlMessage(.ack, [.init("upto", .integer(1))])
        let stored = LinkEnvelope(body: .control(ack), sentAt: now)
        var trace = try DeclineTrace(fixture.initial, command: command, after: fixture.refreshed)
        func refused(_ input: LinkEnvelope, stored: Bool = true) -> Bool {
            var copy = trace
            do { try copy.take(input, stored: stored); return false } catch { return true }
        }
        log.check("DC25 wire requires the initial round", refused(submission) && refused(stored, stored: false) &&
                  refused(frame(push, 0)) && refused(frame(stop, 0)))
        for request in [first, directory, picker] { try trace.take(frame(request, 0), stored: true) }
        var renumbered = submission, stale = submission, mismatched = submission
        renumbered.number = 2
        stale.generation = 1
        mismatched.messageID = retry.requestID
        log.check("DC26 exact wire submission and transport", refused(submission, stored: false) && refused(renumbered) &&
                  refused(stale) && refused(mismatched) && refused(frame(command, 0)))
        try trace.take(submission, stored: true)
        let guarded = !trace.done && refused(submission) && refused(frame(next, 0)) && refused(stored)
        try trace.take(stored, stored: false)
        for request in [next, again, options] { try trace.take(frame(request, 1), stored: true) }
        log.check("DC27 one acknowledged refusal with fresh cumulative reads", guarded && trace.done &&
                  refused(stored, stored: false) && refused(frame(next, 1)) && refused(submission))

        var legacy = session
        _ = try legacy.answer(first, context: context(first.requestID ?? ""))
        let oldList = try legacy.answer(directory, context: context(directory.requestID ?? ""))
        let oldPicker = try legacy.answer(picker, context: context(picker.requestID ?? ""))
        _ = try legacy.answer(next, context: context(next.requestID ?? ""))
        let old = try AssistantDiscovery.directory(in: oldList, for: directory, main: main)
        log.check("DC28 original read-only exchange still completes without creation", legacy.complete &&
                  old?.reason == .unavailable && old?.canCreate == false &&
                  oldPicker.value("sections")?.member("providers")?.member("picker") == nil &&
                  (try? legacy.answer(command, context: context(attempt))) == nil)

        var unbound = session
        let substituted = try DeclineMenu(phone)
        let mixed = try ControlMessage(.stateGet, [
            .init("id", .string(directory.requestID ?? "")), .init("sections", .array([.string("assistants")])),
            .init("caps", .array([.string(AssistantDiscovery.computer), .string(AssistantDiscovery.pushRoute)]))
        ])
        let caller = context(directory.requestID ?? "")
        log.check("DC29 foreign discovery data and mixed capabilities refused",
                  (try? unbound.answer(directory, context: caller, menu: substituted)) == nil &&
                  (try? unbound.answer(mixed, context: caller, menu: fixture.menu)) == nil && unbound.directory == nil)

        trace = try DeclineTrace(fixture.initial, command: command, after: nil)
        for request in [directory, picker, first] { try trace.take(frame(request, 0), stored: true) }
        var altered = submission
        altered.body = .control(try variants[0].request(id: attempt, pairing: 1))
        let exact = !trace.done && refused(altered) && refused(frame(next, 0))
        try trace.take(submission, stored: true)
        log.check("DC30 preflight ends at the exact authenticated command", exact && trace.done &&
                  refused(submission) && refused(stored, stored: false) && refused(frame(next, 1)))
    }
}
