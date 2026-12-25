import BrigliaLink
import Foundation

/// Whether a request has written down that it began. Before that nothing has
/// happened, so it can be tried again, or refused for certain.
final class PhoneOperationStart: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var begun: Bool { lock.withLock { value } }
    func begins() { lock.withLock { value = true } }
}

/// One numbered submission. The owner is the instance which authenticated
/// it, even if the manager replaces its phone channel during a suspension.
/// A durable manager must separately check the roster, claim and commit
/// under current authority. Never use the transport id as the logical id.
struct PhoneOperationRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let service: PhoneLinkService
    let assistant: LinkPublicKey
    let context: PhoneRequestContext
    let item: ReceiptKey
    let association: LinkAssociation?
    let operation: AssistantOperation
    let start = PhoneOperationStart()

    var description: String { "PhoneOperationRequest" }
    var debugDescription: String { description }

    /// Only a proven public outcome belongs here. Throw on indeterminate
    /// commit, including loss of the answer from a writer.
    func receipt(_ result: AssistantOperationResult) -> PhoneOperationReceipt {
        PhoneOperationReceipt(owner: ObjectIdentifier(service), assistant: assistant, context: context, item: item,
                              result: heard(result))
    }

    /// The phone keeps "revoked" and asks for nothing more. A removed phone
    /// gets no answer at all, so the one that hears this is still paired:
    /// only the request ended, for example with an earlier connection, and
    /// nothing was changed.
    private func heard(_ result: AssistantOperationResult) -> AssistantOperationResult {
        guard result.code == .revoked, result.matches(operation) else { return result }
        return (try? AssistantOperationResult(for: operation, code: .busy)) ?? result
    }

    /// Refused before any work on the assistants. Throws when an earlier
    /// delivery of the same operation may have run: its outcome is not known
    /// here, so the phone keeps the request and asks again.
    func refusal(_ code: AssistantOperationResult.Code) throws -> PhoneOperationReceipt {
        guard AssistantLifecycle.Journal.standing(operation, caller: .phone(context), computer: assistant) == .absent
        else { throw AssistantLifecycle.Refusal(.unavailable) }
        return try receipt(AssistantOperationResult(for: operation, code: code))
    }

    func unavailable() throws -> PhoneOperationReceipt {
        try receipt(AssistantOperationResult(for: operation, code: .unavailable))
    }
}

/// The carrier cannot supply wire fields, a destination, or a grant. The
/// validity object distinguishes even two identical submissions with the
/// same public fields across service lifetimes.
struct PhoneOperationReceipt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let owner: ObjectIdentifier
    fileprivate let assistant: LinkPublicKey
    fileprivate let context: PhoneRequestContext
    fileprivate let item: ReceiptKey
    fileprivate let result: AssistantOperationResult
    var code: AssistantOperationResult.Code { result.code }

    var description: String { "PhoneOperationReceipt" }
    var debugDescription: String { description }

    func verified(for request: PhoneOperationRequest, message: ControlMessage) -> (reply: ControlMessage, outcome: ItemOutcome)? {
        guard owner == ObjectIdentifier(request.service), assistant == request.assistant, item == request.item,
              context.validity === request.context.validity, context == request.context, message.requestID == context.requestID,
              result.matches(request.operation),
              let reply = try? result.reply(to: message),
              let checked = try? AssistantOperationResult(reply: reply, for: message, assistant: request.assistant,
                                                         pairing: context.pairingGeneration),
              checked == result else { return nil }
        return (reply, .result(ok: checked.code.ok, code: checked.code.rawValue))
    }
}
