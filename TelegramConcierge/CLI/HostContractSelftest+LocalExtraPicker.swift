#if os(macOS) && SWIFT_PACKAGE
import BrigliaLink
import Foundation

/// Direct group only. All scopes, settings and host rows are in memory.
@MainActor
enum HostContractLocalExtraPicker {
    private typealias Scope = PickerService.Scope
    private static let main = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    private static let other = "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
    private static let generation = "abcdef01-2345-4678-9abc-000000000001"
    private static let replacement = "abcdef01-2345-4678-9abc-000000000002"
    private static let model = "lab/current"
    private static let secret = "fixture-router"
    private static let store: PickerService.Store = {
        var pins = OpenRouterPinMap.Map.fresh(iid: "lab")
        pins.models["lab/saved"] = .init(hosts: ["one", "two"], by: .user, at: "2026-01-01")
        return [KeychainHelper.llmProviderKey: LLMProvider.openRouter.rawValue,
                KeychainHelper.openRouterApiKeyKey: secret, KeychainHelper.openRouterModelKey: model,
                KeychainHelper.openRouterReasoningEffortKey: "medium", OpenRouterPinMap.storageKey: OpenRouterPinMap.encode(pins)]
    }()

    static func run(_ log: HostCheckLog) {
        let process = ProcessInfo.processInfo
        let home = process.environment["HOME"] ?? ""
        let isolated = adaCLIVersion.hasSuffix("-dev") && process.processName != "briglia"
            && HostContractRoutePicker.checkRoots(log) && AssistantProfile.isDefault
            && home.count > "/tmp/bhc-".count && !home.dropFirst("/tmp/bhc-".count).contains("/")
            && StoragePaths.configRoot.path == home + "/c/briglia" && StoragePaths.dataRoot.path == home + "/d/briglia"
        log.check("LE01 private dev roots and direct group only", isolated && !HostContractSelftest.groups.contains("local-extra-picker"))
        guard isolated else { return }
        let completed = (try? exercise(log)) != nil
        finish(log, completed)
    }

