import Foundation

/// Classifies how a message entered the conversation.
/// Used by the Watermark pruner to decide whether a stored user message can be
/// replaced by a compact metadata stub when context pressure demands compression.
///
/// `.userText` is sacred — it represents content the human actually typed and must
/// NEVER be compressed or rewritten.
enum MessageKind: String, Codable {
    case userText         // User actually typed this (default; NEVER compressed)
    case emailArrived     // Email monitor injected
    case subagentComplete // Background subagent finished
    case bashComplete     // Background bash finished (NOT compressed — too small)
    case reminderFired    // Scheduled reminder fired
}

/// Per-turn breadcrumb for subagent session lifecycle events.
/// Stored on `Message.subagentSessionEvents`, rendered inline in
/// the Telegram UI and preserved in FractalMind summaries.
struct SubagentSessionEvent: Codable, Equatable {
    enum Kind: String, Codable {
        case opened     // New session created
        case continued  // Existing session resumed
    }
    let kind: Kind
    let sessionId: String
    let subagentType: String
    let description: String
}

struct Message: Identifiable, Codable, Equatable {
    let id: UUID
    let role: Role
    var content: String
    let timestamp: Date
    
    // Multiple attachments support (primary storage)
    let imageFileNames: [String]
    let documentFileNames: [String]
    let imageFileSizes: [Int]
    let documentFileSizes: [Int]
    
    // Referenced attachments from replied-to messages (also multiple)
    let referencedImageFileNames: [String]
    let referencedDocumentFileNames: [String]
    let referencedDocumentFileSizes: [Int]
    
    // Files downloaded via tools (email attachments, URL downloads, etc.)
    var downloadedDocumentFileNames: [String]

    // Files the agent modified during this turn (write_file / edit_file / apply_patch on pre-existing files)
    var editedFilePaths: [String]

    // Files the agent newly created during this turn (write_file / apply_patch / image gen etc.)
    var generatedFilePaths: [String]

    // Project workspaces accessed during the turn
    var accessedProjectIds: [String]

    // Subagent session events that occurred during this turn
    var subagentSessionEvents: [SubagentSessionEvent]

    // Tool interactions from the agentic loop (persisted for prompt cache continuity)
    var toolInteractions: [ToolInteraction]

    // Compact tool log — generated at turn end, used as fallback when toolInteractions are pruned
    var compactToolLog: String?

    // Reasoning the model emitted alongside its final visible response (the
    // no-tool-call round). Replayed on the final assistant history message so
    // the agent stays coherent with what it thought across turns. Internal
    // state — never rendered in the visible chat, never archived, and pruned
    // by the Watermark together with tool interactions.
    var finalReasoning: JSONValue?
    var finalReasoningDetails: JSONValue?
    /// Provenance of finalReasoning/-Details: "<model>#<gateway>" since
    /// 2026-08-16 (multi-provider profiles — the same model id can be served
    /// by different gateways whose reasoning fields/signatures don't
    /// interchange), bare model id before that. A later model switch OR
    /// /provider hop downgrades that reasoning to plain text at replay
    /// instead of feeding it to a different backend in a provider-native
    /// field; legacy bare values mismatch the qualified form → one-time
    /// downgrade. nil on messages stored before this field existed
    /// (replayed natively, as before).
    var finalReasoningModel: String?
    var responsesReplay: ResponsesReplayEnvelope? = nil

