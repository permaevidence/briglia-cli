#if os(macOS) && SWIFT_PACKAGE
import BrigliaLink
import Foundation

/// Data only. The caller must independently verify a live, owned extra and
/// supply its current scope and settings. Request fields confer no authority.
struct LocalExtraPicker: Sendable {
    let scope: PickerService.Scope

    init(scope: PickerService.Scope) throws {
        guard scope.target.key == nil, AssistantProfile.isUsableExtraName(scope.target.id),
              MachineDirectory.validGeneration(scope.target.generation) else { throw HostPickerRequest.Failure.denied }
        self.scope = scope
    }

    // LinkJSON rejects duplicate names and malformed UTF-8. Each verb
    // consumes every required field, so the exact count closes the object.
    private func request(_ input: Data, limit: Int, fields: Int) throws -> LinkJSON {
        guard input.count <= limit, input.allSatisfy({ $0 > 0x20 }),
              let json = try? LinkJSON.parse(bytes: Array(input), maximumBytes: limit),
              json.members?.count == fields, json.member("v")?.integerValue == 2,
              let computer = json.member("computer")?.stringValue,
              let row = json.member("target"), row.member("key") == nil,
              let target = try? AssistantIdentity(json: row) else { throw HostPickerRequest.Failure.invalid }
        guard LinkText.same(computer, scope.computer.hex), target == scope.target
        else { throw HostPickerRequest.Failure.denied }
        return json
    }

    func read(_ input: Data) throws {
        _ = try request(input, limit: HostPickerRequest.maximumBytes, fields: 3)
    }

    func list(_ input: Data, store: PickerService.Store) throws -> PickerHostQuery {
        let json = try request(input, limit: HostPickerListing.maximumBytes, fields: 5)
        guard let basis = json.member("basis")?.stringValue, let model = json.member("model")?.stringValue
        else { throw HostPickerRequest.Failure.invalid }
        let context = try PickerBasis(localExtraComputer: scope.computer, target: scope.target, basis: basis)
        let query = try PickerHostQuery(context: context, model: model)
        try checkEcho(query.json, model: model, tokens: [], store: store)
        return query
    }

    func choose(_ input: Data, store: PickerService.Store) throws -> AssistantOperation {
        let operation = try decode(input)
        _ = try checkedSelection(operation, store: store)
        return operation
    }

    // Structural decoding only. The settings journal has no login or
    // account context. Its owner checks scope and echo safety again.
    func decode(_ input: Data) throws -> AssistantOperation {
        let json = try request(input, limit: HostPickerChoice.maximumBytes, fields: 6)
        guard json.member("action") == .string("pick"), let id = json.member("op_id")?.stringValue,
              let choice = json.member("choice") else { throw HostPickerRequest.Failure.invalid }
        return try AssistantOperation(localExtraComputer: scope.computer, target: scope.target,
            operationID: id, choice: .init(json: choice))
    }

    func reply(to operation: AssistantOperation, code: AssistantOperationResult.Code,
               store: PickerService.Store) throws -> AssistantOperationResult {
        _ = try checkedSelection(operation, store: store)
        let result = try AssistantOperationResult(localExtraComputer: scope.computer, target: scope.target,
                                                  for: operation, code: code)
        let text = result.json.encoded()
        guard text.utf8.count <= HostPickerChoice.maximumBytes, PickerService.safe(text, store: store)
        else { throw HostPickerRequest.Failure.unavailable }
        return result
    }

    // Check decoded tokens before returning even a refusal or pending change.
    func checkedSelection(_ operation: AssistantOperation, store: PickerService.Store) throws -> PickerSelection {
        guard operation.computer == scope.computer, operation.target == scope.target,
              case .pick(let choice) = operation.action else { throw HostPickerRequest.Failure.denied }
        let selection = choice.selection
        var tokens = [operation.operationID, selection.provider, selection.effort.rawValue]
        if selection.provider.hasPrefix("server:") { tokens.append(String(selection.provider.dropFirst(7))) }
        if let host = selection.host { tokens.append(host.value) }
        try checkEcho(operation.json, model: selection.model, tokens: tokens, store: store)
        return selection
    }

    private func checkEcho(_ json: LinkJSON, model: String, tokens: [String], store: PickerService.Store) throws {
        _ = try ProviderAccounts.servers(store)
        let values = tokens + [scope.target.id, scope.target.generation]
        guard !values.contains(where: { CredentialCatalog.looksLikeCredential($0, store: store) }),
              !CredentialCatalog.unsafeModelInput(model, store: store),
              PickerService.safe(model, store: store), PickerService.safe(json.encoded(), store: store)
        else { throw HostPickerRequest.Failure.unavailable }
    }
}
#endif
