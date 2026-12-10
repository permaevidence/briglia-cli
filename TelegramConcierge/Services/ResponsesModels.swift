import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Protocol is selected explicitly. Missing profile fields retain the legacy path.
enum ProviderWireProtocol: String, Codable { case chatCompletions, responses }

enum ResponsesFailure: Error, LocalizedError {
    case malformed(String), unsupported(String), incomplete(Incomplete), failed(String)
    case overflow, disconnected, http(Int, TimeInterval?)

    /// An incomplete round: the provider's reason and, apart from it, the
    /// start of the partial answer (escaped, cut at 2,000 characters; empty
    /// when there was none). Its text is the reason, then the partial answer.
    struct Incomplete: Equatable, CustomStringConvertible {
        var reason: String
        var partial = ""
        var description: String {
            partial.isEmpty ? reason : reason + " — partial, uncompleted answer: " + partial
        }
    }

    var errorDescription: String? {
        switch self {
        case .malformed(let reason): return "Invalid Responses payload: \(reason)"
        case .unsupported(let type): return "Unsupported Responses output: \(type)"
        case .incomplete(let reason): return "Responses request incomplete: \(reason). No tool calls from this response were executed."
        case .failed(let reason): return "Responses request failed: \(reason). No tool calls from this response were executed."
        case .overflow: return "Responses payload exceeded the local size limit. Prune context or reduce the request."
        case .disconnected: return "Responses stream ended without a successful terminal response."
        case .http(let status, _): return "Responses HTTP \(status)"
        }
    }
}

/// These are transport/storage bounds, never an estimate of reasoning tokens.
enum ResponsesLimits {
    static let recordBytes = 8 * 1024 * 1024
    static let roundBytes = 64 * 1024 * 1024
    static var replayBytes: Int { replayBytesOverrideForTesting ?? 64 * 1024 * 1024 }
    /// Selftest seam (cache prefix checks): a small native-replay bound so
    /// eviction at the bound can be exercised. nil = 64 MiB.
    nonisolated(unsafe) static var replayBytesOverrideForTesting: Int?
    static let argumentBytes = 1024 * 1024
    static let items = 4096
}

struct ResponsesScope: Codable, Equatable {
    let endpoint: String
    let profile: String
    let model: String
    /// One-way fingerprint, never the credential itself. Key replacement invalidates replay.
    let credentialFingerprint: String
}

/// A receipt is transient and can only be produced from typed render bookkeeping.
struct PreparedRequestReceipt {
    let requestID: UUID
    let historyFingerprint: String
    let deliveryNonces: Set<String>
}

/// Only native IDs, ciphertext and canonical positions are persisted. Text,
/// arguments and tool results remain in their existing canonical structures.
struct ResponsesReplayEntry: Codable {
    let type: String
    let id: String?
    let callIndex: Int?
    let encryptedContent: String?
    let summary: [String]?
    let textParts: [Int]?
    let refusalParts: [Bool]?
}

struct ResponsesReplayEnvelope: Codable {
    let version: Int
    let responseID: String
    let scope: ResponsesScope
    let fingerprint: String
    let entries: [ResponsesReplayEntry]

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(text: String?, calls: [ToolCall]) -> String {
        struct Canonical: Encodable { let text: String?; let calls: [ToolCall] }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        // Both fields contain only strings/arrays; encoding cannot fail.
        return hash((try? encoder.encode(Canonical(text: text, calls: calls))) ?? Data())
    }

    var byteCount: Int { (try? JSONEncoder().encode(self).count) ?? ResponsesLimits.replayBytes + 1 }

    func matches(scope: ResponsesScope, text: String?, calls: [ToolCall]) -> Bool {
        version == 1 && self.scope == scope && byteCount <= ResponsesLimits.replayBytes
            && fingerprint == Self.fingerprint(text: text, calls: calls)
    }
}

struct ResponsesRoundMetadata {
    let envelope: ResponsesReplayEnvelope
    let receipt: PreparedRequestReceipt
    let cachedInputTokens: Int?
    let reasoningTokens: Int?
    let refused: Bool
}

struct ResponsesRound {
    let text: String?
    let calls: [ToolCall]
    let metadata: ResponsesRoundMetadata
    let inputTokens: Int?
    let outputTokens: Int?
}

extension JSONValue {
    var responsesString: String? { if case .string(let v) = self { return v }; return nil }
    var responsesObject: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
    var responsesArray: [JSONValue]? { if case .array(let v) = self { return v }; return nil }
    var responsesInt: Int? { if case .int(let v) = self, v >= 0 { return v }; return nil }
}