    // LLM-generated summary of heavy context pruned after this turn (tool
    // calls/results/reasoning, media, or synthetic bodies). Rendered as
    // chronological system context, not as a user/assistant chat message.
    var pruneArchiveReferences: [PruneArchiveReference] = []
    var activeTurnCompaction: ActiveTurnCompaction? = nil
    var prunedContextSummary: String?
    /// Coverage of the live `prunedContextSummary`, recorded at prune time
    /// (summary retention Part B). Local bookkeeping; never rendered.
    var prunedContextSummaryCoverage: PruneSummaryCoverage? = nil
    /// Legacy one-line snapshot pointers written by 0.2.48–0.2.57's
    /// destructive demotion (or an older binary after a downgrade) that the
    /// one-time restore could not prove exact. 0.2.58 never appends here.
    var demotedPruneSummaries: [DemotedPruneSummary] = []
    /// The pointer (line + pinned snapshot holding the full text) that
    /// stands for the live `prunedContextSummary` when /keepsummaries
    /// composes this anchor as a one-line pointer. Prepared at the prune
    /// commit; usable only while its digest matches the live summary.
    /// Never rendered by itself; encoded only when set, decoded leniently.
    var prunedContextSummaryStub: PruneSummaryStub? = nil
    /// Images of this message (names from `imageFileNames` /
    /// `referencedImageFileNames`) excluded during image-rejection recovery
    /// (ImageRejectionMarks): every later request sends a note in their
    /// place. Additive, encoded only when non-empty (every other message
    /// encodes byte-identically), decoded leniently. The files stay on disk.
    var providerRejectedImageFileNames: [String] = []

    /// Snapshot links rendered through their generic text: a demoted line's
    /// own snapshot is shown once, inside that line, and a stub's snapshot
    /// (only ever present after a restore reused a legacy record) is shown
    /// only inside its pointer.
    var renderedPruneArchiveReferences: [PruneArchiveReference] {
        guard !demotedPruneSummaries.isEmpty || prunedContextSummaryStub != nil else { return pruneArchiveReferences }
        var hidden = Set(demotedPruneSummaries.map(\.snapshot.id))
        if let stub = prunedContextSummaryStub { hidden.insert(stub.record.snapshot.id) }
        return pruneArchiveReferences.filter { !hidden.contains($0.id) }
    }
    /// The rendered metadata text of each demoted line.
    var demotedSummaryNotes: [String] { demotedPruneSummaries.map { PruneSummaryRetention.wrapper($0.line) } }

    // When true, inline multimodal data (images/PDFs) is skipped and replaced
    // by text hints with descriptions. Set by the Watermark pruner alongside
    // tool interaction pruning to free context under memory pressure.
    var mediaPruned: Bool

    // Measured total token cost of this message's tool interactions,
    // derived from API prompt_tokens deltas. Used by the pruner instead
    // of rough estimates. nil when no real data is available.
    var measuredToolTokens: Int?

    // Measured total token cost of this entire message (text + media + tools),
    // derived from API prompt_tokens deltas between turns. nil until the API
    // has processed a turn that includes this message.
    var measuredTokens: Int?

    // Origin classification for synthetic user messages — drives Watermark-time compression.
    // Default `.userText` means the user actually typed this and it must NEVER be compressed.
    var kind: MessageKind
    var roomDelivery: RoomDelivery? = nil
    // The trigger may leave history before its reply. This describes only
    // the final response, never the tools or metadata sharing this row.
    var silentRoomOutcome = false

    // Transport the message arrived on (user messages) — the turn's replies are
    // routed back to this address. nil for legacy messages and synthetic
    // triggers, which fall back to the last active channel.
    var originChannel: ChannelAddress?

    // Older clients and the original app socket also use the app channel.
    // Only submit promises safe transfer through the queue across restarts.
    enum Submission: String, Codable { case text, voice }
    var submission: Submission?
    // Other transports do not use submit's queue and routing rules.
    var voice: Bool?
    // Only the live socket broadcast reads this. Never encode or replay it.
    // nil holds an ambient reply until its destination is chosen.
    var notifyApp: Bool? = false

    struct SentFile: Codable, Equatable {
        let name: String
        let storedName: String
        let size: Int
        let mimeType: String
        let caption: String?
    }
    // Display copies never enter the arrays used for model attachments.
    var sentFiles: [SentFile]?
    var sentFilesOnly: Bool {
        sentFiles != nil && role == .assistant && content.isEmpty && !RoomConversation.hasWork(self)
    }

    enum Role: String, Codable {
        case user
        case assistant
    }
    
