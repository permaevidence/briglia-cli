import BrigliaLink
import Foundation

/// Wire projection only. The registered callback supplies the owner,
/// the current basis and the only lookup. No provider or directory inquiry
/// can be promoted to this request.
struct PhonePickerHosts {
    let query: PickerHostQuery
    let request: ControlMessage
    private let access: PickerService.Access

    static func exact(_ message: ControlMessage) -> PickerHostQuery? {
        guard message.has("host_query"), !message.carriesSecret, let id = message.requestID,
              let query = try? PickerHostQuery(request: message),
              (try? query.request(id: id)) == message,
              PickerService.validPath(query.model),
              !CredentialCatalog.unsafeModelInput(query.model, store: [:]) else { return nil }
        return query
    }

    init?(_ message: ControlMessage, context: PhoneRequestContext, assistant: LinkPublicKey,
          access: PickerService.Access) {
        guard let query = Self.exact(message), let id = message.requestID, LinkText.same(id, context.requestID),
              let caller = access.phoneContext, caller == context, caller.validity === context.validity,
              LinkText.same(id, caller.requestID), context.device != assistant,
              context.pairingGeneration > 0, context.wipeGeneration >= 0, context.validity.isValid,
              context.device != access.scope.computer, access.scope.target.key == assistant,
              access.scope.target.isMain == (access.scope.computer == assistant),
              query.context.computer == access.scope.computer, query.context.target == access.scope.target,
              (try? access.stillValid()) != nil else { return nil }
        self.query = query
        request = message
        self.access = access
    }

    /// Both halves must refer to the same current selection. A bounded
    /// provider failure is useful to the phone. A lost read is not.
    @MainActor func reply(to original: ControlMessage, lifetime: PhoneRequestValidity,
                          current: @MainActor () throws -> PickerBasis,
                          lookup: @MainActor (PickerHostQuery) async throws -> PickerHosts?) async -> ControlMessage {
        guard original.type == .state, original.number("v") == PhoneStateSnapshot.version,
              !original.carriesSecret, let id = original.requestID, let requested = request.requestID,
              LinkText.same(id, requested), let sections = original.value("sections")?.members,
              sections.count == 1, sections[0].name == "hosts",
              let legacy = sections[0].value.members, case .bool(_)? = sections[0].value.member("applies"),
              Set(legacy.map(\.name)).count == legacy.count,
              legacy.allSatisfy({ ["applies", "model", "state", "hosts", "choices", "preset_host", "basis"].contains($0.name) })
        else { return original }
        @MainActor func check() throws {
            try lifetime.check()
            try Task.checkCancellation()
            try access.stillValid()
            guard try current() == query.context else { throw PhoneRequestValidity.Revoked() }
            try access.stillValid()
            try lifetime.check()
            try Task.checkCancellation()
        }
        do {
            try check()
            guard let listing = try await lookup(query), listing.query == query,
                  listing.failure != .stale, listing.failure != .invalid,
                  PickerService.safe(listing.json.encoded(), store: [:]) else { return original }
            let result = try AssistantDiscovery.adding(listing, to: original, for: request)
            guard let hosts = result.value("sections")?.member("hosts"),
                  hosts.encoded().utf8.count <= PhoneStateSnapshot.maximumBytes else { return original }
            try check()
            return result
        } catch { return original }
    }
}
