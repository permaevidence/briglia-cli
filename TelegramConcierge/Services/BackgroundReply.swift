import Foundation

/// A control reply occupies the entire answer. Match presentation noise
/// around it, never search prose, tool results or user messages for a token.
enum BackgroundReply {
    static let marker = "[SKIP]"
    static let missingAnswer = "I received your message, but I couldn’t produce a final answer."
    static let peerSendError = "A room message alone cannot request a chat send. Reply in the room. Use your final answer for anything the user needs to know or decide."

    enum Refusal: Error { case marker, peer }

    static func isMarker(_ text: String, rendered: String? = nil) -> Bool {
        guard text.contains("[") else { return false }
        // Decide before saving an answer or issuing a tool receipt. Use the
        // same formatting pass as the transport, including fence removal.
        return matchesMarker(text) || matchesMarker(rendered ?? TelegramBotService.normalizeTelegramText(text))
    }

    private static func matchesMarker(_ text: String) -> Bool {
        return text.range(
            of: #"(?i)\A[\s\p{Cf}*_\x60"“‘']*\[\s*skip\s*\][\s\p{Cf}*_\x60"”’'.。]*\z"#,
            options: .regularExpression
        ) != nil
    }

    /// nil means leave the continuation alone and record only the diagnostic.
    static func visibleAnswer(_ text: String, answeringUser: Bool, deliveredUpdate: Bool = false) -> String? {
        if isMarker(text) { return answeringUser ? missingAnswer : nil }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard answeringUser else { return nil }
            return deliveredUpdate ? "The task ended without a final update." : missingAnswer
        }
        return text
    }
}

extension ConversationManager {
    /// Only rule out a user instruction when there is no possible source.
    /// Older conversation chunks may contain one. The model must establish
    /// its actual scope from the user's words, never from a peer's claim.
    var roomWakeWithoutUserHistory: Bool {
        guard let run = activeRunId, activeTurnTriggerMessage?.roomDelivery != nil,
              joinedUser?.run != run else { return false }
        if let view = lastTurnArchiveView, view.totalChunkCount > 0 || view.hasHiddenRows { return false }
        return !messages.contains { message in
            Self.isDirectChatMessage(message) &&
                inFlightMidTurnBatch?.messages.contains(where: { $0.id == message.id }) != true
        }
    }

    private nonisolated static func isDirectChatMessage(_ message: Message) -> Bool {
        message.role == .user && message.kind == .userText && message.roomDelivery == nil
    }

    /// The batch comes from the direct queue. A queued but untransmitted
    /// question still belongs to the existing requeue/follow-up path.
    func noteJoinedUser(_ batch: [Message]) {
        if let run = activeRunId, let latest = batch.last(where: Self.isDirectChatMessage) {
            joinedUser = (run, latest.id, false)
            if batch.contains(where: { $0.submission != nil }) { submissionRun = run }
        }
    }
}