    // MARK: - Media helpers

    /// Whether this message still carries replayable final-response reasoning.
    var hasFinalReasoningPayload: Bool {
        finalReasoning != nil || finalReasoningDetails != nil || responsesReplay != nil
    }

    /// Whether this message carries inline media that hasn't been pruned yet.
    var hasUnprunedMedia: Bool {
        !mediaPruned && !(imageFileNames.isEmpty && documentFileNames.isEmpty
            && referencedImageFileNames.isEmpty && referencedDocumentFileNames.isEmpty)
    }

    /// Total number of media files across all attachment arrays.
    var mediaFileCount: Int {
        imageFileNames.count + documentFileNames.count
            + referencedImageFileNames.count + referencedDocumentFileNames.count
    }

    // MARK: - Token display

    /// Best available token count for this message: measured (from API) if available,
    /// otherwise a rough estimate (~4 chars/token + media + tool costs).
    var displayTokenCount: Int {
        RoomRequestProjection.currentMessage(self)?.projectedTokenCount ?? 0
    }

    private var projectedTokenCount: Int {
        if let measured = measuredTokens { return measured }
        var tokens = RoomConversation.skipsBody(self) ? 0 : max(roomPromptText.count / 4, 1)
        tokens += renderedPruneArchiveReferences.reduce(0) { $0 + $1.promptText.count / 4 }
        tokens += demotedSummaryNotes.reduce(0) { $0 + $1.count / 4 }
        if let prunedContextSummary, !prunedContextSummary.isEmpty {
            tokens += prunedContextSummary.count / 4
        }
        if let activeTurnCompaction { tokens += ActiveTurnBudget.text(activeTurnCompaction.promptText) }
        let mediaTokensPerFile = mediaPruned ? 50 : 1500
        tokens += mediaFileCount * mediaTokensPerFile
        if let measuredTools = measuredToolTokens {
            tokens += measuredTools
        } else {
            for interaction in toolInteractions {
                if let cost = interaction.measuredTokenCost {
                    tokens += cost
                } else {
                    tokens += (interaction.assistantMessage.content?.count ?? 0) / 4
                    for call in interaction.assistantMessage.toolCalls {
                        tokens += call.function.name.count / 4 + call.function.arguments.count / 4
                    }
                    for result in interaction.results {
                        tokens += result.content.count / 4
                        tokens += (result.roomDelivery?.wireText(topLevel: false).count ?? 0) / 4
                    }
                }
            }
            if let compactLog = compactToolLog, toolInteractions.isEmpty {
                tokens += compactLog.count / 4
            }
        }
        return tokens
    }

    /// Whether the token count is measured (from API) or estimated.
    var isTokenCountMeasured: Bool { RoomRequestProjection.currentMessage(self)?.measuredTokens != nil }

    // MARK: - Convenience accessors for single-attachment cases

    var imageFileName: String? { imageFileNames.first }
    var documentFileName: String? { documentFileNames.first }
    var imageFileSize: Int? { imageFileSizes.first }
    var documentFileSize: Int? { documentFileSizes.first }
    var referencedImageFileName: String? { referencedImageFileNames.first }
    var referencedDocumentFileName: String? { referencedDocumentFileNames.first }
    var referencedDocumentFileSize: Int? { referencedDocumentFileSizes.first }
    
    // MARK: - Initializers
    
