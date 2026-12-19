import Foundation

/// A control reply occupies the entire answer. Match presentation noise
/// around it, never search prose, tool results or user messages for a token.
enum BackgroundReply {
    static let marker = "[SKIP]"
    static let missingAnswer = "I received your message, but I couldn’t produce a final answer."
    static let peerSendError = "A room message alone cannot request a chat send. Reply in the room. Use your final answer for anything the user needs to know or decide."

    enum Refusal: Error { case marker, peer }

    static func isMarker(_ text: String) -> Bool {
        guard text.contains("[") else { return false }
        return text.range(
            of: #"(?i)\A[\s\p{Cf}*_\x60"“‘']*\[\s*skip\s*\][\s\p{Cf}*_\x60"”’'.。]*\z"#,
            options: .regularExpression
        ) != nil
    }

    /// nil means leave the continuation alone and record only the diagnostic.
    static func visibleAnswer(_ text: String, answeringUser: Bool) -> String? {
        if isMarker(text) || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return answeringUser ? missingAnswer : nil
        }
        return text
    }
}

extension ConversationManager {
    /// Only the room wake itself is a peer request alone. An FYI joining a
    /// reminder or a user's turn does not cancel its existing delivery rules.
    var peerOnlyTurn: Bool {
        guard let run = activeRunId else { return false }
        return activeTurnTriggerMessage?.roomDelivery != nil && joinedUserRun != run
    }

    /// The batch comes from the direct queue. A queued but untransmitted
    /// question still belongs to the existing requeue/follow-up path.
    func noteJoinedUser(_ batch: [Message]) {
        if batch.contains(where: { $0.role == .user && $0.kind == .userText && $0.roomDelivery == nil }) {
            joinedUserRun = activeRunId
        }
    }
}
