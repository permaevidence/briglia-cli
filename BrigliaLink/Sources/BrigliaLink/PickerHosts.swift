/// A read-only lookup for a proposed OpenRouter model, including one
/// entered manually. It never uses the currently active model as a fallback.
public struct PickerHostQuery: Sendable, Equatable {
    public let context: PickerBasis
    public let model: String

    public init(context: PickerBasis, model: String) throws {
        guard PickerSelection.validModel(model) else { throw ControlFailure.shape("model") }
        self.context = context
        self.model = model
    }

    public var json: LinkJSON {
        .object([.number("v", 2)] + context.members + [.text("model", model)])
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        guard try f.number("v") == 2 else { throw ControlFailure.shape("v") }
        let context = try PickerBasis(reading: &f)
        try self.init(context: context, model: f.string("model"))
        try f.finish()
    }

    public func request(id: String) throws -> ControlMessage {
        try ControlMessage(.stateGet, [.text("id", id), .init("sections", .array([.string("hosts")])),
                                       .init("caps", .array([.string(AssistantDiscovery.picker)])), .init("host_query", json)])
    }

    public init(request: ControlMessage) throws {
        guard request.type == .stateGet, let query = request.value("host_query"),
              request.value("sections") == .array([.string("hosts")]),
              request.value("caps")?.arrayValue?.contains(.string(AssistantDiscovery.picker)) == true,
              !request.has("provider"), !request.has("server") else { throw ControlFailure.rule("host query") }
        try self.init(json: query)
    }
}

public struct PickerHosts: Sendable, Equatable {
    public enum Failure: String, Sendable { case unavailable, timeout, stale, invalid }

    public struct Row: Sendable, Equatable {
        public let slug: String
        public let name: String
        public let degraded: Bool

        public init(slug: String, name: String, degraded: Bool) throws {
            guard try PickerHost(value: slug) == .company(slug), AssistantFields.display(name, max: 64) else {
                throw ControlFailure.rule("host row")
            }
            self.slug = slug
            self.name = name
            self.degraded = degraded
        }

        var json: LinkJSON {
            .object([.text("slug", slug), .text("name", name), .flag("degraded", degraded)])
        }

        init(json: LinkJSON) throws {
            var f = try AssistantFields(json)
            try self.init(slug: f.string("slug"), name: f.string("name"), degraded: f.flag("degraded"))
            try f.finish()
        }
    }

    public let query: PickerHostQuery
    public let model: PickerModel?
    public let rows: [Row]
    public let failure: Failure?

    public init(query: PickerHostQuery, model: PickerModel, rows: [Row]) throws {
        guard query.model == model.id, model.host != nil, rows.count <= 40,
              Set(rows.map(\.slug)).count == rows.count else { throw ControlFailure.rule("host listing") }
        self.query = query
        self.model = model
        self.rows = rows
        self.failure = nil
    }

    public init(query: PickerHostQuery, failure: Failure) {
        self.query = query
        self.model = nil
        self.rows = []
        self.failure = failure
    }

    public var json: LinkJSON {
        var fields: [LinkJSON.Member] = [.init("query", query.json)]
        if let failure { fields.append(.text("failure", failure.rawValue)) }
        if let model {
            fields.append(.init("model", model.json))
            fields.append(.init("rows", .array(rows.map(\.json))))
        }
        return .object(fields)
    }

    public init(json: LinkJSON) throws {
        var f = try AssistantFields(json)
        let query = try PickerHostQuery(json: f.require("query"))
        if let model = f.take("model") {
            try self.init(query: query, model: PickerModel(json: model), rows: f.list("rows", max: 40).map(Row.init(json:)))
        } else {
            self.init(query: query, failure: try f.word("failure"))
        }
        try f.finish()
    }
}