    /// Full initializer with array support
    init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        timestamp: Date = Date(),
        imageFileNames: [String] = [],
        documentFileNames: [String] = [],
        imageFileSizes: [Int] = [],
        documentFileSizes: [Int] = [],
        referencedImageFileNames: [String] = [],
        referencedDocumentFileNames: [String] = [],
        referencedDocumentFileSizes: [Int] = [],
        downloadedDocumentFileNames: [String] = [],
        editedFilePaths: [String] = [],
        generatedFilePaths: [String] = [],
        accessedProjectIds: [String] = [],
        subagentSessionEvents: [SubagentSessionEvent] = [],
        toolInteractions: [ToolInteraction] = [],
        compactToolLog: String? = nil,
        finalReasoning: JSONValue? = nil,
        finalReasoningDetails: JSONValue? = nil,
        finalReasoningModel: String? = nil,
        prunedContextSummary: String? = nil,
        mediaPruned: Bool = false,
        measuredToolTokens: Int? = nil,
        measuredTokens: Int? = nil,
        kind: MessageKind = .userText,
        originChannel: ChannelAddress? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.timestamp = timestamp
        self.imageFileNames = imageFileNames
        self.documentFileNames = documentFileNames
        self.imageFileSizes = imageFileSizes
        self.documentFileSizes = documentFileSizes
        self.referencedImageFileNames = referencedImageFileNames
        self.referencedDocumentFileNames = referencedDocumentFileNames
        self.referencedDocumentFileSizes = referencedDocumentFileSizes
        self.downloadedDocumentFileNames = downloadedDocumentFileNames
        self.editedFilePaths = editedFilePaths
        self.generatedFilePaths = generatedFilePaths
        self.accessedProjectIds = accessedProjectIds
        self.subagentSessionEvents = subagentSessionEvents
        self.toolInteractions = toolInteractions
        self.compactToolLog = compactToolLog
        self.finalReasoning = finalReasoning
        self.finalReasoningDetails = finalReasoningDetails
        self.finalReasoningModel = finalReasoningModel
        self.prunedContextSummary = prunedContextSummary
        self.mediaPruned = mediaPruned
        self.measuredToolTokens = measuredToolTokens
        self.measuredTokens = measuredTokens
        self.kind = kind
        self.originChannel = originChannel
    }
    
    // MARK: - Codable (with backward compatibility)
    
    enum CodingKeys: String, CodingKey {
        case submission, voice, sentFiles
        case roomDelivery
        case silentRoomOutcome
        case responsesReplay, pruneArchiveReferences, activeTurnCompaction
        case id, role, content, timestamp
        // New array fields
        case imageFileNames, documentFileNames, imageFileSizes, documentFileSizes
        case referencedImageFileNames, referencedDocumentFileNames
        case referencedDocumentFileSizes
        case downloadedDocumentFileNames, editedFilePaths, generatedFilePaths, accessedProjectIds, subagentSessionEvents, toolInteractions, compactToolLog, finalReasoning, finalReasoningDetails, finalReasoningModel, prunedContextSummary, prunedContextSummaryCoverage, prunedContextSummaryStub, demotedPruneSummaries, providerRejectedImageFileNames, mediaPruned, measuredToolTokens, measuredTokens, kind, originChannel
        // Legacy single-value fields (for decoding old data)
        case imageFileName, documentFileName, imageFileSize, documentFileSize
        case referencedImageFileName, referencedDocumentFileName
        case referencedDocumentFileSize
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(Role.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        
        // Try new array format first, fall back to legacy single-value format
        if let names = try? container.decode([String].self, forKey: .imageFileNames) {
            imageFileNames = names
        } else if let name = try? container.decodeIfPresent(String.self, forKey: .imageFileName) {
            imageFileNames = [name]
        } else {
            imageFileNames = []
        }
        
        if let names = try? container.decode([String].self, forKey: .documentFileNames) {
            documentFileNames = names
        } else if let name = try? container.decodeIfPresent(String.self, forKey: .documentFileName) {
            documentFileNames = [name]
        } else {
            documentFileNames = []
        }
        
        if let sizes = try? container.decode([Int].self, forKey: .imageFileSizes) {
            imageFileSizes = sizes
        } else if let size = try? container.decodeIfPresent(Int.self, forKey: .imageFileSize) {
            imageFileSizes = [size]
        } else {
            imageFileSizes = []
        }
        
        if let sizes = try? container.decode([Int].self, forKey: .documentFileSizes) {
            documentFileSizes = sizes
        } else if let size = try? container.decodeIfPresent(Int.self, forKey: .documentFileSize) {
            documentFileSizes = [size]
        } else {
            documentFileSizes = []
        }
        
        // Referenced attachments
        if let names = try? container.decode([String].self, forKey: .referencedImageFileNames) {
            referencedImageFileNames = names
        } else if let name = try? container.decodeIfPresent(String.self, forKey: .referencedImageFileName) {
            referencedImageFileNames = [name]
        } else {
            referencedImageFileNames = []
        }
        
        if let names = try? container.decode([String].self, forKey: .referencedDocumentFileNames) {
            referencedDocumentFileNames = names
        } else if let name = try? container.decodeIfPresent(String.self, forKey: .referencedDocumentFileName) {
            referencedDocumentFileNames = [name]
        } else {
            referencedDocumentFileNames = []
        }
        
        if let sizes = try? container.decode([Int].self, forKey: .referencedDocumentFileSizes) {
            referencedDocumentFileSizes = sizes
        } else if let size = try? container.decodeIfPresent(Int.self, forKey: .referencedDocumentFileSize) {
            referencedDocumentFileSizes = [size]
        } else {
            referencedDocumentFileSizes = []
        }
        
        // Downloaded files (new field, default to empty for old messages)
        downloadedDocumentFileNames = (try? container.decode([String].self, forKey: .downloadedDocumentFileNames)) ?? []

        // Edited/generated file paths (new fields, default to empty for old messages)
        editedFilePaths = (try? container.decode([String].self, forKey: .editedFilePaths)) ?? []
        generatedFilePaths = (try? container.decode([String].self, forKey: .generatedFilePaths)) ?? []

        // Accessed projects (new field, default to empty for old messages)
        accessedProjectIds = (try? container.decode([String].self, forKey: .accessedProjectIds)) ?? []

        // Subagent session events (new field, default to empty for old messages)
        subagentSessionEvents = (try? container.decode([SubagentSessionEvent].self, forKey: .subagentSessionEvents)) ?? []

        // Tool interactions (new field, default to empty for old messages)
        toolInteractions = (try? container.decode([ToolInteraction].self, forKey: .toolInteractions)) ?? []

        // Compact tool log (new field, default nil for old messages)
        compactToolLog = try? container.decodeIfPresent(String.self, forKey: .compactToolLog)

        // Final-response reasoning (new fields, default nil for old messages)
        responsesReplay = try? container.decodeIfPresent(ResponsesReplayEnvelope.self, forKey: .responsesReplay)
        finalReasoning = try? container.decodeIfPresent(JSONValue.self, forKey: .finalReasoning)
        finalReasoningDetails = try? container.decodeIfPresent(JSONValue.self, forKey: .finalReasoningDetails)
        finalReasoningModel = try? container.decodeIfPresent(String.self, forKey: .finalReasoningModel)

        // Pruned context summary (new field, default nil for old messages)
        pruneArchiveReferences = PruneArchiveReference.decodeLeniently(from: container, forKey: .pruneArchiveReferences)
        if container.contains(.activeTurnCompaction), (try? container.decodeNil(forKey: .activeTurnCompaction)) != true {
            do { activeTurnCompaction = try container.decode(ActiveTurnCompaction.self, forKey: .activeTurnCompaction) }
            catch {
                print("[Message] Dropped invalid optional active-turn summary")
                if let nested = try? container.nestedContainer(keyedBy: ActiveTurnCompaction.CodingKeys.self, forKey: .activeTurnCompaction),
                   let ref = try? nested.decode(PruneArchiveReference.self, forKey: .latestSnapshotReference),
                   !pruneArchiveReferences.contains(ref) { pruneArchiveReferences.append(ref) }
            }
        }
        prunedContextSummary = try? container.decodeIfPresent(String.self, forKey: .prunedContextSummary)
        prunedContextSummaryCoverage = (try? container.decodeIfPresent(PruneSummaryCoverage.self, forKey: .prunedContextSummaryCoverage)) ?? nil
        prunedContextSummaryStub = (try? container.decodeIfPresent(PruneSummaryStub.self, forKey: .prunedContextSummaryStub)) ?? nil
        demotedPruneSummaries = DemotedPruneSummary.decodeLeniently(from: container, forKey: .demotedPruneSummaries)
        providerRejectedImageFileNames = (try? container.decodeIfPresent([String].self, forKey: .providerRejectedImageFileNames)) ?? []

        // Media pruned flag (new field, default false for old messages)
        mediaPruned = (try? container.decodeIfPresent(Bool.self, forKey: .mediaPruned)) ?? false

        // Measured tool tokens (new field, default nil for old messages)
        measuredToolTokens = try? container.decodeIfPresent(Int.self, forKey: .measuredToolTokens)

        // Measured total tokens for this message (new field, default nil)
        measuredTokens = try? container.decodeIfPresent(Int.self, forKey: .measuredTokens)

        // Message kind (new field, default to `.userText` for old stored messages so
        // legacy data is never accidentally treated as compressible).
        kind = (try? container.decodeIfPresent(MessageKind.self, forKey: .kind)) ?? .userText

        // Origin channel (new field, nil for old stored messages → falls back
        // to the last active channel at send time).
        originChannel = try? container.decodeIfPresent(ChannelAddress.self, forKey: .originChannel)
        submission = try? container.decodeIfPresent(Submission.self, forKey: .submission)
        voice = try? container.decodeIfPresent(Bool.self, forKey: .voice)
        sentFiles = try? container.decodeIfPresent([SentFile].self, forKey: .sentFiles)
        if role == .assistant, content == BackgroundReply.marker || content.isEmpty {
            silentRoomOutcome = (try? container.decode(Bool.self, forKey: .silentRoomOutcome)) == true
        }
        if role == .user, container.contains(.roomDelivery),
           (try? container.decodeNil(forKey: .roomDelivery)) != true {
            // Even a broken room payload or an unknown kind must never fall
            // back to a human message. Keep peer text out of legacy content.
            if kind == .bashComplete, content == RoomDelivery.fallback, originChannel == nil,
               let batch = try? container.decode(RoomDelivery.self, forKey: .roomDelivery),
               batch.valid, batch.rows.first?.id == id {
                roomDelivery = batch
            }
            kind = .bashComplete
            content = RoomDelivery.fallback
            originChannel = nil
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        
        try container.encode(id, forKey: .id)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
        try container.encode(timestamp, forKey: .timestamp)
        
        // Always encode in new array format
        try container.encode(imageFileNames, forKey: .imageFileNames)
        try container.encode(documentFileNames, forKey: .documentFileNames)
        try container.encode(imageFileSizes, forKey: .imageFileSizes)
        try container.encode(documentFileSizes, forKey: .documentFileSizes)
        try container.encode(referencedImageFileNames, forKey: .referencedImageFileNames)
        try container.encode(referencedDocumentFileNames, forKey: .referencedDocumentFileNames)
        try container.encode(referencedDocumentFileSizes, forKey: .referencedDocumentFileSizes)
        try container.encode(downloadedDocumentFileNames, forKey: .downloadedDocumentFileNames)
        if !editedFilePaths.isEmpty {
            try container.encode(editedFilePaths, forKey: .editedFilePaths)
        }
        if !generatedFilePaths.isEmpty {
            try container.encode(generatedFilePaths, forKey: .generatedFilePaths)
        }
        try container.encode(accessedProjectIds, forKey: .accessedProjectIds)
        if !subagentSessionEvents.isEmpty {
            try container.encode(subagentSessionEvents, forKey: .subagentSessionEvents)
        }
        if !toolInteractions.isEmpty {
            try container.encode(toolInteractions, forKey: .toolInteractions)
        }
        try container.encodeIfPresent(compactToolLog, forKey: .compactToolLog)
        try container.encodeIfPresent(responsesReplay, forKey: .responsesReplay)
        try container.encodeIfPresent(finalReasoning, forKey: .finalReasoning)
        try container.encodeIfPresent(finalReasoningDetails, forKey: .finalReasoningDetails)
        try container.encodeIfPresent(finalReasoningModel, forKey: .finalReasoningModel)
        if !pruneArchiveReferences.isEmpty { try container.encode(pruneArchiveReferences, forKey: .pruneArchiveReferences) }
        try container.encodeIfPresent(activeTurnCompaction, forKey: .activeTurnCompaction)
        try container.encodeIfPresent(prunedContextSummary, forKey: .prunedContextSummary)
        try container.encodeIfPresent(prunedContextSummaryCoverage, forKey: .prunedContextSummaryCoverage)
        try container.encodeIfPresent(prunedContextSummaryStub, forKey: .prunedContextSummaryStub)
        if !demotedPruneSummaries.isEmpty { try container.encode(demotedPruneSummaries, forKey: .demotedPruneSummaries) }
        if !providerRejectedImageFileNames.isEmpty { try container.encode(providerRejectedImageFileNames, forKey: .providerRejectedImageFileNames) }
        // Only encode mediaPruned when true (non-default)
        if mediaPruned {
            try container.encode(mediaPruned, forKey: .mediaPruned)
        }
        try container.encodeIfPresent(measuredToolTokens, forKey: .measuredToolTokens)
        try container.encodeIfPresent(measuredTokens, forKey: .measuredTokens)
        // Only encode kind when non-default, mirroring the conditional-encode pattern above.
        if kind != .userText {
            try container.encode(kind, forKey: .kind)
        }
        try container.encodeIfPresent(originChannel, forKey: .originChannel)
        try container.encodeIfPresent(submission, forKey: .submission)
        try container.encodeIfPresent(voice, forKey: .voice)
        try container.encodeIfPresent(sentFiles, forKey: .sentFiles)
        try container.encodeIfPresent(roomDelivery, forKey: .roomDelivery)
        if silentRoomOutcome { try container.encode(true, forKey: .silentRoomOutcome) }
    }

    // Manual Equatable — excludes toolInteractions (ToolInteraction is not Equatable)
    static func == (lhs: Message, rhs: Message) -> Bool {
        lhs.id == rhs.id &&
        lhs.role == rhs.role &&
        lhs.content == rhs.content &&
        lhs.timestamp == rhs.timestamp &&
        lhs.submission == rhs.submission && lhs.voice == rhs.voice && lhs.sentFiles == rhs.sentFiles &&
        lhs.imageFileNames == rhs.imageFileNames &&
        lhs.documentFileNames == rhs.documentFileNames &&
        lhs.imageFileSizes == rhs.imageFileSizes &&
        lhs.documentFileSizes == rhs.documentFileSizes &&
        lhs.referencedImageFileNames == rhs.referencedImageFileNames &&
        lhs.referencedDocumentFileNames == rhs.referencedDocumentFileNames &&
        lhs.referencedDocumentFileSizes == rhs.referencedDocumentFileSizes &&
        lhs.downloadedDocumentFileNames == rhs.downloadedDocumentFileNames &&
        lhs.editedFilePaths == rhs.editedFilePaths &&
        lhs.generatedFilePaths == rhs.generatedFilePaths &&
        lhs.accessedProjectIds == rhs.accessedProjectIds &&
        lhs.pruneArchiveReferences == rhs.pruneArchiveReferences &&
        lhs.prunedContextSummary == rhs.prunedContextSummary &&
        lhs.prunedContextSummaryCoverage == rhs.prunedContextSummaryCoverage &&
        lhs.prunedContextSummaryStub == rhs.prunedContextSummaryStub &&
        lhs.demotedPruneSummaries == rhs.demotedPruneSummaries &&
        lhs.activeTurnCompaction == rhs.activeTurnCompaction &&
        lhs.providerRejectedImageFileNames == rhs.providerRejectedImageFileNames &&
        lhs.kind == rhs.kind && lhs.roomDelivery == rhs.roomDelivery &&
        lhs.silentRoomOutcome == rhs.silentRoomOutcome
    }
}