    private static func exercise(_ log: HostCheckLog) throws {
        let computer = try LinkPublicKey(hex: main)
        let extra = try LinkPublicKey(hex: other)
        let target = try AssistantIdentity(id: "work", generation: generation, key: nil)
        let scope = Scope(computer: computer, target: target)
        let local = try LocalExtraPicker(scope: scope)
        let keyed = Scope(computer: computer, target: try .init(id: "work", generation: generation, key: extra))
        let primary = Scope(computer: computer, target: try .init(id: "default", generation: generation, key: computer))
        log.check("LE02 main, keyed and reserved profiles refused",
                  (try? LocalExtraPicker(scope: primary)) == nil && (try? LocalExtraPicker(scope: keyed)) == nil
                  && ["default", "all", "shared", "profiles", "Work", "-work"].allSatisfy { id in
                      (try? LocalExtraPicker(scope: .init(computer: computer, target: .init(id: id, generation: generation, key: nil)))) == nil
                  })
        log.check("LE03 canonical lowercase UUID required", ["old", generation.uppercased(), generation + "0"].allSatisfy { g in
            (try? LocalExtraPicker(scope: .init(computer: computer, target: .init(id: "work", generation: g, key: nil)))) == nil
        })
        let read = #"{"target":\#(target.json.encoded()),"computer":"\#(main)","v":2}"#
        try local.read(Data(read.utf8))
        let snapshot = try local.project(store, epoch: 7)
        let basis = snapshot.context.basis
        log.check("LE04 scoped read and stable projection", snapshot.context.target == target && snapshot.context.computer == computer
                  && snapshot.active == "openrouter" && snapshot.change == nil && !snapshot.json.encoded().contains(secret)
                  && (try? local.project(store, epoch: 7)) == snapshot)
        let normal = try PickerService.project(store, scope: keyed, epoch: 7).snapshot
        log.check("LE05 keyed projection unchanged and still refuses nil key",
                  (try? PickerService.project(store, scope: scope, epoch: 7)) == nil
                  && normal.providers == snapshot.providers && normal.active == snapshot.active && normal.context.basis != basis
                  && (try? PickerSnapshot(json: normal.json)) == normal)
        let router = snapshot.providers.first
        let current = router?.models.first { $0.id == model }
        log.check("LE06 preset, inactive remembered pin and exact efforts", router?.effort == .medium
                  && router?.models.first(where: { $0.id == OpenRouterPresets.picker[0].id })?.preset == "fireworks"
                  && router?.models.first(where: { $0.id == "lab/saved" })?.host == .remembered
                  && current?.efforts == [.minimal, .low, .medium, .high, .xhigh, .max])
        guard let current else { throw HostPickerRequest.Failure.unavailable }
        let list = #"{"v":2,"computer":"\#(main)","target":\#(target.json.encoded()),"basis":"\#(basis)","model":"lab/current"}"#
        let query = try local.list(Data(list.utf8), store: store)
        let hosts = try PickerHosts(query: query, model: current, rows: [.init(slug: "lab", name: "Lab", degraded: false)])
        let selection = try PickerSelection(provider: "openrouter", model: model, effort: .xhigh, host: .company("lab"))
        let choice = try AssistantOperation.Choice(basis: basis, selection: selection)
        let choose = #"{"action":"pick","op_id":"pick-1","v":2,"computer":"\#(main)","target":\#(target.json.encoded()),"choice":\#(choice.json.encoded())}"#
        let op = try local.choose(Data(choose.utf8), store: store)
        log.check("LE07 proposed host requires a matching listing", query.context == snapshot.context && query.model == model
                  && op.action == .pick(choice) && op.revision == nil && op.operationID == "pick-1"
                  && op.matches(snapshot, listing: hosts) && !op.matches(snapshot)
                  && !op.matches(snapshot, listing: .init(query: query, failure: .stale)))
        let reply = try local.reply(to: op, code: .pending, store: store)
        let pending = try local.project(store, epoch: 7, change: (op, .pending))
        let failed = try local.reply(to: op, code: .failed, store: store)
        log.check("LE08 correlated outcomes and pending selection", reply.matches(op) && reply.code == .pending
                  && failed.matches(op) && failed.code == .failed && reply.revision == nil
                  && pending.context == snapshot.context && pending.change?.operationID == op.operationID
                  && pending.change?.status == .pending && pending.change?.selection == selection)
        let next = try AssistantIdentity(id: "work", generation: replacement, key: nil)
        let sibling = try AssistantIdentity(id: "other", generation: generation, key: nil)
        let scopes = [Scope(computer: computer, target: next), Scope(computer: extra, target: target),
                      Scope(computer: computer, target: sibling)]
        let separated = try scopes.allSatisfy { candidate in
            let foreign = try LocalExtraPicker(scope: candidate)
            let view = try foreign.project(store, epoch: 7)
            return view.context.basis != basis && !op.matches(view, listing: hosts)
                && (try? foreign.read(Data(read.utf8))) == nil && (try? foreign.list(Data(list.utf8), store: store)) == nil
                && (try? foreign.choose(Data(choose.utf8), store: store)) == nil
                && (try? foreign.reply(to: op, code: .applied, store: store)) == nil
                && (try? foreign.project(store, epoch: 7, change: (op, .pending))) == nil
        }
        log.check("LE09 replacement, computer and profile are distinct for every verb", separated)
        var rotated = store
        rotated[KeychainHelper.openRouterApiKeyKey] = "fixture-rotated"
        let newer = try local.project(store, epoch: 8)
        let changed = try local.project(rotated, epoch: 7)
        log.check("LE10 epoch and account changes invalidate the basis", newer.context.basis != basis
                  && changed.context.basis != basis && !op.matches(newer, listing: hosts))
        try wire(log, local, keyed, normal, snapshot, hosts, op, reply)
        try malformed(log, local, read, list, choose, basis)
        try boundaries(log, local, keyed, op, choice)
    }

