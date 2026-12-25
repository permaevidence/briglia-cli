/// The control types of Briglia Link v1 (plan §4.2). The raw value is the
/// `t` member on the wire.
public enum ControlType: String, CaseIterable, Sendable {
    case pairRequest = "pair_request"
    case pairOK = "pair_ok"
    case hello
    case reconcile = "sync"
    case ack
    case status
    case presence
    case menu
    case command
    case routeSet = "route_set"
    case stop
    case result
    case stateGet = "state_get"
    case state
    case stateChanged = "state_changed"
    case keyAdd = "key_add"
    case keyReplace = "key_replace"
    case serverCheck = "server_check"
    case serverSave = "server_save"
    case removal = "remove"
    case signIn = "siwc"
    case computerLogin = "chatgpt_computer_login"
    case providerResult = "provider_result"
    case pushRegister = "push_register"
    case relays
    case unpair
    case unpaired
    case wipe

    /// The types a request outside the numbered stream that changes
    /// something can have (it carries a secret): the only types a request
    /// record is ever made for.
    static let recorded: [ControlType] = [.keyAdd, .keyReplace, .serverSave, .signIn]

    /// The type with this wire name, compared by bytes.
    static func named(_ name: String) -> ControlType? {
        allCases.first { LinkText.same($0.rawValue, name) }
    }
}

/// Words and bounds the tables below share.
enum ControlWords {
    static let whole: ControlRule = .integer(0, LinkNumber.maximum)
    static let positive: ControlRule = .integer(1, LinkNumber.maximum)
    static let id: ControlRule = .token(64)
    static let challenge: ControlRule = .hex(32)
    static let key: ControlRule = .label(512)
    static let address: ControlRule = .label(512)
    static let model: ControlRule = .label(200)
    static let revision: ControlRule = .label(128)
    static let sections = ["status", "settings", "providers", "servers", "models", "hosts", "assistants", "phones"]
    static let platforms = ["ios", "android", "sim"]
    static let keyProviders = ["openrouter", "opencode", "openai"]
    /// What became of an item (plan §4.7 item 8) and the answers that
    /// settle nothing.
    static let settled = ["message", "queued", "held", "buffered", "signin", "refused", "result", "uncertain"]
    static let unsettled = ["in_progress", "not_saved", "unresolved", "accepted", "stale", "conflict", "expired"]
    static let signInActions = ["start", "finish", "status", "cancel", "use", "logout"]
    static let numberedSignInActions = ["start", "cancel", "use", "logout"]
}

