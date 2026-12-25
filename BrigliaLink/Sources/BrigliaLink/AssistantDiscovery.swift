/// Discovery always uses existing state sections. Keep the opt-ins
/// independent. A legacy state with only lines/providers confers no rights.
public enum AssistantDiscovery {
    public static let computer = "computer_v1"
    public static let picker = "picker_v2"
    public static let pushRoute = "push_route_v1"

    /// Ask separately on each authenticated link, including extra assistants.
    /// Use a fresh id and keep the outstanding request only for this connection.
    public static func pushRouteRequest(id: String) throws -> ControlMessage {
        try inquiry(id, "assistants", pushRoute)
    }

    public static func wantsPushRoute(_ request: ControlMessage) -> Bool {
        requested(request, "assistants", pushRoute)
    }

    /// Only a host with push registration and routed ping delivery enabled
    /// should decorate the existing section. On failure send the original.
    public static func addingPushRoute(to state: ControlMessage, for request: ControlMessage) throws -> ControlMessage {
        try add("assistants", pushRoute, pushRoute, .bool(true), state, request)
    }

    /// Only a positive reply to the outstanding inquiry on this same live
    /// link permits notification_route in push_register. Otherwise omit it,
    /// including on error. Clear support on disconnect or re-pairing.
    ///
    /// Generate 16 independent random bytes per assistant, encoded as
    /// lowercase hex, and keep on the phone which assistant they stand for.
    /// Never derive them from UI text, names, identifiers, credentials,
    /// filenames or chat. A route is only a tap hint, never authority.
    public static func supportsPushRoute(in state: ControlMessage, for request: ControlMessage) throws -> Bool {
        guard let value = try sectionField("assistants", pushRoute, pushRoute, state, request) else { return false }
        guard case .bool(let supported) = value else { throw ControlFailure.shape(pushRoute) }
        return supported
    }

    public static func directoryRequest(id: String) throws -> ControlMessage {
        try inquiry(id, "assistants", computer)
    }

    public static func pickerRequest(id: String) throws -> ControlMessage {
        try inquiry(id, "providers", picker)
    }

    private static func inquiry(_ id: String, _ section: String, _ cap: String) throws -> ControlMessage {
        try ControlMessage(.stateGet, [.text("id", id), .init("sections", .array([.string(section)])),
                                       .init("caps", .array([.string(cap)]))])
    }

    private static func requested(_ request: ControlMessage, _ section: String, _ cap: String) -> Bool {
        request.type == .stateGet && request.value("sections")?.arrayValue?.contains(.string(section)) == true
            && request.value("caps")?.arrayValue?.contains(.string(cap)) == true
    }

    public static func wantsDirectory(_ request: ControlMessage) -> Bool { requested(request, "assistants", computer) }
    public static func wantsPicker(_ request: ControlMessage) -> Bool { requested(request, "providers", picker) }

    private static func section(_ name: String, _ cap: String, _ state: ControlMessage, _ request: ControlMessage) throws -> LinkJSON? {
        guard requested(request, name, cap), state.type == .state, state.requestID == request.requestID,
              state.number("v") == 1, !state.carriesSecret else { throw ControlFailure.rule("state correlation") }
        let matches = state.value("sections")?.members?.filter { LinkText.same($0.name, name) } ?? []
        guard matches.count <= 1 else { throw ControlFailure.rule("duplicate section") }
        guard let value = matches.first?.value, value.member("omitted") == nil else { return nil }
        return value
    }

    private static func sectionField(_ name: String, _ cap: String, _ field: String,
                                     _ state: ControlMessage, _ request: ControlMessage) throws -> LinkJSON? {
        let value = try section(name, cap, state, request)
        let matches = value?.members?.filter { LinkText.same($0.name, field) } ?? []
        guard matches.count <= 1 else { throw ControlFailure.rule("duplicate extension") }
        return matches.first?.value
    }

    public static func directory(in state: ControlMessage, for request: ControlMessage, main: LinkPublicKey,
                                 minimumRevision: Int64 = 0) throws -> ComputerDirectory? {
        guard let json = try sectionField("assistants", computer, "computer", state, request) else { return nil }
        let directory = try ComputerDirectory(json: json)
        guard directory.computer == main, directory.revision >= minimumRevision else { throw ControlFailure.rule("directory binding") }
        return directory
    }

    public static func snapshot(in state: ControlMessage, for request: ControlMessage, assistant: LinkPublicKey,
                                computerKey: LinkPublicKey? = nil, target: AssistantIdentity? = nil) throws -> PickerSnapshot? {
        guard let json = try sectionField("providers", picker, "picker", state, request) else { return nil }
        let snapshot = try PickerSnapshot(json: json)
        guard snapshot.context.target.key == assistant, computerKey == nil || snapshot.context.computer == computerKey,
              target == nil || snapshot.context.target == target else { throw ControlFailure.rule("picker binding") }
        return snapshot
    }

    public static func hosts(in state: ControlMessage, for request: ControlMessage, assistant: LinkPublicKey) throws -> PickerHosts? {
        let query = try PickerHostQuery(request: request)
        guard let json = try sectionField("hosts", picker, "proposed", state, request) else { return nil }
        let listing = try PickerHosts(json: json)
        guard listing.query == query, query.context.target.key == assistant else { throw ControlFailure.rule("listing binding") }
        return listing
    }

    /// Append to a legacy response only after the handler is enabled.
    /// On size failure the caller sends the original unchanged.
    public static func adding(_ directory: ComputerDirectory, to state: ControlMessage, for request: ControlMessage) throws -> ControlMessage {
        try add("assistants", computer, "computer", directory.json, state, request)
    }

    public static func adding(_ snapshot: PickerSnapshot, to state: ControlMessage, for request: ControlMessage) throws -> ControlMessage {
        try add("providers", picker, "picker", snapshot.json, state, request)
    }

    public static func adding(_ listing: PickerHosts, to state: ControlMessage, for request: ControlMessage) throws -> ControlMessage {
        guard try PickerHostQuery(request: request) == listing.query else { throw ControlFailure.rule("listing binding") }
        return try add("hosts", picker, "proposed", listing.json, state, request)
    }

    private static func add(_ name: String, _ cap: String, _ field: String, _ json: LinkJSON,
                            _ state: ControlMessage, _ request: ControlMessage) throws -> ControlMessage {
        guard let original = try section(name, cap, state, request), var fields = original.members,
              original.member(field) == nil, var sections = state.value("sections")?.members,
              let index = sections.firstIndex(where: { LinkText.same($0.name, name) }),
              let id = state.requestID else { throw ControlFailure.rule("state section") }
        fields.append(.init(field, json))
        sections[index] = .init(name, .object(fields))
        let result = try ControlMessage(.state, [.text("id", id), .number("v", 1), .init("sections", .object(sections))])
        guard LinkJSON.string(result.encoded()).encoded().utf8.count <= 24_000 else { throw ControlFailure.tooLarge }
        return result
    }
}