    private static func wire(_ log: HostCheckLog, _ local: LocalExtraPicker, _ keyed: Scope,
                             _ normal: PickerSnapshot, _ snapshot: PickerSnapshot, _ hosts: PickerHosts,
                             _ op: AssistantOperation, _ reply: AssistantOperationResult) throws {
        guard let key = keyed.target.key, let model = hosts.model, case .pick(let choice) = op.action
        else { throw HostPickerRequest.Failure.invalid }
        let query = try PickerHostQuery(context: normal.context, model: model.id)
        let listing = try PickerHosts(query: query, model: model, rows: hosts.rows)
        let pick = try AssistantOperation(operationID: op.operationID, computer: keyed.computer, target: keyed.target,
            revision: nil, action: .pick(.init(basis: normal.context.basis, selection: choice.selection)))
        let command = try pick.request(id: "cmd", pairing: 1)
        let result = try AssistantOperationResult(for: pick, code: .pending)
        let answer = try result.reply(to: command)
        log.check("LE11 keyed command and result still route and round trip", keyed.matches(pick)
                  && pick.matches(normal, listing: listing) && !pick.routes(to: keyed.computer)
                  && (try? AssistantOperation(request: command, assistant: key, pairing: 1)) == pick
                  && (try? AssistantOperationResult(reply: answer, for: command, assistant: key, pairing: 1)) == result)
        let read = try AssistantDiscovery.pickerRequest(id: "view")
        let ask = try query.request(id: "view")
        let state = try ControlMessage(.state, [.init("id", .string("view")), .init("v", .integer(1)),
            .init("sections", .object([.init("providers", .object([])), .init("hosts", .object([]))]))])
        let view = try AssistantDiscovery.adding(normal, to: state, for: read)
        let rows = try AssistantDiscovery.adding(listing, to: state, for: ask)
        log.check("LE12 keyed phone discovery still round trips",
                  (try? AssistantDiscovery.snapshot(in: view, for: read, assistant: key)) == normal
                  && (try? PickerHostQuery(request: ask)) == query
                  && (try? AssistantDiscovery.hosts(in: rows, for: ask, assistant: key)) == listing)
        log.check("LE13 no keyed picker or phone request is local",
                  (try? local.choose(Data(pick.json.encoded().utf8), store: store)) == nil
                  && (try? local.list(Data(query.json.encoded().utf8), store: store)) == nil
                  && (try? local.read(Data(read.encoded().utf8))) == nil
                  && (try? local.choose(Data(command.encoded().utf8), store: store)) == nil
                  && (try? local.list(Data(ask.encoded().utf8), store: store)) == nil
                  && (try? local.reply(to: pick, code: .pending, store: store)) == nil)
        log.check("LE14 local pick has no route or public constructor",
                  !op.routes(to: key) && !op.routes(to: keyed.computer) && !local.scope.matches(op) && !keyed.matches(op)
                  && (try? AssistantOperation(operationID: op.operationID, computer: op.computer, target: op.target,
                                             revision: nil, action: op.action)) == nil
                  && (try? AssistantOperation(json: op.json)) == nil && (try? op.request(id: "cmd", pairing: 1)) == nil)
        log.check("LE15 public result and reply reject local pick", !reply.matches(pick)
                  && (try? AssistantOperationResult(for: op, code: .pending)) == nil
                  && (try? AssistantOperationResult(json: reply.json)) == nil && (try? reply.reply(to: command)) == nil)
        log.check("LE16 public picker decoders require a key",
                  (try? PickerBasis(computer: op.computer, target: op.target, basis: choice.basis)) == nil
                  && (try? PickerSnapshot(json: snapshot.json)) == nil && (try? PickerHosts(json: hosts.json)) == nil
                  && (try? PickerHostQuery(json: hosts.query.json)) == nil && (try? hosts.query.request(id: "view")) == nil)
        func replacing(_ message: ControlMessage, _ from: LinkJSON, _ to: LinkJSON) -> ControlMessage? {
            try? ControlMessage(content: message.encoded().replacingOccurrences(of: from.encoded(), with: to.encoded()))
        }
        log.check("LE17 wire controls reject nil-key command, result and host query",
                  replacing(command, pick.json, op.json) == nil && replacing(answer, result.json, reply.json) == nil
                  && replacing(ask, query.json, hosts.query.json) == nil)
        // State section bodies are opaque until the typed discovery read.
        let badView = replacing(view, normal.json, snapshot.json)
        let badRows = replacing(rows, listing.json, hosts.json)
        log.check("LE18 phone discovery rejects local snapshot and hosts",
                  badView.flatMap { try? AssistantDiscovery.snapshot(in: $0, for: read, assistant: key) } == nil
                  && badRows.flatMap { try? AssistantDiscovery.hosts(in: $0, for: ask, assistant: key) } == nil
                  && (try? AssistantDiscovery.adding(hosts, to: state, for: ask)) == nil)
        let edit = try AssistantOperation(operationID: op.operationID, computer: op.computer, target: op.target,
                                          revision: 1, action: .edit(name: "Work", character: nil))
        log.check("LE19 no other action, even for this same unkeyed extra",
                  (try? local.choose(Data(edit.json.encoded().utf8), store: store)) == nil
                  && (try? local.reply(to: edit, code: .applied, store: store)) == nil
                  && (try? local.project(store, epoch: 7, change: (edit, .pending))) == nil)
    }

