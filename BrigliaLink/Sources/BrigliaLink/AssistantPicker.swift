import Foundation

/// Exact wire values. Each model advertises its own subset and default.
public enum PickerEffort: String, CaseIterable, Sendable {
    case providerDefault = "default"
    case none, minimal, low, medium, high, xhigh, max
}

/// A single company or an explicit policy for this OpenRouter model.
public enum PickerHost: Sendable, Equatable {
    case automatic, preset, remembered
    case company(String)

    public var value: String {
        switch self {
        case .automatic: return "automatic"
        case .preset: return "default"
        case .remembered: return "remembered"
        case .company(let slug): return slug
        }
    }

    public init(value: String) throws {
        guard LinkText.isToken(value, maximumBytes: 64), value == value.lowercased(),
              !["off", "auto", "none", "clear", "forget"].contains(value) else { throw ControlFailure.shape("host") }
        switch value {
        case "automatic": self = .automatic
        case "default": self = .preset
        case "remembered": self = .remembered
        default: self = .company(value)
        }
    }
}

public struct PickerSelection: Sendable, Equatable {
    public let provider: String
    public let model: String
    public let effort: PickerEffort
    public let host: PickerHost?

    static func validProvider(_ id: String) -> Bool {
        LinkText.isLabel(id, maximumBytes: 71) && (["openrouter", "openai", "chatgpt", "opencode"].contains(id)
            || (id.hasPrefix("server:") && LinkText.isToken(String(id.dropFirst(7)), maximumBytes: 64)))
    }

    static func validModel(_ id: String) -> Bool {
        LinkText.isLabel(id, maximumBytes: 300) && !id.contains("://") && !id.contains("?") && !id.contains("#")
    }

    public init(provider: String, model: String, effort: PickerEffort, host: PickerHost? = nil) throws {
        guard Self.validProvider(provider), Self.validModel(model),
              (provider == "openrouter") == (host != nil) else { throw ControlFailure.rule("selection") }
        if let host, try PickerHost(value: host.value) != host { throw ControlFailure.shape("host") }
        self.provider = provider
        self.model = model
        self.effort = effort
        self.host = host
    }

    public var json: LinkJSON {
        var fields: [LinkJSON.Member] = [.text("provider", provider), .text("model", model), .text("effort", effort.rawValue)]
        if let host { fields.append(.text("host", host.value)) }
        return .object(fields)
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        try self.init(provider: f.string("provider"), model: f.string("model"), effort: f.word("effort"),
                      host: f.optionalString("host").map(PickerHost.init(value:)))
        try f.finish()
    }
}

public struct PickerModel: Sendable, Equatable {
    public let id: String
    public let label: String
    public let efforts: [PickerEffort]
    public let defaultEffort: PickerEffort
    /// The saved policy for this model, including inactive models.
    public let host: PickerHost?
    public let preset: String?

    public init(id: String, label: String, efforts: [PickerEffort], defaultEffort: PickerEffort,
                host: PickerHost? = nil, preset: String? = nil) throws {
        guard PickerSelection.validModel(id), AssistantFields.display(label, max: 256),
              efforts.count <= PickerEffort.allCases.count, efforts.contains(defaultEffort),
              Set(efforts).count == efforts.count else { throw ControlFailure.rule("picker model") }
        if let host, try PickerHost(value: host.value) != host { throw ControlFailure.shape("host") }
        if let preset {
            guard host != nil, try PickerHost(value: preset) == .company(preset) else { throw ControlFailure.shape("preset") }
        } else if host == .preset { throw ControlFailure.missing("preset") }
        self.id = id
        self.label = label
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.host = host
        self.preset = preset
    }

    public var json: LinkJSON {
        var fields: [LinkJSON.Member] = [
            .text("id", id), .text("label", label), .init("efforts", .array(efforts.map { .string($0.rawValue) })),
            .text("default_effort", defaultEffort.rawValue),
        ]
        if let host { fields.append(.text("host", host.value)) }
        if let preset { fields.append(.text("preset", preset)) }
        return .object(fields)
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        let efforts = try f.list("efforts", max: PickerEffort.allCases.count).map { value -> PickerEffort in
            guard let text = value.stringValue, let effort = PickerEffort(rawValue: text),
                  LinkText.same(text, effort.rawValue) else { throw ControlFailure.shape("efforts") }
            return effort
        }
        try self.init(id: f.string("id"), label: f.string("label"), efforts: efforts, defaultEffort: f.word("default_effort"),
                      host: f.optionalString("host").map(PickerHost.init(value:)), preset: f.optionalString("preset"))
        try f.finish()
    }
}

public struct PickerProvider: Sendable, Equatable {
    public let id: String
    public let label: String
    public let model: String
    public let effort: PickerEffort
    public let models: [PickerModel]

