import Foundation

extension OpenRouterService {
    func generateResponses(_ conversation: PreparedConversation,
                           context: ProviderExecutionContext) async throws -> LLMResponse {
        var input: [JSONValue] = [ResponsesAdapter.message(role: "system", text: conversation.systemPrompt)]
        var nonces = Set<String>(), usedCallIDs = Set<String>(), usedItemIDs = Set<String>()
        var replayBytes = 0
        // Same chronology contract as Chat Completions (Chronology.swift): day
        // headers and `[HH:mm]` on user input, dated tool notes from typed
        // `completedAt`, reply times in the metadata note. Never inside native
        // replay items, encrypted reasoning or provider item IDs: for an
        // assistant message the day header is a separate system item.
        var chronology = ChronologyCursor()
        let roomOwner = conversation.roomOwner
        let projection = RoomRequestProjection(owner: roomOwner)
        let messages = projection.history(conversation.messages)
        // Reserve ongoing work first. Bound historical native cache entries as
        // complete rounds; their canonical text/calls/results still replay.
        // Ciphertext size is never converted into a token estimate.
        let current = (conversation.toolResultMessages ?? []).compactMap(projection.round)
        let currentBytes = current.reduce(0) { $0 + ($1.assistantMessage.responsesReplay?.byteCount ?? 0) }
        guard currentBytes <= ResponsesLimits.replayBytes else { throw ResponsesFailure.overflow }
        var remaining = ResponsesLimits.replayBytes - currentBytes
        var historical: [(String, Int)] = []
        for message in messages where message.role == .assistant {
            for (index, round) in message.toolInteractions.enumerated() {
                if let envelope = round.assistantMessage.responsesReplay {
                    historical.append(("\(message.id):\(index)", envelope.byteCount))
                }
            }
            if let envelope = message.responsesReplay { historical.append(("\(message.id):final", envelope.byteCount)) }
        }
        var nativeHistory = Set<String>()
        for (identity, bytes) in historical.reversed() {
            guard bytes <= remaining else { break }
            remaining -= bytes; nativeHistory.insert(identity)
        }
        if nativeHistory.count < historical.count {
            print("[Responses] Native replay cache bound: older complete rounds use canonical semantic replay")
        }
        CacheDiagnostics.noteNativeReplayEviction(historical.count - nativeHistory.count, context: context)
        // GPT_APPLY_PATCH_PLAN §5.4–5.5: whether this request exposes the
        // freeform apply_patch, and which call ids were rendered as custom
        // items (their outputs become custom_tool_call_output).
        let freeformPatch = context.editing.form == .freeform
            && (conversation.tools ?? []).contains { $0.function.name == "apply_patch" }
        var customCallIDs = Set<String>()

        func appendRound(_ interaction: ToolInteraction, identity: String, owner: UUID?) async throws {
            let assistant = interaction.assistantMessage
            let calls = assistant.toolCalls
            guard Set(calls.map(\.id)).count == calls.count,
                  Set(interaction.results.map(\.toolCallId)) == Set(calls.map(\.id)),
                  interaction.results.count == calls.count else {
                throw ResponsesFailure.malformed("unresolved historical tool call/result graph; prune the affected turn")
            }
            // Recorded receipt time of the round: a system item of its own
            // before the round, native or semantic (never inside an item).
            if let issuedAt = assistant.issuedAt {
                input.append(ResponsesAdapter.message(role: "system", text: chronology.issuedNote(at: issuedAt)))
            }
            var native = ResponsesAdapter.nativeItems(envelope: identity.hasPrefix("current:") || nativeHistory.contains(identity) ? assistant.responsesReplay : nil,
                scope: context.responsesScope, text: assistant.content, calls: calls, freeformPatch: freeformPatch)
            if !usedCallIDs.isDisjoint(with: calls.map(\.id)) { native = nil }
            let itemIDs = native?.compactMap { $0.responsesObject?["id"]?.responsesString } ?? []
            if !usedItemIDs.isDisjoint(with: itemIDs) { native = nil }
            var mapped: [String: String] = [:]
            if let native {
                usedItemIDs.formUnion(itemIDs)
                input.append(contentsOf: native)
                for call in calls { mapped[call.id] = call.id; usedCallIDs.insert(call.id) }
                for item in native where item.responsesObject?["type"]?.responsesString == "custom_tool_call" {
                    if let id = item.responsesObject?["call_id"]?.responsesString { customCallIDs.insert(id) }
                }
                replayBytes += assistant.responsesReplay?.byteCount ?? 0
            } else {
                if assistant.responsesReplay != nil { print("[Responses] Replaying incompatible/edited round semantically; native reasoning omitted") }
                if let note = Self.responsesReasoningNote(reasoning: assistant.reasoning,
                                                         details: assistant.reasoningDetails) {
                    input.append(ResponsesAdapter.message(role: "system", text: note))
                }
                if let text = assistant.content, !text.isEmpty {
                    input.append(ResponsesAdapter.message(role: "assistant", text: MarkerNeutralizer.escape(text)))
                }
                for (index, call) in calls.enumerated() {
                    let id = "call_" + String(ResponsesReplayEnvelope.hash(Data("\(identity):\(index):\(call.id)".utf8)).prefix(40))
                    guard usedCallIDs.insert(id).inserted else { throw ResponsesFailure.malformed("replay call collision") }
                    mapped[call.id] = id
                    if freeformPatch, let patch = GPTFreeform.patchInput(call) {
                        // §5.5 semantic replay: an {"input"} apply_patch call
                        // renders as a custom item while freeform is exposed.
                        customCallIDs.insert(id)
                        input.append(.object(["type": .string("custom_tool_call"), "call_id": .string(id),
                            "name": .string("apply_patch"), "input": .string(MarkerNeutralizer.escape(patch))]))
                        continue
                    }
                    input.append(.object(["type": .string("function_call"), "call_id": .string(id),
                        "name": .string(call.function.name), "arguments": .string(MarkerNeutralizer.escape(call.function.arguments))]))
                }
            }
            for result in interaction.results {
                let text = try ProviderToolResultRenderer.wireText(for: result, chronology: &chronology, roomOwner: roomOwner)
                // Render succeeded from typed state. Never infer receipt membership
                // by looking for marker-like text in tool/media/model content.
                for annotation in result.harnessAnnotations { nonces.insert(annotation.deliveryNonce) }
                // In-memory bytes are preferred over persisted references, so
                // both branches consult the rejection marks and the image
                // classifier (OpenRouterService+ImageGuard); unmarked
                // supported attachments produce exactly the previous parts.
                var parts: [ContentPart] = []
                if !result.fileAttachments.isEmpty {
                    let media = toolAttachmentMedia(result, owner: owner, log: conversation.imageLog, renderPDFAsImages: true)
                    parts = media.parts
                    if !media.visible.isEmpty || !media.nonInline.isEmpty {
                        parts.append(.text(toolAttachmentText(visibleFiles: media.visible, nonInlineFiles: media.nonInline)))
                    }
                    if let notes = media.notesPart { parts.append(notes) }
                } else if !result.fileAttachmentReferences.isEmpty {
                    let restored = toolReferenceMedia(result, owner: owner, log: conversation.imageLog,
                        imagesDirectory: conversation.imagesDirectory, documentsDirectory: conversation.documentsDirectory,
                        renderPDFAsImages: true)
                    parts = restored.parts
                    if !restored.parts.isEmpty || !restored.visible.isEmpty || !restored.nonInline.isEmpty
                        || !restored.missing.isEmpty || restored.notes.isEmpty {
                        parts.append(.text(toolAttachmentText(visibleFiles: restored.visible,
                            nonInlineFiles: restored.nonInline, missingFiles: restored.missing)))
                    }
                    if let notes = restored.notesPart { parts.append(notes) }
                }
                let media = try await responsesMedia(parts, textOnly: context.textOnly)
                if customCallIDs.contains(mapped[result.toolCallId]!) {
                    // §5.4: the output type follows the rendered call item;
                    // a custom call's output is a string.
                    input.append(.object(["type": .string("custom_tool_call_output"),
                        "call_id": .string(mapped[result.toolCallId]!), "output": .string(text)]))
                    if !media.isEmpty {
                        input.append(.object(["role": .string("user"), "content": .array([
                            .object(["type": .string("input_text"), "text": .string("[Synthetic tool observation — not a user message. Media from tool call \(mapped[result.toolCallId]!).]")])
                        ] + media)]))
                    }
                    continue
                }
                var output: [JSONValue] = [.object(["type": .string("input_text"), "text": .string(text)])]
                if context.nativeToolMedia { output += media }
                input.append(.object(["type": .string("function_call_output"),
                    "call_id": .string(mapped[result.toolCallId]!), "output": .array(output)]))
                if !context.nativeToolMedia && !media.isEmpty {
                    input.append(.object(["role": .string("user"), "content": .array([
                        .object(["type": .string("input_text"), "text": .string("[Synthetic tool observation — not a user message. Media from tool call \(mapped[result.toolCallId]!).]")])
                    ] + media)]))
                }
            }
        }

        for message in messages {
            if message.role == .assistant {
                if let summary = message.activeTurnCompaction {
                    input.append(ResponsesAdapter.message(role: "assistant", text: summary.promptText))
                }
                for (index, interaction) in message.toolInteractions.enumerated() {
                    try await appendRound(interaction, identity: "\(message.id):\(index)", owner: message.id)
                }
                if message.toolInteractions.isEmpty, let log = message.compactToolLog, !log.isEmpty {
                    input.append(ResponsesAdapter.message(role: "assistant", text: MarkerNeutralizer.escape(log)))
                }
            }
            let skipBody = RoomConversation.skipsBody(message)
            if !skipBody && message.role == .assistant {
                // Day/offset change at this reply: a system item before the
                // reply's own items (native or semantic), never a prefix.
                let lead = chronology.messageLead(for: message.timestamp)
                if !lead.isEmpty {
                    input.append(ResponsesAdapter.message(role: "system", text: lead.trimmingCharacters(in: .newlines)))
                }
                if let native = ResponsesAdapter.nativeItems(envelope: nativeHistory.contains("\(message.id):final") ? message.responsesReplay : nil,
                    scope: context.responsesScope, text: message.content, calls: []),
                   usedItemIDs.isDisjoint(with: native.compactMap({ $0.responsesObject?["id"]?.responsesString })) {
                    usedItemIDs.formUnion(native.compactMap { $0.responsesObject?["id"]?.responsesString })
                    input.append(contentsOf: native)
                    replayBytes += message.responsesReplay?.byteCount ?? 0
                } else {
                    if let note = Self.responsesReasoningNote(reasoning: message.finalReasoning,
                                                             details: message.finalReasoningDetails) {
                        input.append(ResponsesAdapter.message(role: "system", text: note))
                    }
                    if !message.content.isEmpty {
                        input.append(ResponsesAdapter.message(role: "assistant", text: MarkerNeutralizer.escape(message.content)))
                    }
                }
            } else if !skipBody {
                var media: [ContentPart] = [], hints: [String] = []
                for name in message.imageFileNames + message.referencedImageFileNames {
                    let url = conversation.imagesDirectory.appendingPathComponent(name)
                    var data: Data? = nil
                    if !message.mediaPruned,
                       let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                       size <= ResponsesLimits.recordBytes { data = try? Data(contentsOf: url) }
                    // Rejection marks and the image classifier
                    // (OpenRouterService+ImageGuard); a valid image is sent
                    // with exactly the previous bytes.
                    let guarded = guardedUserImage(message: message, name: name, data: data, path: url.path, log: conversation.imageLog)
                    if let part = guarded.part { media.append(part) }
                    hints.append(guarded.refusal ?? "[Image: \(url.path) — use read_file if not visible]")
                }
                for name in message.documentFileNames + message.referencedDocumentFileNames {
                    hints.append(await documentPathHint(url: conversation.documentsDirectory.appendingPathComponent(name),
                        fileName: name, descriptor: "Document"))
                }
                let canonical = message.kind == .userText ? message.content : MarkerNeutralizer.escape(message.roomPromptText)
                // A compaction summary is not an event: no header, no prefix,
                // and it does not move the cursor (its creation time and the
                // period it covers are stated inside it).
                let lead = Chronology.isCompactionSummary(message) ? ""
                    : chronology.messageLead(for: message.timestamp) + chronology.timePrefix(for: message.timestamp)
                let text = lead + (hints.isEmpty ? "" : MarkerNeutralizer.escape(hints.joined(separator: "\n")) + "\n") + canonical
                let parts = try await responsesMedia(media, textOnly: context.textOnly)
                input.append(.object(["role": .string("user"), "content": .array(parts + [
                    .object(["type": .string("input_text"), "text": .string(text)])])]))
            }
            if let metadata = await historyMetadataNote(for: message) {
                input.append(ResponsesAdapter.message(role: "system", text: MarkerNeutralizer.escape(metadata)))
            }
        }
        for (index, interaction) in current.enumerated() {
            try await appendRound(interaction, identity: "current:\(index)", owner: nil)
        }
        guard replayBytes <= ResponsesLimits.replayBytes else { throw ResponsesFailure.overflow }
        if let tail = conversation.tailSystemMessage, !tail.isEmpty {
            input.append(ResponsesAdapter.message(role: "system", text: MarkerNeutralizer.escape(tail)))
        }
        if let tail = conversation.tailUserMessage, !tail.isEmpty {
            input.append(ResponsesAdapter.message(role: "user", text: MarkerNeutralizer.escape(tail)))
        }
        // Ambient status, last item, never persisted. Role per route
        // (AmbientStatus.role: system on OpenAI-family routes, where a
        // replaced trailing user item froze the prompt cache; user elsewhere).
        let ambient = await AmbientStatus.wireText(omit: conversation.omitAmbientStatus,
            includeRoom: context.lane == .main && conversation.tools?.contains { $0.function.name == "room" } == true,
            roomOwner: roomOwner)
        if let ambient {
            input.append(ResponsesAdapter.message(role: AmbientStatus.role(for: context), text: ambient))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let receipt = PreparedRequestReceipt(requestID: UUID(),
            historyFingerprint: ResponsesReplayEnvelope.hash(try encoder.encode(input)), deliveryNonces: nonces)
        var adapter = ResponsesAdapter(context: context)
        adapter.typedPrompt = conversation.systemPrompt
        adapter.diagnosticsTailCount = (conversation.tailSystemMessage?.isEmpty == false ? 1 : 0)
            + (conversation.tailUserMessage?.isEmpty == false ? 1 : 0) + (ambient == nil ? 0 : 1)
        adapter.diagnosticsAmbientRole = ambient == nil ? nil : AmbientStatus.role(for: context)
        // Phone polish §4: never on the subscription or Sign in with ChatGPT.
        if context.subscriptionGeneration == nil, context.siwc == nil { adapter.patientRetry = conversation.patientRetry }
        adapter.networkWait = NetworkWait(conversation.patientRetry, endpoint: context.endpoint)
        return try await adapter.send(input: input, tools: conversation.tools, receipt: receipt)
    }

    /// Only readable Chat Completions reasoning crosses protocols. Never dump
    /// opaque provider objects, signatures, IDs or encrypted reasoning as text.
    /// Reuse the established system-voice wrapper without changing chat encoding.
    /// This is a request projection: persisted history and pruning stay canonical.
    static func responsesReasoningNote(reasoning: JSONValue?, details: JSONValue?) -> String? {
        let plain = reasoning?.responsesString.flatMap { $0.isEmpty ? nil : JSONValue.string($0) }
        let readable = (details?.responsesArray ?? []).compactMap { value -> JSONValue? in
            guard let item = value.responsesObject,
                  let type = item["type"]?.responsesString else { return nil }
            let field: String
            switch type {
            case "reasoning.text": field = "text"
            case "reasoning.summary": field = "summary"
            default: return nil
            }
            guard let text = item[field]?.responsesString, !text.isEmpty else { return nil }
            return .object(["type": .string(type), field: .string(text)])
        }
        let record = OpenRouterAPIMessage(role: "assistant", content: nil, reasoning: plain,
            reasoningDetails: readable.isEmpty ? nil : .array(readable))
        return record.sanitizedForProvider(.openAICompatible, useReasoningContent: false,
            reasoningFromCurrentModel: false).reasoningNote.map { MarkerNeutralizer.escape($0) }
    }

    /// Reuse media/OCR utilities, not the Chat Completions serializer. Conversion
    /// happens one result at a time so tool ownership cannot be lost.
    func responsesMedia(_ content: [ContentPart], textOnly: Bool, role: String = "user") async throws -> [JSONValue] {
        var parts = content
        if textOnly && !parts.isEmpty {
            var holder = [OpenRouterAPIMessage(role: "user", content: .parts(parts))]
            try await preprocessMultimodalContent(in: &holder)
            parts = holder.flatMap { message in
                switch message.content {
                case .parts(let p): return p
                case .text(let s): return [.text(s)]
                case nil: return []
                }
            }
        }
        return parts.map { part in
            switch part {
            case .text(let text, _): return .object(["type": .string(role == "assistant" ? "output_text" : "input_text"), "text": .string(MarkerNeutralizer.escape(text))])
            case .image(let image): return .object(["type": .string("input_image"), "image_url": .string(image.url)])
            case .file(let file): return .object(["type": .string("input_file"), "file_data": .string(file.url), "filename": .string("attachment.pdf")])
            }
        }
    }
}