    private static func malformed(_ log: HostCheckLog, _ local: LocalExtraPicker, _ read: String,
                                  _ list: String, _ choose: String, _ basis: String) throws {
        func refused(_ transform: (String) -> Data) -> Bool {
            (try? local.read(transform(read))) == nil && (try? local.list(transform(list), store: store)) == nil
                && (try? local.choose(transform(choose), store: store)) == nil
        }
        func replace(_ part: String, _ value: String) -> Bool {
            refused { Data($0.replacingOccurrences(of: part, with: value).utf8) }
        }
        func badPick(_ part: String, _ value: String) -> Bool {
            let changed = choose.replacingOccurrences(of: part, with: value)
            return changed != choose && (try? local.choose(Data(changed.utf8), store: store)) == nil
        }
        func badModelOrBasis(_ part: String, _ value: String) -> Bool {
            let changed = list.replacingOccurrences(of: part, with: value)
            return badPick(part, value) && (try? local.list(Data(changed.utf8), store: store)) == nil
        }
        let version = #""v":2"#
        let id = #""id":"work""#
        log.check("LE20 key must be absent and computer mandatory",
                  replace(id, id + #","key":null"#) && replace(id, id + #","key":"\#(other)""#)
                  && replace(id, id + #","key":"\#(main)""#) && replace(#""computer":"\#(main)","#, "")
                  && replace(main, main.uppercased()) && replace(generation, generation.uppercased()))
        log.check("LE21 exact fields, nested and escaped duplicate names",
                  replace(version, version + #","caller":true"#) && replace(version, version + #","\u0076":2"#)
                  && replace(id, id + #","name":"Work""#) && replace(id, id + #","i\u0064":"work""#)
                  && badPick(#""effort":"xhigh""#, #""effort":"xhigh","effort":"low""#))
        log.check("LE22 integer v2, compact UTF-8 and one object only",
                  ["1", "2.0", "2e0", "true", "null", #""2""#].allSatisfy { replace(version, #""v":"# + $0) }
                  && refused { Data((" " + $0).utf8) } && refused { Data(($0 + "\n").utf8) }
                  && refused { Data([0xff]) + Data($0.utf8) } && refused { Data(($0 + "{}").utf8) }
                  && refused { Data($0.dropLast().utf8) })
        let escaped = choose.replacingOccurrences(of: "work", with: #"w\u006frk"#)
        let op = try local.choose(Data(escaped.utf8), store: store)
        // The same legal ASCII strings are much larger in escaped form.
        func expanded(_ text: String) -> Data {
            let parts = text.components(separatedBy: "\"").enumerated().map { index, part in
                index.isMultiple(of: 2) ? part : part.utf8.map { "\\u00" + String($0, radix: 16) }.joined()
            }
            return Data(parts.joined(separator: "\"").utf8)
        }
        let longModel = String(repeating: "m", count: 300)
        let longList = list.replacingOccurrences(of: model, with: longModel)
        let longPick = choose.replacingOccurrences(of: model, with: longModel)
            .replacingOccurrences(of: "pick-1", with: String(repeating: "p", count: 64))
            .replacingOccurrences(of: "lab", with: String(repeating: "h", count: 64))
        let largeList = expanded(longList), largePick = expanded(longPick)
        log.check("LE23 valid escapes and per-verb byte ceilings", op.target == local.scope.target
                  && (try? local.read(expanded(read))) != nil && (try? local.read(Data(repeating: 97, count: 1_025))) == nil
                  && (try? local.list(Data(longList.utf8), store: store)) != nil && largeList.count > 2_048
                  && (try? local.list(largeList, store: store)) == nil
                  && (try? local.choose(Data(longPick.utf8), store: store)) != nil && largePick.count > 4_096
                  && (try? local.choose(largePick, store: store)) == nil)
        log.check("LE24 no revision, other action or invalid operation id",
                  badPick(version, version + #","revision":null"#) && badPick(version, version + #","revision":1"#)
                  && badPick(#""action":"pick""#, #""action":"create""#)
                  && ["", "a/b", String(repeating: "a", count: 65)].allSatisfy { badPick("pick-1", $0) })
        log.check("LE25 typed basis, model and selection required",
                  badModelOrBasis(basis, String(repeating: "A", count: 64)) && badModelOrBasis(basis, "short")
                  && badModelOrBasis(model, "invalid?query") && badModelOrBasis(model, String(repeating: "m", count: 301))
                  && badPick("xhigh", "unknown") && badPick("openrouter", "openai")
                  && badPick(#""host":"lab""#, #""host":null"#) && badPick(#""host":"lab""#, #""host":"off""#))
        var rotated = store
        rotated[KeychainHelper.openRouterApiKeyKey] = op.operationID
        log.check("LE26 decoded credentials and later collisions never echoed",
                  badModelOrBasis(model, secret) && badModelOrBasis(model, "sk-example")
                  && badPick("pick-1", #"fixture\u002drouter"#) && badPick(#""host":"lab""#, #""host":"sk-example""#)
                  && (try? local.reply(to: op, code: .failed, store: rotated)) == nil
                  && (try? local.project(rotated, epoch: 7, change: (op, .pending))) == nil)
        var unsafe = store
        unsafe[KeychainHelper.openRouterModelKey] = "lab/" + secret
        var damaged = store
        damaged[ProviderServers.listKey] = "["
        var corrupt = store
        corrupt[OpenRouterPinMap.storageKey] = "{"
        log.check("LE27 projection refuses leaked credentials and damaged stores",
                  [unsafe, damaged, corrupt].allSatisfy { (try? local.project($0, epoch: 7)) == nil }
                  && (try? local.choose(Data(choose.utf8), store: damaged)) == nil)
        var login = store
        login[ProviderProfiles.subscriptionModelKey] = "lab"
        var official = store
        official[ChatGPTRoute.routeKey] = "siwc"
        official[ChatGPTRoute.siwcModelKey] = "lab"
        log.check("LE28 no external login lookups or inferred epoch",
                  (try? local.project(login, epoch: 7)) == nil && (try? local.project(official, epoch: 7)) == nil
                  && (try? local.project(store, epoch: -1)) == nil)
    }

    private static func boundaries(_ log: HostCheckLog, _ local: LocalExtraPicker, _ keyed: Scope,
                                   _ op: AssistantOperation, _ choice: AssistantOperation.Choice) throws {
        let computer = keyed.computer
        let old = try AssistantIdentity(id: "work", generation: "old", key: nil)
        let otherRow = try AssistantIdentity(id: "work", generation: replacement, key: nil)
        log.check("LE29 package constructors also enforce the local scope",
                  (try? PickerBasis(localExtraComputer: computer, target: keyed.target, basis: choice.basis)) == nil
                  && (try? AssistantOperation(localExtraComputer: computer, target: keyed.target,
                                              operationID: "pick", choice: choice)) == nil
                  && (try? AssistantOperation(localExtraComputer: computer, target: old,
                                              operationID: "pick", choice: choice)) == nil
                  && (try? AssistantOperationResult(localExtraComputer: computer, target: otherRow,
                                                    for: op, code: .failed)) == nil)
        let empty = try PickerService.project([:], scope: keyed, epoch: 0)
        let localEmpty = try local.project([:], epoch: 0)
        func emptyBasis(_ domain: String, _ target: AssistantIdentity) -> String {
            let input = LinkJSON.array([.string(domain), .string(main), target.json, .integer(0),
                                        .string(empty.routes.basis), .string(SettingsDigest.of(pairs: [:])), .array([])])
            return OpenRouterPinMap.sha256(input.encoded())
        }
        log.check("LE30 distinct digest domains even with no configured routes", localEmpty.providers.isEmpty
                  && localEmpty.context.basis == emptyBasis("local_extra_picker_v2", local.scope.target)
                  && empty.snapshot.context.basis == emptyBasis("picker_v2", keyed.target))
        var stale = store
        stale[ProviderServers.customBindingKey] = "srv-missing"
        stale[ProviderProfiles.customModelKey] = model
        stale[ProviderProfiles.customBaseURLKey] = "https://example.invalid/v1"
        stale[ProviderProfiles.customApiKeyKey] = "fixture-carrier"
        log.check("LE31 a missing saved server cannot be rebuilt from a carrier",
                  (try? local.project(stale, epoch: 7)) == nil && (try? PickerService.project(stale, scope: keyed, epoch: 7)) == nil)
    }

    private static func finish(_ log: HostCheckLog, _ completed: Bool) {
        log.check("LE32 completed in-memory fixtures", completed)
    }
}
#endif