/// Shared by JSON and SSE. Only a complete, validated terminal snapshot becomes
/// executable work; deltas and item-done events never escape as calls.
enum ResponsesRoundDecoder {
    /// A completed round with neither text nor calls (an empty reply).
    static let noVisibleAnswer = "no visible answer or calls"
    static func decode(_ data: Data, scope: ResponsesScope, receipt: PreparedRequestReceipt,
                       allowedTools: Set<String>, requiredNamespace: String? = nil,
                       blockedForeignNames: Set<String> = [], freeformTools: Set<String> = []) throws -> ResponsesRound {
        guard data.count <= ResponsesLimits.roundBytes else { throw ResponsesFailure.overflow }
        let root = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let object = root.responsesObject,
              let responseID = object["id"]?.responsesString, !responseID.isEmpty,
              let status = object["status"]?.responsesString else {
            throw ResponsesFailure.malformed("missing response identity/status")
        }
        if status == "incomplete" {
            let reason = object["incomplete_details"]?.responsesObject?["reason"]?.responsesString ?? "unknown reason"
            // Typed steps: the single chained expression timed out the type
            // checker on the macOS 15 CI image of 2026-11-23. Same result.
            let outputItems: [JSONValue] = object["output"]?.responsesArray ?? []
            let assistantMessages: [[String: JSONValue]] = outputItems
                .compactMap { (item: JSONValue) -> [String: JSONValue]? in item.responsesObject }
                .filter { (item: [String: JSONValue]) -> Bool in
                    let type: String? = item["type"]?.responsesString
                    let role: String? = item["role"]?.responsesString
                    return type == "message" && role == "assistant"
                }
            let contentParts: [JSONValue] = assistantMessages
                .flatMap { (message: [String: JSONValue]) -> [JSONValue] in message["content"]?.responsesArray ?? [] }
            let textParts: [String] = contentParts
                .compactMap { (part: JSONValue) -> [String: JSONValue]? in part.responsesObject }
                .filter { (part: [String: JSONValue]) -> Bool in part["type"]?.responsesString == "output_text" }
                .compactMap { (part: [String: JSONValue]) -> String? in part["text"]?.responsesString }
            let partial: String = textParts.joined()
            throw ResponsesFailure.incomplete(.init(reason: reason,
                partial: partial.isEmpty ? "" : MarkerNeutralizer.escape(String(partial.prefix(2000)))))
        }
        if status == "failed" {
            throw ResponsesFailure.failed(object["error"]?.responsesObject?["code"]?.responsesString ?? "provider failure")
        }
        guard status == "completed", object["error"] == nil || isNull(object["error"]),
              let output = object["output"]?.responsesArray else {
            throw ResponsesFailure.malformed("response is not a completed round")
        }
        guard output.count <= ResponsesLimits.items else { throw ResponsesFailure.overflow }
        var text = "", calls: [ToolCall] = [], entries: [ResponsesReplayEntry] = []
        var itemIDs = Set<String>(), callIDs = Set<String>(), refused = false
        for value in output {
            guard let item = value.responsesObject, let type = item["type"]?.responsesString else {
                throw ResponsesFailure.malformed("output item has no type")
            }
            let id = item["id"]?.responsesString
            if let id { guard !id.isEmpty, itemIDs.insert(id).inserted else { throw ResponsesFailure.malformed("duplicate item identity") } }
            let itemStatus = item["status"]?.responsesString
            guard itemStatus == nil || itemStatus == "completed" else { throw ResponsesFailure.malformed("unfinished output item") }
            switch type {
            case "reasoning":
                guard let id, let summary = item["summary"]?.responsesArray else { throw ResponsesFailure.malformed("reasoning metadata") }
                let summaries = try summary.map { value -> String in
                    guard let part = value.responsesObject, part["type"]?.responsesString == "summary_text",
                          let text = part["text"]?.responsesString else { throw ResponsesFailure.malformed("reasoning summary") }
                    return text
                }
                entries.append(.init(type: type, id: id, callIndex: nil,
                    encryptedContent: item["encrypted_content"]?.responsesString, summary: summaries,
                    textParts: nil, refusalParts: nil))
            case "message":
                guard item["role"]?.responsesString == "assistant", let parts = item["content"]?.responsesArray else {
                    throw ResponsesFailure.malformed("assistant message")
                }
                var lengths: [Int] = [], refusals: [Bool] = []
                for value in parts {
                    guard let part = value.responsesObject, let kind = part["type"]?.responsesString,
                          kind == "output_text" || kind == "refusal",
                          let content = part[kind == "refusal" ? "refusal" : "text"]?.responsesString else {
                        throw ResponsesFailure.unsupported("assistant content")
                    }
                    text += content; lengths.append(content.utf8.count); refusals.append(kind == "refusal")
                    refused = refused || kind == "refusal"
                }
                entries.append(.init(type: type, id: id, callIndex: nil, encryptedContent: nil,
                    summary: nil, textParts: lengths, refusalParts: refusals))
            case "function_call":
                guard let callID = item["call_id"]?.responsesString, !callID.isEmpty,
                      callIDs.insert(callID).inserted,
                      let name = item["name"]?.responsesString,
                      allowedTools.contains(name) || blockedForeignNames.contains(name),
                      let arguments = item["arguments"]?.responsesString else {
                    throw ResponsesFailure.malformed("duplicate/missing call identity or unexposed tool")
                }
                // SIWC (§4.2): namespace and function name together; a missing
                // or foreign namespace is refused while only namespaced tools
                // are advertised. nil = every other route, unchanged.
                if let requiredNamespace, item["namespace"]?.responsesString != requiredNamespace {
                    throw ResponsesFailure.malformed("tool call outside the advertised namespace")
                }
                guard arguments.utf8.count <= ResponsesLimits.argumentBytes else { throw ResponsesFailure.overflow }
                guard (try? JSONDecoder().decode(JSONValue.self, from: Data(arguments.utf8)))?.responsesObject != nil else {
                    throw ResponsesFailure.malformed("tool arguments must be a complete JSON object")
                }
                entries.append(.init(type: type, id: id, callIndex: calls.count, encryptedContent: nil,
                    summary: nil, textParts: nil, refusalParts: nil))
                calls.append(ToolCall(id: callID, type: "function", function: .init(name: name, arguments: arguments)))
            case "custom_tool_call":
                // GPT_APPLY_PATCH_PLAN §5.3: only the exposed freeform
                // apply_patch; stored function-shaped as canonical
                // {"input": …}, replay entry type custom_tool_call. SIWC
                // (stage 3): the call must carry the advertised namespace,
                // exactly like a function call.
                guard requiredNamespace == nil || item["namespace"]?.responsesString == requiredNamespace,
                      let callID = item["call_id"]?.responsesString, !callID.isEmpty,
                      callIDs.insert(callID).inserted,
                      let name = item["name"]?.responsesString, allowedTools.contains(name), freeformTools.contains(name),
                      let input = item["input"]?.responsesString else {
                    throw ResponsesFailure.malformed("custom tool call: unexposed tool, duplicate identity or missing input")
                }
                guard input.utf8.count <= ResponsesLimits.argumentBytes,
                      let arguments = GPTFreeform.canonicalArguments(input),
                      arguments.utf8.count <= ResponsesLimits.argumentBytes else { throw ResponsesFailure.overflow }
                entries.append(.init(type: type, id: id, callIndex: calls.count, encryptedContent: nil,
                    summary: nil, textParts: nil, refusalParts: nil))
                calls.append(ToolCall(id: callID, type: "function", function: .init(name: name, arguments: arguments)))
            default: throw ResponsesFailure.unsupported(type)
            }
        }
        guard !text.isEmpty || !calls.isEmpty else { throw ResponsesFailure.malformed(noVisibleAnswer) }
        guard !refused || calls.isEmpty else { throw ResponsesFailure.malformed("refusal mixed with executable calls") }
        let visible: String? = text.isEmpty ? nil : text
        let envelope = ResponsesReplayEnvelope(version: 1, responseID: responseID, scope: scope,
            fingerprint: ResponsesReplayEnvelope.fingerprint(text: visible, calls: calls), entries: entries)
        guard envelope.byteCount <= ResponsesLimits.replayBytes else { throw ResponsesFailure.overflow }
        let usage = object["usage"]?.responsesObject
        return ResponsesRound(text: visible, calls: calls,
            metadata: .init(envelope: envelope, receipt: receipt,
                cachedInputTokens: usage?["input_tokens_details"]?.responsesObject?["cached_tokens"]?.responsesInt,
                reasoningTokens: usage?["output_tokens_details"]?.responsesObject?["reasoning_tokens"]?.responsesInt,
                refused: refused),
            inputTokens: usage?["input_tokens"]?.responsesInt,
            outputTokens: usage?["output_tokens"]?.responsesInt)
    }

    private static func isNull(_ value: JSONValue?) -> Bool { if case .null? = value { return true }; return false }
}