extension ControlType {
    /// The closed schema of the type.
    var fields: [ControlField] {
        typealias F = ControlField
        typealias W = ControlWords
        switch self {
        case .pairRequest:
            return [F.secret("secret", .token(22), required: true), F.required("name", .text(64)),
                    F.required("app", .label(32)), F.required("platform", .choice(W.platforms))]
        case .pairOK:
            return [F.required("pairing", W.positive), F.required("wipe", W.whole)]
        case .hello:
            return [F.required("n", W.challenge), F.possible("s", W.positive), F.possible("echo", W.challenge), F.possible("wipe", W.whole),
                    F.possible("floor", W.whole), F.possible("cutoff", W.whole), F.possible("high", W.whole),
                    F.possible("accepted", W.whole), F.possible("pairing", W.positive)]
        case .reconcile:
            return [F.required("echo", W.challenge), F.required("have", W.whole), F.required("wipe", W.whole)]
        case .ack:
            return [F.possible("upto", W.whole), F.possible("mid", W.id), F.possible("gen", W.whole),
                    F.possible("seq", W.positive), F.possible("state", .choice(W.settled + W.unsettled)),
                    F.possible("ok", .flag), F.possible("code", .token(32)), F.possible("text", .text(16_000))]
        case .status:
            return [F.required("state", .choice(["thinking", "working", "idle"])), F.possible("text", .text(256))]
        case .presence:
            return [F.required("state", .choice(["active", "background", "away"]))]
        case .menu:
            return [F.required("text", .text(4_096)),
                    F.required("buttons", .list(.record([F.required("label", .text(64)), F.required("line", .text(256))]), 12))]
        case .command:
            return [F.required("id", W.id), F.required("line", .text(512))]
        case .routeSet:
            return [F.required("id", W.id), F.possible("provider", .token(32)), F.possible("server", .token(64)),
                    F.possible("model", W.model), F.possible("effort", .token(16)), F.possible("host", .label(100)),
                    F.required("expect", .record([
                        F.possible("provider", .token(32)), F.possible("server", .token(64)), F.possible("route", .token(16)),
                        F.possible("model", W.model), F.possible("effort", .token(16)), F.possible("basis", .label(200)),
                    ]))]
        case .stop:
            return [F.required("id", W.id)]
        case .result:
            return [F.required("id", W.id), F.required("ok", .flag), F.required("code", .token(32)),
                    F.required("lines", .list(.text(4_096), 200))]
        case .stateGet:
            // Build 7 advertises updates_ui after seeing schema 1. Unknown
            // capability tokens have no effect. Absence preserves old peers.
            return [F.required("id", W.id), F.required("sections", .list(.choice(W.sections), 8)),
                    F.possible("caps", .list(.token(32), 8)),
                    F.possible("provider", .token(32)), F.possible("server", .token(64)), F.possible("host_query", .later)]
        case .state:
            return [F.required("id", W.id), F.required("v", .integer(1, 1_000)), F.required("sections", .keyed(W.sections)),
                    F.secret("grant", .later, required: false)]
        case .stateChanged:
            return [F.possible("sections", .list(.choice(W.sections), 8))]
        case .keyAdd:
            return [F.required("id", W.id), F.required("provider", .choice(W.keyProviders)),
                    F.secret("key", W.key, required: true), F.possible("model", W.model)]
        case .keyReplace:
            return [F.required("id", W.id), F.required("provider", .choice(W.keyProviders)),
                    F.secret("key", W.key, required: true), F.possible("model", W.model),
                    F.required("expect", .record([F.required("revision", W.revision)]))]
        case .serverCheck:
            return [F.required("id", W.id), F.required("address", W.address), F.secret("key", W.key, required: false)]
        case .serverSave:
            return [F.required("id", W.id), F.possible("server", .token(64)),
                    F.possible("expect", .record([F.required("address", W.address), F.required("revision", W.revision)])),
                    F.required("name", .text(64)), F.required("address", W.address), F.secret("key", W.key, required: false),
                    F.required("model", W.model), F.required("protocol", .choice(["responses", "chat"]))]
        case .removal:
            return [F.required("id", W.id), F.possible("provider", .token(32)), F.possible("server", .token(64)),
                    F.required("expect", .record([F.required("revision", W.revision)]))]
        case .signIn:
            return [F.required("id", W.id), F.required("action", .choice(W.signInActions)),
                    F.secret("address", .label(4_096), required: false),
                    F.possible("expect", .record([
                        F.possible("route", .token(16)), F.possible("client", .label(128)),
                        F.possible("generation", W.whole), F.possible("attempt", .token(64)),
                    ]))]
        case .computerLogin:
            return [F.required("id", W.id), F.required("action", .choice(["use", "logout"])),
                    F.required("expect", .record([F.required("route", .token(16)), F.required("generation", W.whole)]))]
        case .providerResult:
            return [F.required("id", W.id), F.required("ok", .flag), F.required("code", .token(32)),
                    F.possible("status", .choice(["applied", "pending"])), F.possible("state", .later)]
        case .pushRegister:
            return [F.required("id", W.id), F.required("token", .label(200)), F.required("capability", .label(200)),
                    F.required("environment", .choice(["production", "sandbox"])), F.possible("notification_route", .hex(32))]
        case .relays:
            return [F.required("version", W.positive), F.required("set", .list(W.address, 8))]
        case .unpair:
            return []
        case .unpaired:
            // `erase`: the computer removed this phone and asks it to erase
            // its chat of this assistant (stage S6, "Remove and erase").
            // Absent on a plain removal, so a plain farewell is the same
            // bytes as before. (The assistant never writes `false`; it is
            // read as a plain removal.)
            return [F.possible("erase", .flag)]
        case .wipe:
            return [F.required("gen", W.positive)]
        }
    }

    /// Disjoint numbered forms. No line can accompany a typed operation,
    /// and no opaque provider state can ride along with its receipt.
    func checkedFields(_ members: [LinkJSON.Member]) throws -> [LinkJSON.Member] {
        typealias F = ControlField
        let operation = members.contains { LinkText.same($0.name, "operation") }
        var schema = fields
        if operation && (self == .command || self == .providerResult) {
            schema = [F.required("id", ControlWords.id)]
            if self == .providerResult {
                schema += [F.required("ok", .flag), F.required("code", .token(32))]
            }
            schema += [F.required("pairing", ControlWords.positive), F.required("operation", .later)]
        }
        let ordered = try ControlSchema.checked(members, schema)
        if ordered.count != members.count && (self == .pushRegister || operation || members.contains(where: {
            LinkText.same($0.name, "host_query") || LinkText.same($0.name, "grant")
        })) { throw ControlFailure.json(.duplicateName) }
        return ordered
    }

