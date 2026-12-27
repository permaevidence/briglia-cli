import Foundation

struct AppChatSubmit: Decodable {
    let ref: String
    let id: UUID
    let target: AppChatTarget
    let epoch: Int
    let text: String
    let attachments: [String]?
    let voice: Bool?
    let confirmed_text: Bool?

    static func decode(_ data: Data, object: AppChatWire.Event) -> Self? {
        guard let request = try? JSONDecoder().decode(Self.self, from: data),
              !request.ref.isEmpty,
              !request.target.profile.isEmpty, !request.target.generation.isEmpty,
              object["attachments"] == nil || request.attachments != nil,
              object["voice"] == nil || request.voice == true,
              object["confirmed_text"] == nil || request.confirmed_text == true else { return nil }
        return request
    }

    /// The assistant reads this for files sent without words. The app
    /// gets an empty text back, as it was written.
    static let filesOnly = ["I sent you some files as attachments.", "Ti ho inviato dei file in allegato."]

    static func shownText(_ message: Message) -> String {
        guard message.submission != nil, !message.imageFileNames.isEmpty || !message.documentFileNames.isEmpty,
              filesOnly.contains(message.content) else { return message.content }
        return ""
    }

    enum State: String { case conversation, queued, held }
    enum Failure: String, Error, CaseIterable {
        case malformed, replaced, unsettled, empty, file, history, busy, disk, unknown, signin

        var retry: Bool {
            switch self {
            case .unsettled, .history, .busy, .disk, .unknown: return true
            default: return false
            }
        }

        // Stable log messages. The client localizes the code for display.
        var log: String {
            switch self {
            case .malformed: return "Invalid submit request."
            case .replaced: return "The assistant or conversation has changed."
            case .unsettled: return "The outcome of a conversation replacement is pending."
            case .empty: return "A message needs text or a file."
            case .file: return "The attachment is missing, unreadable, empty or larger than 100 MiB."
            case .history: return "The conversation or archive index cannot be read."
            case .busy: return "The assistant is not ready."
            case .disk: return "The message could not be saved."
            case .unknown: return "It is unknown whether the message was saved."
            case .signin: return "The message looks like a sign-in address."
            }
        }
    }

    enum Result {
        case stored(State)
        case already(State)
        case failed(Failure, file: Int? = nil)

        func event(ref: String?, id: String?, language: String = MenuEnvironment.defaultLanguage()) -> AppChatWire.Event {
            func l(_ en: String, _ it: String) -> String { language == "it" ? it : en }
            var event: AppChatWire.Event = ["type": "ack"]
            event["ref"] = ref
            event["id"] = id
            switch self {
            case .stored(let state), .already(let state):
                if case .already = self {
                    event["outcome"] = "already"
                    event["state"] = state.rawValue
                } else {
                    event["outcome"] = state == .conversation ? "accepted" : state.rawValue
                }
                if state == .held {
                    event["notice"] = l("Your message is saved. I’ll answer when I can read the conversation again.",
                                        "Ho salvato il messaggio. Risponderò quando potrò leggere di nuovo la conversazione.")
                }
            case .failed(let reason, let file):
                event["type"] = "nack"
                event["outcome"] = reason == .unknown ? "uncertain" : reason == .signin ? "signin" : "refused"
                event["code"] = reason.rawValue
                event["retry"] = reason.retry
                event["error"] = reason.log
                event["file"] = file
            }
            return event
        }
    }
}

extension ConversationManager {
    // The failed atomic write may have replaced the file. Check both stores
    // before rolling anything back. A found copy stays in memory too, so the
    // next ordinary save cannot erase an acknowledged submission.
    func submissionLanded(_ message: Message, queued: Bool) -> Bool {
        guard message.submission != nil else { return false }
        let history = Self.storedMessageIds(at: conversationFileURL)
        let queue = Self.storedMessageIds(at: pendingMidTurnFileURL)
        if (queued ? queue : history)?.contains(message.id) == true {
            if !queued { noteDurableSave() }
            return true
        }
        if history?.contains(message.id) != false || queue?.contains(message.id) != false {
            unresolvedSubmissions.insert(message.id)
        }
        return false
    }

