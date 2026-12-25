import Foundation

extension BrigliaLinkSelfCheck {
    private static func replaced(_ object: LinkJSON, _ key: String, _ replacement: LinkJSON?) -> LinkJSON {
        var fields = object.members?.filter { !LinkText.same($0.name, key) } ?? []
        if let replacement { fields.append(.init(key, replacement)) }
        return .object(fields)
    }

    private static func legacy(_ request: ControlMessage, _ section: String, _ fields: [LinkJSON.Member] = []) throws -> ControlMessage {
        try ControlMessage(.state, [.text("id", request.requestID ?? ""), .number("v", 1),
                                    .init("sections", .object([.init(section, .object(fields))]))])
    }

    static func checkDirectory(_ log: CheckLog) {
        do {
            let main = CheckKeys.secret("directory-main").publicKey
            let extra = CheckKeys.secret("directory-extra").publicKey
            let entries = try AssistantCharacter.allCases.enumerated().map { index, character in
                let identity = try AssistantIdentity(id: index == 0 ? "default" : "a-\(index)", generation: "g-\(index)",
                                                     key: index == 0 ? main : (index == 1 ? extra : nil))
                return try ComputerDirectory.Entry(identity: identity, character: character, name: "Assistant \(index)", state: .free)
            }
            let directory = try ComputerDirectory(computer: main, revision: 3, name: "Home", reason: .full, entries: entries)
            let request = try AssistantDiscovery.directoryRequest(id: "list")
            log.check("AD1 discovery stays inside the old inquiry schema",
                      sameBytes(request.encoded(), #"{"t":"state_get","id":"list","sections":["assistants"],"caps":["computer_v1"]}"#)
                        && request.requestClass == .inquiry && !AssistantDiscovery.wantsPicker(request))
            let lines = LinkJSON.array([.string("Existing status")])
            let old = try legacy(request, "assistants", [.init("lines", lines)])
            let absent = try AssistantDiscovery.directory(in: old, for: request, main: main)
            let omitted = try legacy(request, "assistants", [.text("omitted", "too_large")])
            let skipped = try AssistantDiscovery.directory(in: omitted, for: request, main: main)
            log.check("AD2 old lines and omitted sections cannot replace a roster", absent == nil && skipped == nil)
            let state = try AssistantDiscovery.adding(directory, to: old, for: request)
            let decoded = try AssistantDiscovery.directory(in: ControlMessage(content: state.encoded()), for: request, main: main)
            log.check("AD3 all eight characters, unknown keys and original lines survive a round trip",
                      decoded == directory && !directory.canCreate && state.value("sections")?.member("assistants")?.member("lines") == lines
                        && entries.count == 8 && entries.last?.identity.key == nil)
            let noCap = try ControlMessage(content: #"{"t":"state_get","id":"list","sections":["assistants"],"caps":["updates_ui"]}"#)
            log.refusedSomehow("AD4 no structured answer without opt-in") { _ = try AssistantDiscovery.adding(directory, to: old, for: noCap) }
            log.refusedSomehow("AD5 the authenticated main key must match") {
                _ = try AssistantDiscovery.directory(in: state, for: request, main: extra)
            }
            log.refusedSomehow("AD6 stale directory") {
                _ = try AssistantDiscovery.directory(in: state, for: request, main: main, minimumRevision: 4)
            }
            log.refusedSomehow("AD7 wrong inquiry id") {
                _ = try AssistantDiscovery.directory(in: state, for: AssistantDiscovery.directoryRequest(id: "another"), main: main)
            }
            let rows = entries.map(\.json)
            guard let first = rows.first, let last = rows.last else { log.check("AD8 rows", false); return }
            let pair = [first, last]
            var smaller = replaced(directory.json, "reason", nil)
            smaller = replaced(smaller, "can_create", .bool(true))
            smaller = replaced(smaller, "entries", .array(pair))
            let valid = try ComputerDirectory(json: smaller)
            log.check("AD8 smaller complete directory allows creation", valid.canCreate && valid.entries.count == 2)
            let broken: [LinkJSON] = [
                replaced(smaller, "complete", .bool(false)), replaced(smaller, "complete", nil),
                replaced(smaller, "entries", .array([])), replaced(smaller, "entries", .array([last, first])),
                replaced(directory.json, "entries", .array(rows + [last])), replaced(directory.json, "can_create", .bool(true)),
                replaced(smaller, "can_create", .bool(false)), replaced(smaller, "revision", .integer(0)),
                replaced(smaller, "v", .integer(2)), replaced(smaller, "key", .string(extra.hex)),
                replaced(smaller, "unrecognized", .bool(true)),
            ]
            for (index, json) in broken.enumerated() {
                log.refusedSomehow("AD9 incomplete, inconsistent or unsupported directory \(index)") { _ = try ComputerDirectory(json: json) }
            }
            let invalid: [(String, String)] = [
                ("id", "default"), ("id", "../a"), ("id", "shared"), ("generation", "g-0"),
                ("key", main.hex), ("key", String(repeating: "f", count: 64)), ("name", "assistant 0"),
                ("character", "bree"), ("name", "x\nx"),
                ("name", String(repeating: "x", count: 41)),
            ]
            for (index, bad) in invalid.enumerated() {
                log.refusedSomehow("AD10 ambiguous or malformed row \(index)") {
                    let changed = replaced(last, bad.0, .string(bad.1))
                    _ = try ComputerDirectory(json: replaced(smaller, "entries", .array([first, changed])))
                }
            }
            let newer = replaced(replaced(last, "state", .string("resting")), "character", .string("fox"))
            let ahead = try ComputerDirectory(json: replaced(smaller, "entries", .array([first, newer])))
            log.check("AD12 an unknown state reads as off and the list stays",
                      ahead.entries.first == entries.first && ahead.entries.last?.state == .off
                        && ahead.entries.last?.identity == entries.last?.identity)
            log.check("AD13 an unknown character keeps its word and cannot be chosen",
                      ahead.entries.last?.character.rawValue == "fox" && AssistantCharacter(rawValue: "fox") == nil
                        && AssistantCharacter(rawValue: "verdi") == .verdi && AssistantCharacter.allCases.count == 8)
            log.refused("AD11 oversized state leaves the legacy response available", ControlFailure.tooLarge) {
                let full = try legacy(request, "assistants", [.init("lines", .array([.string(String(repeating: "x", count: 23_900))]))])
                _ = try AssistantDiscovery.adding(directory, to: full, for: request)
            }
        } catch { log.check("AD0 directory fixtures", false, "\(error)") }
    }

    static func checkOperations(_ log: CheckLog) {
        do {
            let main = CheckKeys.secret("operation-main").publicKey
            let first = try AssistantIdentity(id: "default", generation: "a", key: main)
            let extra = try AssistantIdentity(id: "work", generation: "b", key: CheckKeys.secret("operation-extra").publicKey)
            let directory = try ComputerDirectory(computer: main, revision: 12, name: "Home", reason: nil, entries: [
                try .init(identity: first, character: .bree, name: "Home", state: .free),
                try .init(identity: extra, character: .ginger, name: "Work", state: .working),
            ])
            func operation(_ target: AssistantIdentity, _ action: AssistantOperation.Action, revision: Int64 = 12) throws -> AssistantOperation {
                try AssistantOperation(operationID: "op", computer: main, target: target, revision: revision, action: action)
            }
            let create = try operation(first, .create(name: "Travel", character: .tofu, choice: nil))
            let edit = try operation(first, .edit(name: "Desk", character: .mango))
            let delete = try operation(extra, .delete(confirmedName: "Work"))
            let enroll = try operation(extra, .enroll(device: CheckKeys.secret("operation-device").publicKey))
            for op in [create, edit, delete, enroll] {
                let sent = try op.request(id: "attempt", pairing: 3)
                let wire = try ControlMessage(content: sent.encoded())
                let parsed = try AssistantOperation(request: wire)
                log.check("AO1 \(op.action.kind.rawValue) has one numbered, line-free form",
                          parsed == op && parsed.matches(directory) && wire.requestClass == .mutation
                            && wire.transport(sentBy: .phone) == .numbered && wire.transport(sentBy: .assistant) == nil
                            && !wire.carriesSecret && !wire.has("line") && wire.requestID == "attempt")
                let failure = try AssistantOperationResult(for: op, code: .stale)
                let reply = try ControlMessage(content: failure.reply(to: wire).encoded())
                let decoded = try AssistantOperationResult(reply: reply, for: wire, assistant: main, pairing: 3)
                log.check("AO2 refusal correlated to \(op.action.kind.rawValue)", decoded == failure && reply.flag("ok") == false
                          && reply.transport(sentBy: .assistant) == .numbered && reply.transport(sentBy: .phone) == nil)
            }
            let created = try AssistantIdentity(id: "travel", generation: "c", key: nil)
            let success = try AssistantOperationResult(for: create, code: .applied, resolved: created, revision: 13)
            let retry = try create.request(id: "retry", pairing: 3)
            let answer = try success.reply(to: retry)
            let replayed = try AssistantOperationResult(reply: answer, for: retry, assistant: main, pairing: 3)
            log.check("AO3 stable outcome can be returned under a fresh item id", replayed == success && replayed.target == created)
            log.refusedSomehow("AO4 mismatched pairing") { _ = try AssistantOperationResult(reply: answer, for: retry, assistant: main, pairing: 4) }
            log.refusedSomehow("AO5 reply for another action") { _ = try success.reply(to: edit.request(id: "retry", pairing: 3)) }
            log.refusedSomehow("AO6 delete main") { _ = try operation(first, .delete(confirmedName: "Home")) }
            log.refusedSomehow("AO7 empty edit") { _ = try operation(extra, .edit(name: nil, character: nil)) }
            log.refusedSomehow("AO8 no epoch") { _ = try edit.request(id: "new", pairing: 0) }
            log.refusedSomehow("AO9 pending deletion") { _ = try AssistantOperationResult(for: delete, code: .pending) }
            let replacement = try AssistantIdentity(id: "work", generation: "new", key: extra.key)
            let stale = try [operation(replacement, delete.action), operation(extra, delete.action, revision: 11),
                             operation(extra, .delete(confirmedName: "Other")), operation(first, .edit(name: "WORK", character: nil)),
                             operation(first, .create(name: "Travel", character: .ginger, choice: nil))]
            log.check("AO10 generation, revision, confirmation, name and character conflicts", stale.allSatisfy { !$0.matches(directory) })
            let invalid = [
                replaced(retry.json, "line", .string("/status")), replaced(retry.json, "operation", replaced(create.json, "action", .string("run"))),
                replaced(retry.json, "operation", replaced(create.json, "revision", nil)),
                replaced(retry.json, "operation", replaced(delete.json, "export", .bool(true))),
                replaced(retry.json, "operation", replaced(create.json, "v", .integer(2))),
                replaced(answer.json, "state", .object([])), replaced(answer.json, "ok", .bool(false)),
                replaced(answer.json, "code", .string("pending")),
            ]
            for (index, item) in invalid.enumerated() {
                log.refusedSomehow("AO11 closed numbered controls \(index)") { _ = try ControlMessage(content: item.encoded()) }
            }
            log.refusedSomehow("AO12 duplicate nested member in a constructed control") {
                let duplicate = LinkJSON.object((create.json.members ?? []) + [.text("op_id", "new")])
                _ = try ControlMessage(.command, [.text("id", "i"), .number("pairing", 3), .init("operation", duplicate)])
            }
            for operation in [edit, delete] {
                let result = try AssistantOperationResult(for: operation, code: .applied, revision: 13)
                let decoded = try AssistantOperationResult(json: result.json)
                log.check("AO13 applied \(operation.action.kind.rawValue) preserves immutable target",
                          decoded.matches(operation) && decoded.target == operation.target)
            }
            log.refusedSomehow("AO14 server rejects stale pairing before dispatch") {
                _ = try AssistantOperation(request: retry, assistant: main, pairing: 4)
            }
            log.refusedSomehow("AO15 server rejects directory operation on extra") {
                _ = try AssistantOperation(request: retry, assistant: CheckKeys.secret("operation-extra").publicKey, pairing: 3)
            }
            try checkEnrollment(log)
        } catch { log.check("AO0 operation fixtures", false, "\(error)") }
    }

    private static func checkEnrollment(_ log: CheckLog) throws {
        let lab = Lab("operation-enroll", direct: true)
        let phone = lab.phones[0]
        let main = lab.assistant.secret.publicKey
        guard lab.pair(), let pairing = phone.machine.pairingGeneration else { log.check("AE0 paired", false); return }
        let device = CheckKeys.secret("enroll-new-device").publicKey
        let key = CheckKeys.secret("enroll-extra").publicKey
        let unknown = try AssistantIdentity(id: "desk", generation: "g1", key: nil)
        let resolved = try AssistantIdentity(id: unknown.id, generation: unknown.generation, key: key)
        let op = try AssistantOperation(operationID: "op-enroll", computer: main, target: unknown, revision: 1, action: .enroll(device: device))
        let request = try op.request(id: "attempt", on: phone.machine)
        let result = try AssistantOperationResult(for: op, code: .applied, resolved: resolved, revision: 2)
        let receipt = try result.reply(to: request)
        let secret = [UInt8](repeating: 23, count: PairingOffer.secretBytes)
        let offer = try PairingOffer(assistant: key, relays: LinkRelays.defaults, secret: secret, name: "Desk",
                                     expiresAt: lab.now.seconds + 60)
        let grant = try AssistantEnrollment.grant(for: request, result: result, offer: offer, now: lab.now)
        let decoded = try ControlMessage(content: grant.encoded())
        let extracted = try AssistantEnrollment.offer(in: decoded, for: request, result: result, main: main, pairing: pairing, now: lab.now)
        log.check("AE1 only the ephemeral grant carries the one-time offer", extracted.secret == secret && decoded.carriesSecret
                  && decoded.transport(sentBy: .assistant) == .ephemeral && decoded.transport(sentBy: .phone) == nil
                  && !receipt.carriesSecret && !request.carriesSecret)
        let canary = LinkBase64URL.encode(secret)
        log.check("AE2 no offer in logs or numbered messages", decoded.encoded().contains(canary)
                  && [decoded.summary, String(describing: decoded), String(reflecting: decoded), request.encoded(), receipt.encoded()]
                    .allSatisfy { !$0.contains(canary) })
        log.refusedSomehow("AE3 expired grant") {
            _ = try AssistantEnrollment.offer(in: decoded, for: request, result: result, main: main, pairing: pairing, now: lab.now.adding(seconds: 60))
        }
        log.refusedSomehow("AE4 obsolete epoch") {
            _ = try AssistantEnrollment.offer(in: decoded, for: request, result: result, main: main, pairing: pairing + 1, now: lab.now)
        }
        log.refusedSomehow("AE5 different recipient") {
            let other = try AssistantOperation(operationID: op.operationID, computer: main, target: unknown, revision: 1,
                                               action: .enroll(device: phone.key))
            _ = try AssistantEnrollment.offer(in: decoded, for: other.request(id: "attempt", pairing: pairing), result: result,
                                              main: main, pairing: pairing, now: lab.now)
        }
        log.refusedSomehow("AE6 other assistant's offer") {
            let wrong = try PairingOffer(assistant: main, relays: LinkRelays.defaults, secret: secret, name: "Desk", expiresAt: offer.expiresAt)
            _ = try AssistantEnrollment.grant(for: request, result: result, offer: wrong, now: lab.now)
        }
        log.refusedSomehow("AE7 cannot post a grant to chat") {
            _ = try lab.assistant.machine.post(.control(decoded), to: .everyDevice, now: lab.now, entropy: &lab.entropy)
        }
        log.refusedSomehow("AE8 cannot mix a grant and ordinary sections") {
            let mixed = replaced(decoded.json, "sections", .object([.init("assistants", .object([]))]))
            _ = try ControlMessage(content: mixed.encoded())
        }
        lab.inject(request)
        log.check("AE9 unnumbered enrollment request refused", lab.assistant.processed.isEmpty)
        lab.assistant.holdRequests = true
        guard lab.ask(request), let item = lab.assistant.held.first else { log.check("AE10 admitted", false); return }
        let answered = lab.assistant.machine.finishEffect(item, outcome: .result(ok: true, code: "applied"), reply: receipt,
                                                          now: lab.now, entropy: &lab.entropy)
        lab.assistant.run(answered, lab)
        lab.settle()
        let sent = try lab.assistant.machine.unnumbered(grant, to: phone.key, now: lab.now)
        lab.assistant.run(sent, lab)
        lab.settle()
        log.check("AE10 receipt is numbered and offer is only a notice",
                  phone.shown.map(\.text) == [receipt.encoded()] && phone.notices.contains(grant)
                    && phone.machine.unanswered == 0 && item.receipts.count == 1)
        let persisted = Array(lab.assistant.disk.files.values) + Array(phone.disk.files.values)
        log.check("AE11 neither side's link files retain the code", !persisted.isEmpty
                  && persisted.allSatisfy { !String(decoding: $0, as: UTF8.self).contains(canary) })
        lab.restartAssistant()
        lab.inject(LinkEnvelope(body: .control(request), sentAt: lab.now, messageID: item.itemID, number: 1, generation: 0))
        log.check("AE12 compacted number still cannot run again after restart",
                  lab.assistant.processed.count == 1 && lab.assistant.held.isEmpty && phone.shown.count == 1)
    }

    static func checkPicker(_ log: CheckLog) {
        do {
            let main = CheckKeys.secret("picker-main").publicKey
            let key = CheckKeys.secret("picker-extra").publicKey
            let target = try AssistantIdentity(id: "office", generation: "second", key: key)
            let context = try PickerBasis(computer: main, target: target, basis: String(repeating: "a", count: 64))
            let model = try PickerModel(id: "one", label: "One", efforts: [.low, .xhigh], defaultEffort: .xhigh)
            let server = try PickerProvider(id: "server:desk", label: "Desk", model: "one", effort: .low, models: [model])
            let saved = try PickerModel(id: "a/b", label: "B", efforts: [.high], defaultEffort: .high, host: .preset, preset: "example")
            let router = try PickerProvider(id: "openrouter", label: "OpenRouter", model: saved.id, effort: .high, models: [saved])
            let proposed = try PickerModel(id: "a/c", label: "C", efforts: [.low, .max], defaultEffort: .low, host: .automatic)
            let choice = try PickerSelection(provider: router.id, model: proposed.id, effort: .max, host: .company("sample"))
            let change = try PickerSnapshot.Change(operationID: "apply", status: .pending, selection: choice)
            let snapshot = try PickerSnapshot(context: context, providers: [server, router], active: server.id, change: change)
            let request = try AssistantDiscovery.pickerRequest(id: "picker")
            let old = try legacy(request, "providers")
            let absent = try AssistantDiscovery.snapshot(in: old, for: request, assistant: key)
            log.check("AP1 legacy provider response has no picker", absent == nil && !AssistantDiscovery.wantsDirectory(request)
                      && sameBytes(request.encoded(), #"{"t":"state_get","id":"picker","sections":["providers"],"caps":["picker_v2"]}"#))
            let reply = try AssistantDiscovery.adding(snapshot, to: old, for: request)
            let got = try AssistantDiscovery.snapshot(in: ControlMessage(content: reply.encoded()), for: request,
                                                      assistant: key, computerKey: main, target: target)
            log.check("AP2 complete snapshot and pending choice round trip", got == snapshot)
            log.refusedSomehow("AP3 wrong channel") { _ = try AssistantDiscovery.snapshot(in: reply, for: request, assistant: main) }
            let query = try PickerHostQuery(context: context, model: proposed.id)
            let ask = try ControlMessage(content: query.request(id: "lookup").encoded())
            let row = try PickerHosts.Row(slug: "sample", name: "Sample", degraded: false)
            let listing = try PickerHosts(query: query, model: proposed, rows: [row])
            let response = try AssistantDiscovery.adding(listing, to: legacy(ask, "hosts"), for: ask)
            let hosts = try AssistantDiscovery.hosts(in: ControlMessage(content: response.encoded()), for: ask, assistant: key)
            log.check("AP4 proposed model queried independently of current provider", hosts == listing && ask.requestClass == .inquiry
                      && !snapshot.accepts(choice) && snapshot.accepts(choice, listing: hosts))
            let different = try PickerHostQuery(context: context, model: saved.id).request(id: "lookup")
            log.refusedSomehow("AP5 late reply for another model") { _ = try AssistantDiscovery.hosts(in: response, for: different, assistant: key) }
            let unavailable = PickerHosts(query: query, failure: .stale)
            let notOffered = try PickerSelection(provider: server.id, model: model.id, effort: .high)
            let offered = try PickerSelection(provider: server.id, model: model.id, effort: .xhigh)
            let wrongHost = try PickerSelection(provider: router.id, model: proposed.id, effort: .max, host: .company("other"))
            log.check("AP6 exact efforts, stale listings and unlisted companies", snapshot.accepts(offered) && !snapshot.accepts(notOffered)
                      && !snapshot.accepts(choice, listing: unavailable) && !snapshot.accepts(wrongHost, listing: hosts))
            let selected = try AssistantOperation.Choice(basis: context.basis, selection: choice)
            let op = try AssistantOperation(operationID: "apply", computer: main, target: target, revision: nil, action: .pick(selected))
            let apply = try ControlMessage(content: op.request(id: "mutation", pairing: 1).encoded())
            let pending = try AssistantOperationResult(for: op, code: .pending)
            let receipt = try AssistantOperationResult(reply: pending.reply(to: apply), for: apply, assistant: key, pairing: 1)
            log.check("AP7 one numbered choice for this assistant alone", receipt == pending && op.matches(snapshot, listing: hosts)
                      && !op.routes(to: main) && op.routes(to: key) && apply.transport(sentBy: .phone) == .numbered)
            let newer = try PickerBasis(computer: main, target: target, basis: String(repeating: "b", count: 64))
            let fresh = try PickerSnapshot(context: newer, providers: [server, router], active: server.id)
            log.check("AP8 newer snapshot invalidates selection and listing", !op.matches(fresh, listing: hosts) && !fresh.accepts(choice, listing: hosts))
            log.refusedSomehow("AP9 duplicate provider") { _ = try PickerSnapshot(context: context, providers: [server, server], active: nil) }
            log.refusedSomehow("AP10 duplicate host") { _ = try PickerHosts(query: query, model: proposed, rows: [row, row]) }
            log.refusedSomehow("AP11 unsupported default effort") {
                _ = try PickerModel(id: "test", label: "Test", efforts: [.high], defaultEffort: .max)
            }
            log.refusedSomehow("AP12 host on another provider") { _ = try PickerSelection(provider: server.id, model: model.id, effort: .low, host: .automatic) }
            log.refusedSomehow("AP13 missing host") { _ = try PickerSelection(provider: router.id, model: saved.id, effort: .high) }
            log.refusedSomehow("AP14 host query without opt-in") { _ = try ControlMessage(content: replaced(ask.json, "caps", nil).encoded()) }
            log.refusedSomehow("AP15 untyped credential field") { _ = try PickerSelection(json: replaced(choice.json, "key", .string("forbidden"))) }
            let legacyRoute = #"{"t":"route_set","id":"legacy","effort":"high","expect":{}}"#
            let previous = try ControlMessage(content: legacyRoute)
            let legacyCommand = try ControlMessage(content: #"{"t":"command","id":"c","line":"/status"}"#)
            log.check("AP16 legacy route_set and command keep their schemas and transport",
                      sameBytes(previous.encoded(), legacyRoute) && previous.requestClass == .mutation
                        && legacyCommand.text("line") == "/status" && legacyCommand.transport(sentBy: .phone) == .numbered)
            let first = try AssistantIdentity(id: "default", generation: "first", key: main)
            let firstContext = try PickerBasis(computer: main, target: first, basis: context.basis)
            let firstSnapshot = try PickerSnapshot(context: firstContext, providers: [server], active: server.id)
            let custom = try AssistantOperation.Choice(basis: firstContext.basis, selection: offered)
            let create = try AssistantOperation(operationID: "new", computer: main, target: first, revision: 1,
                                                action: .create(name: "Travel", character: .tofu, choice: custom))
            let decoded = try AssistantOperation(json: create.json)
            log.check("AP17 explicit initial AI is bound to the main picker", decoded.matches(firstSnapshot) && !decoded.matches(snapshot))
            log.refused("AP18 picker byte budget", ControlFailure.tooLarge) {
                let models = try (0..<64).map { index in
                    try PickerModel(id: "m\(index)", label: String(repeating: "a", count: 256), efforts: [.high], defaultEffort: .high)
                }
                let large = try PickerProvider(id: "openai", label: "Provider", model: "m0", effort: .high, models: models)
                _ = try PickerSnapshot(context: context, providers: [large], active: large.id)
            }
            log.refusedSomehow("AP19 invalid policy disguised as a company") {
                _ = try PickerSelection(provider: router.id, model: saved.id, effort: .high, host: .company("automatic"))
            }
            let stopped = try PickerSnapshot.Change(operationID: "apply", status: .stale, selection: choice)
            let stale = try PickerSnapshot(context: newer, providers: [server], active: server.id, change: stopped)
            let restored = try PickerSnapshot(json: stale.json)
            log.check("AP20 stale choice stays visible after provider disappears", restored.change == stopped)
        } catch { log.check("AP0 picker fixtures", false, "\(error)") }
    }
}
