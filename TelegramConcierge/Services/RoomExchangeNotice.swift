import Foundation

extension AssistantRoom {
    /// One computer-wide exchange until a human writes again. A clock
    /// change, a quiet spell, log rotation and a restart cannot rearm it.
    /// No message bodies, channel identifiers or member names on disk.
    private struct Exchange: Codable {
        var humanThrough: Int64 = 0
        var claimed = false
    }

    private var exchangeFile: URL { disk.root.appendingPathComponent("exchange.json") }

    func humanSpoke() throws {
        // Before the first send there is nothing to reset. In particular
        // never create a room or a head for a human conversation.
        guard try Disk.exists(disk.root, directory: true), try Disk.exists(disk.headFile) else { return }
        try access(asAssistant: true, waitSeconds: 0.1) { head, _, _ in
            guard head.last > 0 else { return }
            if try Disk.exists(exchangeFile),
               (try? Disk.load(Exchange.self, exchangeFile))?.humanThrough == head.last { return }
            try Disk.write(Exchange(humanThrough: head.last), exchangeFile)
        }
    }

    /// Look only on a real delivery, never on a timer. Require 24 recent
    /// messages since the last direct input, including at least eight
    /// replies to the preceding author. A one-way batch is not an exchange.
    /// A busy room can try again on the next delivery. Claim BEFORE sending
    /// so a crash or an ambiguous wire outcome cannot start a notice loop.
    func claimExchangeNotice() throws -> Bool {
        try access(asAssistant: true, waitSeconds: 0) { head, _, _ in
            let first = head.last - 23
            guard first >= head.first else { return false }
            var state = Exchange()
            if try Disk.exists(exchangeFile) { state = try Disk.load(Exchange.self, exchangeFile) }
            guard !state.claimed, state.humanThrough >= 0, first > state.humanThrough else { return false }
            let now = MultiAssistant.now
            var previous: Message?
            var replies = 0
            for seq in first...head.last {
                let row = try disk.logRow(seq)
                guard !row.text.isEmpty, (0...1800).contains(now.timeIntervalSince(row.at)) else { return false }
                if let previous, previous.to.contains(where: { $0.id == row.from.id }),
                   row.to.contains(where: { $0.id == previous.from.id }) {
                    replies += 1
                }
                previous = row
            }
            // Avoid reporting a stale backlog when an assistant starts up.
            guard replies >= 8, let latest = previous, latest.involves(owner),
                  now.timeIntervalSince(latest.at) <= 300 else { return false }
            state.claimed = true
            try Disk.write(state, exchangeFile)
            return true
        }
    }
}

extension ConversationManager {
    /// Fresh chat intake only. Starting a turn can also mean resuming one.
    func noteRoomHumanInput(_ message: Message) {
        guard message.role == .user, message.kind == .userText, message.roomDelivery == nil,
              !isRestoringMind, !admissionPaused, let room = RoomTool.current else { return }
        do { try room.humanSpoke() }
        catch { print("[Room] Could not reset the exchange notice.") }
    }

    nonisolated static let roomExchangeNotice =
        "Your assistants are still exchanging room messages. This can add to usage costs. Use /room to look in or /stop on each assistant to stop its work."

    func checkRoomExchange(_ room: AssistantRoom) {
        guard (try? room.claimExchangeNotice()) == true else { return }
        let destination = updateNoticeDestination()
        // One out-of-band attempt. Never enqueue model work, append chat
        // history, park a retry or hold up a turn waiting for the channel.
        Task { [weak self] in
            _ = await self?.sendNoticeOnce(channelKind: destination.channelKind, chatId: destination.chatId,
                                          channelGeneration: destination.channelGeneration, text: Self.roomExchangeNotice)
        }
    }
}