    func failedSubmission(_ message: Message) -> InboundAcceptance {
        if unresolvedSubmissions.contains(message.id) { return .saveUncertain }
        if heldQueueFileProblem != nil { return .refused(.heldQueueUnreadable) }
        return .notSaved
    }

    func knownSubmission(_ id: UUID) -> AppChatSubmit.Result? {
        if pendingMidTurnMessages.contains(where: { $0.id == id }) {
            return .already(historyLoadFailure == nil ? .queued : .held)
        }
        if historyLoadFailure == nil, messages.contains(where: { $0.id == id }) {
            return .already(.conversation)
        }
        if unresolvedSubmissions.contains(id) {
            let history = Self.storedMessageIds(at: conversationFileURL)
            let queue = Self.storedMessageIds(at: pendingMidTurnFileURL)
            if queue?.contains(id) == true {
                guard hydrateHeldQueueFromDisk() else { return .failed(.unknown) }
                unresolvedSubmissions.remove(id)
                if historyLoadFailure == nil {
                    if runMode == .setup { setupLoadedMidTurnIds.insert(id) }
                    else if let message = pendingMidTurnMessages.first(where: { $0.id == id }) {
                        noteMidTurnEnqueued(message)
                        drainQueuedFollowUp()
                    }
                }
                return .already(historyLoadFailure != nil ? .held :
                    pendingMidTurnMessages.contains(where: { $0.id == id }) ? .queued : .conversation)
            }
            if history?.contains(id) == true {
                guard historyLoadFailure == nil, let bytes = try? Data(contentsOf: conversationFileURL),
                      let disk = try? JSONDecoder().decode([Message].self, from: bytes),
                      let message = disk.first(where: { $0.id == id }) else { return .failed(.unknown) }
                unresolvedSubmissions.remove(id)
                messages.append(message)
                committedMessages = disk
                if runMode == .setup { answerSetupExchange(to: message) }
                else { resumeInterruptedActiveTurnIfNeeded() }
                return .already(.conversation)
            }
            guard history != nil, queue != nil else { return .failed(.unknown) }
            unresolvedSubmissions.remove(id)
        }
        guard heldQueueFileProblem == nil else { return .failed(.history) }
        // A known held message can be acknowledged even with broken
        // history. A new one cannot pass this lookup until history loads.
        if historyLoadFailure != nil {
            guard hydrateHeldQueueFromDisk() else { return .failed(.history) }
            if pendingMidTurnMessages.contains(where: { $0.id == id }) { return .already(.held) }
            return .failed(.history)
        }
        return nil
    }

    func acceptSubmission(_ message: Message) -> AppChatSubmit.Result {
        let item = InboundItem(message: message, requireSavedCarrier: true)
        let silent = InboundTransport(notDurablyAccepted: {}, heldUntilHistoryLoads: { _ in },
                                      refusedHeldQueueUnreadable: {}, queuedForRunningTurn: { _ in })
        switch acceptInbound(item, transport: silent) {
        case .startedTurn(true), .answeredInSetupMode(true): return .stored(.conversation)
        case .queuedForRunningTurn(true): return .stored(.queued)
        case .heldUntilHistoryLoads: return .stored(.held)
        case .alreadyStored: return knownSubmission(message.id) ?? .failed(.busy)
        case .refused: return .failed(.history)
        case .notSaved: return .failed(.disk)
        case .saveUncertain:
            // A queue outside our custody was refused before any write.
            guard unresolvedSubmissions.contains(message.id) else { return .failed(.history) }
            return knownSubmission(message.id) ?? .failed(.disk)
        case .startedTurn(false), .answeredInSetupMode(false), .queuedForRunningTurn(false):
            return .failed(.unknown)
        }
    }
}
