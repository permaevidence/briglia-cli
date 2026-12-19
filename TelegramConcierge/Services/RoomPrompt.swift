import Foundation

/// One assistant's published section, frozen after conversation archiving.
/// A nil RoomPrompt means disabled. An enabled room can have an empty
/// archive and still have live messages.
struct RoomPrompt: Equatable, Sendable {
    let section: String?
    private let characters: Int
    private let digest: String?

    init(section: String?) {
        self.section = section
        characters = section?.count ?? 0
        digest = section.map { ResponsesReplayEnvelope.hash(Data($0.utf8)) }
    }

    /// Only the published system section earns a post-prune allowance.
    func tokens() -> Int {
        characters / 4 + (characters % 4 == 0 ? 0 : 1)
    }

    /// A measured prompt includes the section already. Only reuse it with
    /// the same published bytes, including after a restart or mode change.
    func measurementKey(_ historyKey: String) -> String {
        guard let digest else { return historyKey }
        return ResponsesReplayEnvelope.hash(Data("room:\(digest):\(historyKey)".utf8))
    }
}

extension ComposedHistory {
    func includingRoom(_ room: RoomPrompt?, rounds: [ToolInteraction] = []) -> Self {
        let key: String
        if let room {
            // A measurement taken with the live finals (or before they
            // were omitted) cannot price a history split or a carrier cut.
            let rows = RoomConversation.identifyingOutcomes(messages)
            let silent = rows.indices.filter { rows[$0].silentRoomOutcome }
            let projection = silent.isEmpty ? nil : RoomRequestProjection.current
            let detached = silent.compactMap { i -> String? in
                let preceding = RoomConversation.precedingTurnMessage(at: i, in: rows)?.roomDelivery
                return projection?.hasSource(rows[i], preceding: preceding) == true ? nil : rows[i].id.uuidString
            }
            let base = room.measurementKey(renderKey)
            key = detached.isEmpty ? base : ResponsesReplayEnvelope.hash(
                Data("detached:\(base):\(detached.joined(separator: ","))".utf8))
        } else if messages.contains(where: RoomConversation.hasRoom) || rounds.contains(where: RoomConversation.hasPeerRound) {
            // Even before the first published section, a live measurement
            // includes deliveries and reads that a solo request omits.
            // Older solo requests still replayed silent outcomes.
            let prefix = RoomConversation.identifyingOutcomes(messages).contains(where: \.silentRoomOutcome)
                ? "solo-silent-v2" : "solo"
            key = ResponsesReplayEnvelope.hash(Data("\(prefix):\(renderKey)".utf8))
        } else {
            return self
        }
        return Self(messages: messages, limit: limit, renderKey: key, stubIDs: stubIDs)
    }
}

extension RoomDelivery {
    /// Native inventory and recipient lookup only. Transfers still require
    /// a real participant, even in the isolated prompt selftest.
    static var nativeOwner: AssistantRoom.ID? {
        MultiAssistant.contextOverrideForTesting?.roomInventoryOwnerForTesting ?? RoomTool.current?.owner
    }

    static func promptOwner(for nativeTools: [ToolDefinition]) -> AssistantRoom.ID? {
        if let owner = MultiAssistant.contextOverrideForTesting?.roomInventoryOwnerForTesting,
           nativeTools.contains(where: { $0.function.name == "room" }) {
            return owner
        }
        return RoomDelivery.owner(for: nativeTools)
    }
}

extension ConversationManager {
    /// The board can outlive the last peer in the context cache. Resolve
    /// the recipient from native tools only, before opening private history.
    func captureEligibleRoomPrompt(nativeTools: [ToolDefinition]) async -> RoomPrompt? {
        guard RoomDelivery.promptOwner(for: nativeTools) != nil else { return nil }
        return await captureRoomPrompt(nativeTools: nativeTools)
    }

    /// Render a published view independently of recipient resolution.
    func captureRoomPrompt(nativeTools: [ToolDefinition]) async -> RoomPrompt? {
        guard nativeTools.contains(where: { $0.function.name == "board" }), !isRestoringMind else { return nil }
        let history = roomHistory ?? RoomHistory(archive: archiveService)
        roomHistory = history
        do {
            let view = try await history.capturePrompt()
            return roomHistory === history ? view : nil
        } catch {
            // A damaged archive must neither wedge the conversation nor
            // supply an allowance from a previous request.
            print("[RoomHistory] Published history unavailable for this request")
            return nil
        }
    }
}
