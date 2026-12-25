import BrigliaLink
import Foundation

extension PhoneChannelSelftest.ComputerPeer {
    // All belong to the same disposable exchange. No phone key, manager,
    // membership publisher or operation writer is available to this peer.
    struct DeclineSource {
        let relay: FakeRelayServer
        let key: LinkSecretKey
        let clock: PhoneLinkClock
    }

    struct DeclineMenu {
        let directory: ComputerDirectory
        let picker: PickerSnapshot

        init(_ main: LinkPublicKey) throws {
            let target = try AssistantIdentity(id: "default", generation: "first", key: main)
            let row = try ComputerDirectory.Entry(identity: target, character: .bree, name: "First", state: .working)
            directory = try ComputerDirectory(computer: main, revision: 1, name: "Desktop", reason: nil, entries: [row])
            let basis = try PickerBasis(computer: main, target: target, basis: String(repeating: "a", count: 64))
            let model = try PickerModel(id: "small", label: "Small", efforts: [.high], defaultEffort: .high)
            let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: model.id, effort: .high, models: [model])
            picker = try PickerSnapshot(context: basis, providers: [provider], active: provider.id)
        }
    }

    // A receipt invalidates the phone's reading. Allow exactly one ordinary
    // document and one probe of each kind on each side of the single command.
    struct Decline {
        let menu: DeclineMenu
        private(set) var initial: Reads
        private(set) var refreshed: Reads
        private(set) var command: ControlMessage?

        init(_ session: Reads) throws {
            guard session.main != session.phone, session.pairing == 1, session.wipe == 0,
                  session.documents.isEmpty, session.directory == nil, session.picker == nil else { throw Failure() }
            menu = try DeclineMenu(session.main)
            initial = session
            refreshed = session
        }

        var ready: Bool { initial.documents.count == 1 && initial.directory != nil && initial.picker != nil }
        var complete: Bool {
            ready && command != nil && refreshed.documents.count == 1 && refreshed.directory != nil && refreshed.picker != nil
        }

        mutating func answer(_ message: ControlMessage, context: PhoneRequestContext) throws -> ControlMessage {
            guard let id = message.requestID, !initial.documents.contains(id), id != initial.directory,
                  id != initial.picker else { throw Failure() }
            var round = command == nil ? initial : refreshed
            guard round.documents.isEmpty || Reads.probeID(id) else { throw Failure() }
            let answer = try round.answer(message, context: context, menu: menu)
            guard !answer.carriesSecret else { throw Failure() }
            if command == nil { initial = round } else { refreshed = round }
            return answer
        }

        mutating func refuse(_ operation: AssistantOperation, context: PhoneRequestContext, assistant: LinkPublicKey,
                             device: String, generation: Int64, number: Int64) throws -> AssistantOperationResult {
            let id = context.requestID
            guard ready, command == nil, assistant == initial.main, context.device == initial.phone,
                  device == initial.phone.hex, context.pairingGeneration == initial.pairing,
                  context.wipeGeneration == initial.wipe, generation == initial.wipe, number == 1,
                  context.validity.isValid, let attempt = UUID(uuidString: String(id.dropFirst(3))),
                  LinkText.same(id, "ao." + attempt.uuidString),
                  let logical = UUID(uuidString: operation.operationID), logical != attempt,
                  LinkText.same(operation.operationID, logical.uuidString),
                  operation.matches(menu.directory), operation.target == menu.directory.entries.first?.identity,
                  operation.computer == menu.picker.context.computer, operation.target == menu.picker.context.target,
                  menu.picker.context.basis == String(repeating: "a", count: 64),
                  operation.action == .create(name: "Work", character: .ginger, choice: nil) else { throw Failure() }
            // Inheritance carries no explicit picker choice or basis on the wire.
            let request = try operation.request(id: id, pairing: initial.pairing)
            let result = try AssistantOperationResult(for: operation, code: .nameTaken)
            let reply = try result.reply(to: request)
            guard !request.carriesSecret, !reply.carriesSecret, !result.code.ok, result.revision == nil,
                  try AssistantOperationResult(reply: reply, for: request, assistant: assistant,
                                               pairing: initial.pairing) == result else { throw Failure() }
            command = request
            return result
        }

        // The independent relay record catches duplicate submissions (which
        // Link can settle without another callback) and non-carrier actions.
        func audit(_ events: [NostrEvent], key: LinkSecretKey, now: LinkTime, finished: Bool) throws {
            guard events.count < 512, key.publicKey == initial.main, finished == complete,
                  let command else { throw Failure() }
            var intake = LinkIntake()
            var paired = false, hello = false, synced = false
            var trace = try DeclineTrace(initial, command: command, after: finished ? refreshed : nil)
            for event in events {
                if event.kind == Deletion.kind { continue }
                guard event.kind == GiftWrap.durableKind || event.kind == GiftWrap.ephemeralKind else { throw Failure() }
                if event.tags.first == ["p", initial.phone.hex] { continue }
                guard case .opened(let input) = intake.take(event, recipient: key, now: now, admits: { $0 == initial.phone }),
                      case .control(let message) = input.envelope.body else { throw Failure() }
                let envelope = input.envelope
                guard envelope.role == nil, envelope.originDevice == nil, envelope.attachedTo == nil,
                      envelope.part == nil else { throw Failure() }
                if message.type != .command {
                    guard envelope.number == nil, envelope.generation == nil, envelope.messageID == nil,
                          message.transport(sentBy: .phone) == (input.stored ? .durable : .ephemeral) else { throw Failure() }
                }
                switch message.type {
                case .pairRequest:
                    guard !paired, message.text("platform") == "ios", message.text("app") == "briglia-ios"
                    else { throw Failure() }
                    paired = true
                case .hello:
                    guard paired, !hello, message.number("s") == 1 else { throw Failure() }
                    hello = true
                case .reconcile:
                    guard hello, !synced, message.number("wipe") == initial.wipe, message.number("have") == 0
                    else { throw Failure() }
                    synced = true
                case .presence:
                    guard hello else { throw Failure() }
                default:
                    guard synced else { throw Failure() }
                    try trace.take(envelope, stored: input.stored)
                }
            }
            guard trace.done else { throw Failure() }
        }

        @MainActor func checkLedger(_ scratch: Scratch, settled: Bool) throws {
            try scratch.verify()
            guard let id = command?.requestID else { throw Failure() }
            let started = LinkJSON.object([
                .init("n", .integer(1)), .init("mid", .string(id)), .init("carrier", .bool(false)), .init("state", .string("started"))
            ])
            let row = LinkJSON.object([
                .init("key", .string(initial.phone.hex)), .init("pairing", .integer(initial.pairing)),
                .init("gen", .integer(initial.wipe)), .init("accepted", .integer(settled ? 1 : 0)),
                .init("admitted", .integer(1)), .init("receipts", .array(settled ? [] : [started]))
            ])
            let expected = LinkJSON.object([
                .init("v", .integer(1)), .init("devices", .array([row])), .init("requests", .array([])), .init("dropped", .array([]))
            ])
            guard try Store.read(LinkFile.receipts.rawValue, in: scratch.disk, maximum: 4096) == Data(expected.encoded().utf8)
            else { throw Failure() }
        }

        @MainActor func settled(_ service: PhoneLinkService, _ scratch: Scratch) throws {
            try checkLedger(scratch, settled: true)
            let state = service.snapshot()
            guard complete, state.devices.count == 1, let live = state.devices.first,
                  live.key == initial.phone, live.counter == 1, live.acknowledged == 1,
                  state.wipeGeneration == initial.wipe, state.resets == 0, !state.undetermined,
                  state.heldSends == 0, state.mirrored == 0, service.requestsRevokedForTesting == 0,
                  service.stateCountsForTesting.hints == 0, HostQuit.shared.savesOpenForTesting == 0,
                  try Store.read(LinkFile.outbox.rawValue, in: scratch.disk, maximum: 4096) == Data(#"{"v":1,"entries":[]}"#.utf8),
                  let bytes = try Store.read(LinkFile.pairings.rawValue, in: scratch.disk, maximum: 16_384)
            else { throw Failure() }
            let saved = try AssistantLink.storedPairings(Array(bytes))
            let record = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 16_384)
            guard record.member("devices")?.arrayValue?.count == 1, record.member("pending") == nil,
                  record.member("pairings") == .integer(1), record.member("retired") == .array([]),
                  record.member("removed") == nil, saved.wipe == initial.wipe,
                  saved.devices.count == 1, let device = saved.devices.first,
                  device.key == live.key, device.pairedAt == live.pairedAt, device.association == nil,
                  device.pairingGeneration == initial.pairing, device.wipeAcknowledged == initial.wipe,
                  device.counter == 1, device.acknowledged == 1, device.floor == 0, device.cutoff == 0
            else { throw Failure() }
        }
    }

    struct DeclineTrace {
        private var before: [ControlMessage]
        private let command: ControlMessage
        private var after: [ControlMessage]?
        private var submitted = false
        private var acknowledged = false

        init(_ initial: Reads, command: ControlMessage, after refreshed: Reads?) throws {
            func requests(_ reads: Reads) throws -> [ControlMessage] {
                guard reads.documents.count == 1, let directory = reads.directory, let picker = reads.picker else { throw Failure() }
                return try [Reads.document(reads.documents[0]), AssistantDiscovery.directoryRequest(id: directory),
                            AssistantDiscovery.pickerRequest(id: picker)]
            }
            before = try requests(initial)
            self.command = command
            after = try refreshed.map(requests)
        }

        var done: Bool { submitted && (after == nil || (acknowledged && after?.isEmpty == true)) }

        mutating func take(_ envelope: LinkEnvelope, stored: Bool) throws {
            guard case .control(let message) = envelope.body else { throw Failure() }
            switch message.type {
            case .stateGet:
                guard stored, envelope.acknowledges == (submitted ? 1 : 0) else { throw Failure() }
                if submitted {
                    guard let index = after?.firstIndex(of: message) else { throw Failure() }
                    after?.remove(at: index)
                } else {
                    guard let index = before.firstIndex(of: message) else { throw Failure() }
                    before.remove(at: index)
                }
            case .command:
                guard before.isEmpty, !submitted, stored, envelope.number == 1, envelope.generation == 0,
                      envelope.messageID == command.requestID, envelope.acknowledges == 0,
                      message == command, message.transport(sentBy: .phone) == .numbered else { throw Failure() }
                submitted = true
            case .ack:
                guard submitted, after != nil, !acknowledged, !stored, message.number("upto") == 1 else { throw Failure() }
                acknowledged = true
            default: throw Failure()
            }
        }
    }
}