    public init(id: String, label: String, model: String, effort: PickerEffort, models: [PickerModel]) throws {
        guard PickerSelection.validProvider(id), AssistantFields.display(label, max: 128),
              (1...64).contains(models.count), Set(models.map(\.id)).count == models.count,
              models.allSatisfy({ ($0.host != nil) == (id == "openrouter") }),
              models.first(where: { LinkText.same($0.id, model) })?.efforts.contains(effort) == true else {
            throw ControlFailure.rule("picker provider")
        }
        self.id = id
        self.label = label
        self.model = model
        self.effort = effort
        self.models = models
    }

    public var json: LinkJSON {
        .object([.text("id", id), .text("label", label), .text("model", model), .text("effort", effort.rawValue),
                 .init("models", .array(models.map(\.json)))])
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        try self.init(id: f.string("id"), label: f.string("label"), model: f.string("model"), effort: f.word("effort"),
                      models: f.list("models", max: 64).map(PickerModel.init(json:)))
        try f.finish()
    }
}

/// A snapshot and all subsequent queries/edits share this exact binding.
public struct PickerBasis: Sendable, Equatable {
    public let computer: LinkPublicKey
    public let target: AssistantIdentity
    public let basis: String

    public init(computer: LinkPublicKey, target: AssistantIdentity, basis: String) throws {
        try target.check(computer: computer)
        guard target.key != nil, LinkHex.isLowerHex(basis, count: 64) else { throw ControlFailure.rule("picker basis") }
        self.computer = computer
        self.target = target
        self.basis = basis
    }

    var members: [LinkJSON.Member] {
        [.text("computer", computer.hex), .init("target", target.json), .text("basis", basis)]
    }

    init(reading f: inout AssistantFields) throws {
        try self.init(computer: f.key("computer"), target: AssistantIdentity(json: f.require("target")), basis: f.string("basis"))
    }
}

public struct PickerSnapshot: Sendable, Equatable {
    public struct Change: Sendable, Equatable {
        public enum Status: String, Sendable { case pending, applied, stale, failed }
        public let operationID: String
        public let status: Status
        public let selection: PickerSelection

        public init(operationID: String, status: Status, selection: PickerSelection) throws {
            guard LinkText.isToken(operationID, maximumBytes: 64) else { throw ControlFailure.shape("op_id") }
            self.operationID = operationID
            self.status = status
            self.selection = selection
        }

        var json: LinkJSON {
            .object([.text("op_id", operationID), .text("status", status.rawValue), .init("selection", selection.json)])
        }

        init(json: LinkJSON) throws {
            var f = try AssistantFields(json)
            try self.init(operationID: f.string("op_id"), status: f.word("status"), selection: PickerSelection(json: f.require("selection")))
            try f.finish()
        }
    }

    public let context: PickerBasis
    public let providers: [PickerProvider]
    public let active: String?
    public let change: Change?

    public init(context: PickerBasis, providers: [PickerProvider], active: String?, change: Change? = nil) throws {
        guard providers.count <= 32, Set(providers.map(\.id)).count == providers.count,
              providers.reduce(0, { $0 + $1.models.count }) <= 128,
              active == nil || providers.contains(where: { LinkText.same(active, $0.id) }) else { throw ControlFailure.rule("picker rows") }
        self.context = context
        self.providers = providers
        self.active = active
        self.change = change
        guard json.encoded().utf8.count <= 20_000 else { throw ControlFailure.tooLarge }
    }

    public var json: LinkJSON {
        var fields = [LinkJSON.Member.number("v", 2)] + context.members
        fields.append(.init("providers", .array(providers.map(\.json))))
        if let active { fields.append(.text("active", active)) }
        if let change { fields.append(.init("change", change.json)) }
        return .object(fields)
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        guard try f.number("v") == 2 else { throw ControlFailure.shape("v") }
        let context = try PickerBasis(reading: &f)
        try self.init(context: context, providers: f.list("providers", max: 32).map(PickerProvider.init(json:)),
                      active: f.optionalString("active"), change: f.take("change").map(Change.init(json:)))
        try f.finish()
    }

    /// Check the exact advertised effort and any proposed company against
    /// the matching listing. Commit still requires a fresh authority check.
    public func accepts(_ choice: PickerSelection, listing: PickerHosts? = nil) -> Bool {
        guard let provider = providers.first(where: { $0.id == choice.provider }) else { return false }
        let saved = provider.models.first { $0.id == choice.model }
        if let listing {
            guard choice.provider == "openrouter", listing.query.context == context, listing.query.model == choice.model,
                  listing.failure == nil, saved == nil || saved == listing.model else { return false }
        }
        guard let model = saved ?? listing?.model, model.efforts.contains(choice.effort) else { return false }
        switch choice.host {
        case nil, .automatic: return true
        case .preset: return model.preset != nil
        case .remembered: return model.host == .remembered
        case .company(let slug): return model.host == choice.host || listing?.rows.contains(where: { $0.slug == slug }) == true
        }
    }
}