    /// Rules across fields that the field table cannot say.
    func checkRules(_ message: ControlMessage) throws {
        switch self {
        case .command where message.has("operation"):
            _ = try AssistantOperation(request: message)
        case .providerResult where message.has("operation"):
            _ = try AssistantOperationResult(message: message)
        case .stateGet where message.has("host_query"):
            _ = try PickerHostQuery(request: message)
        case .state where message.has("grant"):
            _ = try AssistantEnrollment.parse(message)
        case .ack:
            // Exactly one shape: the phone's cumulative `upto`, or the
            // assistant's answer about one item or request (`mid`, `state`).
            let cumulative = message.has("upto")
            let answer = message.has("mid") || message.has("state") || message.has("gen") || message.has("seq")
                || message.has("ok") || message.has("code") || message.has("text")
            guard cumulative != answer else { throw ControlFailure.rule("ack shape") }
            if answer {
                guard message.has("mid"), message.has("state") else { throw ControlFailure.rule("ack answer") }
                guard message.has("gen") == message.has("seq") else { throw ControlFailure.rule("ack number") }
            }
        case .hello:
            // Reconciliation data travels only in a hello that answers a
            // challenge, and then all of it.
            let data = ["wipe", "floor", "cutoff", "high", "accepted", "pairing"].filter { message.has($0) }
            guard data.isEmpty || (data.count == 6 && message.has("echo")) else { throw ControlFailure.rule("hello data") }
            // A phone's hello numbers its session; an answer echoes instead.
            guard !(message.has("s") && message.has("echo")) else { throw ControlFailure.rule("hello session") }
        case .keyAdd, .keyReplace:
            // A key alone does not configure these two providers (plan §3.9).
            let provider = message.text("provider") ?? ""
            if LinkText.same(provider, "openai") || LinkText.same(provider, "opencode") {
                guard message.has("model") else { throw ControlFailure.rule("key model") }
            }
        case .serverSave:
            guard message.has("server") == message.has("expect") else { throw ControlFailure.rule("server expect") }
        case .removal:
            guard message.has("provider") != message.has("server") else { throw ControlFailure.rule("remove target") }
        case .signIn:
            let action = message.text("action") ?? ""
            let finish = LinkText.same(action, "finish")
            guard message.has("address") == finish else { throw ControlFailure.rule("siwc address") }
            // What each action was issued against (plan §3.9): the login
            // for `use` and `logout`, the attempt for `cancel` and
            // `finish`, nothing for `start` and `status`.
            let present = message.value("expect")?.members.map { $0.map { $0.name } }
            func exactly(_ wanted: [String]) -> Bool {
                guard let present, present.count == wanted.count else { return false }
                return wanted.allSatisfy { LinkText.list(present, has: $0) }
            }
            if LinkText.same(action, "use") || LinkText.same(action, "logout") {
                guard exactly(["route", "client", "generation"]) else { throw ControlFailure.rule("siwc expect") }
            } else if finish || LinkText.same(action, "cancel") {
                guard exactly(["attempt"]) else { throw ControlFailure.rule("siwc expect") }
            } else {
                guard present == nil else { throw ControlFailure.rule("siwc expect") }
            }
        case .routeSet:
            guard message.has("provider") || message.has("server") || message.has("model") || message.has("effort")
                || message.has("host") else { throw ControlFailure.rule("route change") }
        default:
            break
        }
    }

    /// How a message of this type travels when `party` transmits it; nil
    /// when that party may not transmit it at all.
    func transport(of message: ControlMessage, sentBy party: LinkParty) -> ControlTransport? {
        switch (self, party) {
        case (.state, .assistant) where message.has("grant"):
            return .ephemeral
        case (.pairRequest, .phone), (.reconcile, .phone), (.unpair, .phone), (.stateGet, .phone),
             (.keyAdd, .phone), (.keyReplace, .phone), (.serverCheck, .phone):
            return .durable
        case (.pairOK, .assistant), (.unpaired, .assistant), (.wipe, .assistant), (.state, .assistant),
             (.reconcile, .assistant):
            return .durable
        case (.hello, _):
            return .durable
        case (.ack, .phone):
            return message.has("upto") ? .ephemeral : nil
        case (.ack, .assistant):
            return message.has("upto") ? nil : .durable
        case (.status, .assistant), (.stateChanged, .assistant), (.presence, .phone):
            return .ephemeral
        case (.command, .phone), (.routeSet, .phone), (.stop, .phone), (.removal, .phone), (.computerLogin, .phone),
             (.pushRegister, .phone):
            return .numbered
        case (.menu, .assistant), (.result, .assistant), (.providerResult, .assistant), (.relays, .assistant):
            return .numbered
        case (.serverSave, .phone):
            return message.has("key") ? .durable : .numbered
        case (.signIn, .phone):
            return LinkText.list(ControlWords.numberedSignInActions, has: message.text("action") ?? "") ? .numbered : .durable
        default:
            return nil
        }
    }

    /// The request class of a message a phone transmits; nil when it is not
    /// a request.
    func requestClass(of message: ControlMessage) -> RequestClass? {
        switch self {
        case .stateGet:
            return .inquiry
        case .serverCheck:
            return message.has("key") ? .secretInquiry : .inquiry
        case .keyAdd, .keyReplace:
            return .secretMutation
        case .serverSave:
            return message.has("key") ? .secretMutation : .mutation
        case .signIn:
            if LinkText.same(message.text("action"), "finish") { return .secretMutation }
            if LinkText.same(message.text("action"), "status") { return .inquiry }
            return .mutation
        case .command, .routeSet, .stop, .removal, .computerLogin, .pushRegister:
            return .mutation
        default:
            return nil
        }
    }
}

extension ControlMessage {
    /// How this message travels when `party` transmits it.
    public func transport(sentBy party: LinkParty) -> ControlTransport? {
        type.transport(of: self, sentBy: party)
    }

    /// The request class, for a message a phone transmits.
    public var requestClass: RequestClass? { type.requestClass(of: self) }
}

extension LinkText {
    static func same(_ one: String?, _ other: String) -> Bool {
        guard let one else { return false }
        return same(one, other)
    }
}
