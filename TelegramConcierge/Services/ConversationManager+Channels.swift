import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
import OpenCombineDispatch
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
extension ConversationManager {

    /// Selftest-only visibility: the current ambient destination's kind.
    /// Pins the contract that app/terminal commands never redirect ambient
    /// output (reminders, alerts) away from the user's messaging channel.
    var ambientChannelKindForTesting: String? { lastUserChannelAddress?.kind.rawValue }

    var telegramAddress: ChannelAddress? {
        pairedChatId.map { ChannelAddress(kind: .telegram, chatId: String($0)) }
    }

    /// Destination for output not tied to a specific turn. Inside an open
    /// command-capture window the app channel is returned so command handlers
    /// work (and their `replyAddress != nil` guards pass) even on a setup with
    /// no messaging channel configured — those sends are then captured, never
    /// wired.
    var replyAddress: ChannelAddress? {
        if Self.commandCapture?.isOpen == true { return Self.appChannelAddress }
        // (Experimental phone channel: set only when a phone link exists.)
        if let scope = Self.telegramReplyScope, scope.isOpen, let telegram = telegramAddress { return telegram }
        return ambientAddress
    }

    /// Runs the handling of something that came from Telegram (an update,
    /// the body of a settings command) so that its answers go to Telegram
    /// for as long as it runs. With no phone link, or for something that
    /// did not come from Telegram, the body runs as it always did: nothing
    /// is set.
    func inTelegramReplyScope(_ fromTelegram: Bool = true, _ body: () async -> Void) async {
        guard phoneLink != nil, fromTelegram else {
            await body()
            return
        }
        let scope = TelegramReplyScope()
        await Self.$telegramReplyScope.withValue(scope) { await body() }
        scope.close()
    }

    /// One polled Telegram update, as the poll loop hands it over.
    func processPolledUpdate(_ update: TelegramUpdate) async {
        await inTelegramReplyScope { await processUpdate(update) }
    }

    /// The latest-channel rule (phone plan §3.4): where what Briglia sends
    /// unasked goes. The channel the user used last, if it still stands;
    /// else the other messaging channel; else none.
    ///
    /// Without a phone link this is `lastUserChannelAddress ??
    /// telegramAddress`, as it always was. A latest channel of the phone's
    /// kind is never taken on trust: the phone link is asked here, at
    /// every read, whether a phone can get the text (a saved value may
    /// name an app chat whose last phone was removed, or come from a run
    /// with the experimental switch on). While the phone link's files are
    /// not known, Telegram is the destination if there is one (a text for
    /// the app chat would wait for files that may show no phone at all);
    /// with the app as the only channel the text is kept for it.
    var ambientAddress: ChannelAddress? {
        let latest = lastUserChannelAddress
        if let latest, latest.kind != .phone { return latest }
        let reach = phoneReach
        if latest != nil, reach == .paired { return PhoneLinkService.address }
        if let telegram = telegramAddress { return telegram }
        return reach == .none ? nil : PhoneLinkService.address
    }

    /// One raw attempt to the ambient destination, for the stores that
    /// keep and retry their own undelivered messages (maintenance alerts,
    /// low-balance warnings): true when the channel took it. The
    /// destination is chosen and handed to the channel in one step of the
    /// main actor (the callers are other actors: read in pieces, the
    /// destination could lose its last phone between the choice and the
    /// send).
    func sendAmbientOnce(_ message: String) async -> Bool {
        guard let address = replyAddress, let channel = channels[address.kind] else { return false }
        do {
            try await channel.sendText(chatId: address.chatId, text: message)
            return true
        } catch {
            return false
        }
    }

    func noteUserActivity(on address: ChannelAddress) {
        guard lastUserChannelAddress != address else { return }
        lastUserChannelAddress = address
        if let data = try? JSONEncoder().encode(address) {
            Prefs.store.set(data, forKey: lastUserChannelDefaultsKey)
        }
        // (Phone channel, stage S9b: where a Sign in with ChatGPT notice
        // opened now is queued. Nothing with no phone link.)
        refreshSIWCPhoneDestination()
    }

    func loadLastUserChannelAddress() {
        guard let data = Prefs.store.data(forKey: lastUserChannelDefaultsKey),
              let address = try? JSONDecoder().decode(ChannelAddress.self, from: data) else { return }
        // Experimental phone channel: with the switch off a saved address
        // of the phone's kind is not adopted (the answer is then today's:
        // Telegram). With it on the value is adopted as it was saved and
        // never used on trust: `ambientAddress` asks the phone link at
        // every read whether a phone can get the text.
        guard address.kind != .phone || PhoneExperiment.isEnabled() else { return }
        lastUserChannelAddress = address
    }

    /// Send text to an explicit address, or to `replyAddress` when nil.
    /// Silently no-ops when no destination is configured — mirroring the old
    /// `if let chatId = pairedChatId` guards.
    ///
    /// Delivery is at-least-once and a reply is never abandoned (0.2.68
    /// duplicate-send fix). Telegram's sendMessage has no idempotency key, so
    /// a failure that may have reached the chat (a timeout, a dropped
    /// connection, a 5xx) is NOT retried on the spot: the request already
    /// waits up to 60 s for Telegram's answer, and the reply is then PARKED
    /// and retried with backoff (30 s, 1 min, 2 min, then every 5 min) until
    /// it goes through. Only failures that prove nothing was sent (DNS,
    /// connection refused, TLS) get the quick in-line retries (3 attempts).
    /// A permanent refusal (HTTP 400) is logged and not parked — it would
    /// block every later reply. The text is in conversation history either
    /// way. Still throws on failure so callers can react.
    func sendText(_ text: String, to address: ChannelAddress? = nil) async throws {
        guard !BackgroundReply.isMarker(text) else { return }
        // Local command window: collect command responses for the REPL/app to
        // render instead of sending them over a wire (the .app channel has
        // none). Only replies destined for the command surface are captured —
        // an explicit Telegram-addressed send inside a handler still
        // goes out for real, and a closed capture (straggler task) falls
        // through to normal delivery.
        if let capture = Self.commandCapture,
           address == nil || address?.kind == .app,
           capture.append(text) {
            return
        }
        guard let address = address ?? replyAddress,
              let channel = channels[address.kind] else { return }
        var lastError: Error? = nil
        for attempt in 1...3 {
            do {
                try await channel.sendText(chatId: address.chatId, text: text)
                // A turn still awaits its own text and queued media. A slow
                // retry of an older reply must not delay either its media
                // or its teardown. The queue rechecks eligibility and owns
                // the single drain even if a poll tick gets there first.
                if activeRunId == nil || parkedOutbound.isEmpty {
                    await flushParkedOutbound()
                } else if !parkedOutbound.isFlushing, parkedOutbound.isDue {
                    Task { await flushParkedOutbound() }
                }
                return
            } catch {
                lastError = error
                guard Self.sendFailureProvesNotSent(error), attempt < 3 else { break }
                try? await Task.sleep(nanoseconds: UInt64(2 * attempt) * 1_000_000_000)
            }
        }
        let error = lastError ?? URLError(.cannotConnectToHost)
        switch Self.parkedDisposition(for: error) {
        case .discard:
            print("[ConversationManager] Telegram refused a reply permanently, not retrying (it stays in conversation history): \(Self.redactedSendError(error))")
        case .retryLater(let retryAfter):
            parkOutbound(text, address: address, error: error, retryAfter: retryAfter)
        }
        throw error
    }

    private func parkOutbound(_ text: String, address: ChannelAddress, error: Error, retryAfter: TimeInterval?) {
        let queued = parkedOutbound.park(text, address: address, retryAfter: retryAfter)
        let wait = parkedOutbound.nextSendAt.map { max(0, Int($0.timeIntervalSinceNow.rounded())) }
        print("[ConversationManager] Send failed (\(Self.redactedSendError(error))); parked reply (\(queued) queued), next try in \(wait.map { "\($0) s" } ?? "a moment")")
    }

    /// True only for transport failures that prove no request byte reached
    /// Telegram (name resolution, connection establishment, TLS) — the only
    /// failures that are safe to retry immediately without risking a
    /// duplicate message.
    nonisolated static func sendFailureProvesNotSent(_ error: Error) -> Bool {
        if case TelegramError.transport(let code, _) = error {
            return TelegramBotService.preSendTransportCodes.contains(code)
        }
        if let urlError = error as? URLError {
            return TelegramBotService.preSendTransportCodes.contains(urlError.code.rawValue)
        }
        return false
    }

    /// How the parked queue treats a failed send: HTTP 400 is Telegram's
    /// permanent refusal of this exact message (bad chat id, empty text) and
    /// is discarded; a 429 waits at least its `retry_after`; everything else
    /// (timeouts, 5xx, 401/403, network) keeps the reply and backs off.
    nonisolated static func parkedDisposition(for error: Error) -> ParkedOutboundQueue.FailureDisposition {
        if case TelegramError.invalidResponse(let status, let body) = error {
            if status == 400 { return .discard }
            if status == 429, let body,
               let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
               let retry = (json["parameters"] as? [String: Any])?["retry_after"] as? Int {
                return .retryLater(retryAfter: TimeInterval(retry))
            }
        }
        return .retryLater(retryAfter: nil)
    }

    nonisolated static func redactedSendError(_ error: Error) -> String {
        String(TelegramBotService.redactBotTokens(in: "\(error.localizedDescription)").prefix(200))
    }

    /// Re-attempt parked replies in order; stops at the first failure so a
    /// still-broken channel isn't hammered, and waits out the backoff after a
    /// failed attempt. Called from the poll loop's success path and after
    /// any successful send; a flush already in progress (or not yet due)
    /// makes this a no-op (the running flush drains new items too).
    func flushParkedOutbound() async {
        await parkedOutbound.flush(
            deliver: { [weak self] item in
                guard let self, let channel = self.channels[item.address.kind] else { return false }
                try await channel.sendText(chatId: item.address.chatId, text: item.text)
                return true
            },
            classify: { Self.parkedDisposition(for: $0) },
            onDelivered: { _, left in
                print("[ConversationManager] Delivered parked reply (\(left) left)")
            },
            onFailed: { _, error, failures, delay in
                if let delay {
                    print("[ConversationManager] Parked reply retry \(failures) failed (\(Self.redactedSendError(error))); next try in \(Int(delay)) s")
                } else {
                    print("[ConversationManager] Telegram refused a parked reply permanently, removed from the send queue (it stays in conversation history): \(Self.redactedSendError(error))")
                }
            }
        )
    }

    func shouldNotifyApp(_ run: UUID, destination: ChannelAddress?) -> Bool {
        submissionRun == run || destination == nil
    }

    /// Immediate delivery for the mid_turn_message_user tool. The message is
    /// appended to conversation history FIRST — same order as final replies —
    /// so it persists through pruning/archiving (the compact tool log drops
    /// call arguments) and backs the in-memory park queue's durability
    /// assumption if the wire send fails. The REPL and app window render new
    /// history messages, so the append IS the delivery for terminal/app-origin
    /// turns; wire channels (Telegram) additionally get a real send
    /// with the standard retry/park behavior. Answers route to the channel the
    /// latest mid-turn user message arrived on when there is one; progress
    /// updates fall back to the turn's origin. Throws when the turn is no
    /// longer active so the tool reports failure instead of messaging the
    /// user from a superseded turn.
    func deliverAgentMidTurnMessage(_ text: String, for runId: UUID, to address: ChannelAddress?,
                                    ambientTurn: Bool = false) async throws {
        guard activeRunId == runId else {
            throw NSError(domain: "Briglia", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "the turn is no longer active"
            ])
        }
        // Experimental phone channel (routing): a turn nobody asked for (a
        // reminder, a finished job) has no channel of its own, and with a
        // phone link the latest channel can change, or lose its last
        // phone, while the turn runs: it is read now, not when the turn
        // began. Without a phone link: the address chosen then, as before.
        let address = ambientTurn && phoneLink != nil ? replyAddress : address
        let target = lastMidTurnUserAddress ?? address
        let silent = target?.kind == .telegram
            ? TelegramBotService.renderedMessageText(text) == nil
            : BackgroundReply.isMarker(text)
        guard !silent else { throw BackgroundReply.Refusal.marker }
        guard !roomWakeWithoutUserHistory else { throw BackgroundReply.Refusal.peer }
        let question = joinedUser?.run == runId ? joinedUser?.message : nil
        var update = Message(role: .assistant, content: text)
        update.notifyApp = shouldNotifyApp(runId, destination: target)
        messages.append(update)
        saveConversation()
        // (Experimental phone channel, plan §29 row 30: an answer to a
        // phone's message that a reset of the phone link released is not
        // sent to the phones that are paired now. It is in history, above.
        // Also in a turn nobody asked for: a phone's message can join it
        // while it runs, and it is that message the answer is for. S7
        // correction round 2, Codex R1.)
        if let target, target.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: activeTurnTriggerMessage) {
            notePhoneReplyNotSent()
            return
        }
        guard let target else { return }
        if target.kind != .app {
            guard channels[target.kind] != nil else { return }
            // (Stage S11: as for the final reply.)
            try await PhoneDelivery.$answeringPhone.withValue(turnAnswersPhone(run: runId, trigger: activeTurnTriggerMessage)) {
                try await sendText(text, to: target)
            }
        }
        // App history is the delivery. Wire answers count only after success,
        // and a send that suspended cannot answer a newer question.
        guard activeRunId == runId else { return }
        if joinedUser?.run == runId {
            guard joinedUser?.message == question else { return }
            joinedUser?.answered = true
        } else if activeTurnTriggerMessage?.kind == .userText {
            directUpdateRun = runId
        }
    }

    /// End-of-turn delivery of what send_document_to_chat queued (an image
    /// file goes as a photo, anything else as a document). This is the only
    /// automatic media send: generate_image queues nothing, so a generated
    /// image reaches the user only through an explicit send_document_to_chat.
    /// Returns false when the turn was superseded mid-delivery.
    static func deliverQueuedTurnMedia(
        stillCurrent: () -> Bool,
        keeping: (ToolExecutor.QueuedDocument, String?) -> Void = { _, _ in },
        sendPhoto: (Data, String?, String) async throws -> Void,
        sendDocument: (Data, String, String?, String) async throws -> Void
    ) async throws -> Bool {
        for file in ToolExecutor.getPendingDocuments() {
            let (documentData, filename, mimeType) = (file.data, file.filename, file.mimeType)
            try Task.checkCancellation()
            guard stillCurrent() else { return false }
            let caption = file.caption.flatMap { BackgroundReply.isMarker($0) ? nil : $0 }
            keeping(file, caption)
            do {
                if mimeType.hasPrefix("image/") {
                    try await sendPhoto(documentData, caption, mimeType)
                    print("[ConversationManager] Sent an image as photo (\(documentData.count) bytes)")
                } else {
                    try await sendDocument(documentData, filename, caption, mimeType)
                    print("[ConversationManager] Sent a \(LogText.kind(filename)) (\(documentData.count) bytes)")
                }
            } catch {
                print("[ConversationManager] Failed to send a \(LogText.kind(filename)): \(LogText.reason(error))")
            }
        }
        return true
    }

    func sendPhoto(_ imageData: Data, caption: String?, mimeType: String, to address: ChannelAddress? = nil) async throws {
        guard let address = address ?? replyAddress,
              let channel = channels[address.kind] else { return }
        try await channel.sendPhoto(chatId: address.chatId, imageData: imageData, caption: caption, mimeType: mimeType)
    }

    func sendDocument(_ documentData: Data, filename: String, caption: String?, mimeType: String, to address: ChannelAddress? = nil) async throws {
        guard let address = address ?? replyAddress,
              let channel = channels[address.kind] else { return }
        try await channel.sendDocument(chatId: address.chatId, documentData: documentData, filename: filename, caption: caption, mimeType: mimeType)
    }

    /// (Re)register the Telegram channel from the current Keychain values.
    /// Since the app window became a transport of its own, Telegram can be
    /// added, corrected, or removed while the agent is already running —
    /// Settings and onboarding call this so the change takes effect live.
    /// The poll loop re-reads `isTelegramConfigured` on every tick, so a
    /// newly saved token starts receiving within a second, no restart needed.
    /// Startup reconciliation of one channel identity against the machine
    /// registry; false (with a log line) when another assistant holds it or
    /// the registry cannot be read.
    nonisolated static func registryAllowsChannel(_ kind: AssistantRegistry.Kind, value: String,
                                                  profile: String = AssistantProfile.selectedName,
                                                  paths: AssistantRegistry.Paths = .live,
                                                  load: (String) -> String? = { KeychainHelper.load(key: $0) }) -> Bool {
        // The persisted value is read under the registry lock (plan §5.6);
        // if it no longer equals what this process is about to use, the
        // reconciliation aborts WITHOUT touching this assistant's reservation
        // and the channel waits for the next registration (Codex stage-1 R5).
        let expected = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = kind == .bot ? KeychainHelper.telegramBotTokenKey : KeychainHelper.agentMailInboxAddressKey
        let result = AssistantRegistry.reconcile(profile: profile, kind: kind, readChecked: {
            let persisted = load(key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return persisted == expected ? .configured(persisted) : .aborted
        }, paths: paths)
        switch result {
        case .noRegistry, .allowed:
            return true
        case .changed:
            print("[Assistants] \(kind == .bot ? "Telegram" : "AgentMail") not started: its setting changed while starting; retrying at the next registration")
            return false
        case .conflict(let message), .busy(let message):
            print("[Assistants] \(kind == .bot ? "Telegram" : "AgentMail") not started: \(message)")
            return false
        }
    }

    func updateTelegramChannelRegistration() async {
        let token = (KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let chatId = (KeychainHelper.load(key: KeychainHelper.telegramChatIdKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var telegramConfigured = !token.isEmpty && Int(chatId) != nil
        // Several assistants on one computer (MULTI_ASSISTANT_PLAN §5.6): two
        // pollers on one bot steal each other's updates, so a bot another
        // assistant holds is never polled. No registry → no change.
        if telegramConfigured, !Self.registryAllowsChannel(.bot, value: token) {
            telegramConfigured = false
        }
        // A managed-bot token change that couldn't be saved holds Telegram
        // (Codex stage-4 S4-R2-2): neither the stored (revoked) token nor an
        // unsaved one is polled until the recovery completes.
        if telegramConfigured, managedRotationHold {
            print("[ManagedBots] Telegram held: a token change of this bot is waiting to be saved")
            telegramConfigured = false
        }
        // /stop visibility: a token change (or removal) is a new transport
        // identity for visibility notices — bump BEFORE the actor adopts it.
        let tokenIdentity = telegramConfigured ? TelegramBotService.credentialIdentity(token) : nil
        if let previous = registeredTelegramTokenIdentity, previous != tokenIdentity {
            NoticeChannelGenerations.bump(.telegram)
            invalidateNoticeSeries(kind: .telegram)
        }
        registeredTelegramTokenIdentity = tokenIdentity
        if telegramConfigured {
            pairedChatId = Int(chatId)
            await telegramService.configure(token: token)
            channels[.telegram] = telegramService
            // Register the "/" command menu shown in Telegram. Cosmetic only
            // (the commands work regardless), so run detached and swallow
            // failures — a transient error must never block channel setup.
            // The menu is deliberately trimmed to the everyday commands;
            // /commands lists the rest (single source: ChatCommandRegistry).
            Task { [telegramService] in
                try? await telegramService.setMyCommands(ChatCommandRegistry.menuCommands)
            }
        } else {
            pairedChatId = nil
            channels.removeValue(forKey: .telegram)
            // Don't leave ambient output pointed at a removed channel.
            if lastUserChannelAddress?.kind == .telegram {
                lastUserChannelAddress = nil
            }
        }
        isTelegramConfigured = telegramConfigured
        // Several assistants (§28.3/§28.4): the bot's @handle, default's
        // bot-management flag, a claimed creation, a first hello (after the
        // channel is marked configured; nothing with one assistant).
        if telegramConfigured { refreshTelegramIdentityCache() }
    }

    func sendFromApp(text: String, attachments: [URL],
                     policy: AttachmentPolicy = .appSocket) async -> AppSubmitOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return .refused("empty message") }
        // The paste interceptor in front of the terminal and app inputs (SIWC
        // plan §3.4): held back before any gate, buffer or persistence. With
        // attachments the WHOLE submission is held back (Codex stage-D R1):
        // nothing is copied, stored or queued.
        if CallbackPaste.looksLikeCallback(trimmed) {
            return .intercepted(await SIWCFlow.shared.paste(text))
        }

        // The composer bypasses the poll loop, so it needs its own restore gate.
        if HostQuit.shared.accepted { return .refused(HostQuit.closingText) }
        guard !admissionPaused else { return .refused(Self.updatingRefusal) }
        guard !isRestoringMind else {
            return .refused(browserSettingsMutation ? "browser settings are being updated — try again in a moment" : "memory restore in progress — try again in a moment")
        }

        browserSettingsAppIngress += 1
        defer { browserSettingsAppIngress -= 1 }

        // Typing in the app implies the agent should be running.
        if !isPolling {
            await startPolling()
            if let startupError = error {
                return .refused(startupError)
            }
        }

        let copies: AppCopies
        do { copies = try await copyAppAttachments(attachments, policy: policy) }
        catch { return .refused(error.localizedDescription) }
        let images = copies.images, documents = copies.documents
        func discardCopies() { copies.discard() }

        let content = trimmed.isEmpty ? "I sent you some files as attachments." : trimmed
        let userMessage = Message(
            role: .user,
            content: content,
            imageFileNames: images.map(\.fileName),
            documentFileNames: documents.map(\.fileName),
            imageFileSizes: images.map(\.fileSize),
            documentFileSizes: documents.map(\.fileSize),
            originChannel: Self.appChannelAddress
        )

        // Unreadable history (1a round 4): no turn may start and nothing may
        // replace the recovery state it is protecting. Hold the message in
        // the durable mid-turn queue file (recovered, in order, once history
        // loads again) or refuse if even that write fails.
        if historyLoadFailure != nil {
            guard holdInboundWhileHistoryUnreadable(userMessage) else {
                discardCopies()
                return .refused("could not persist your message (disk problem?) — it was NOT accepted, try again")
            }
            return .heldForRecovery(Self.historyHoldNotice)
        }
        // Unreadable held-message file with readable history (1a round 6):
        // nothing may be written over it and no work may start ahead of the
        // messages it holds — refuse; the user retries after repair.
        if heldQueueFileProblem != nil {
            discardCopies()
            return .refused(Self.heldQueueRefusalNotice)
        }

        // Durable enqueue, then accept. Unlike the Telegram path (which keeps
        // an unpersisted message in memory and blocks the poll-offset ack so
        // the update re-delivers), the app socket has no redelivery — so a
        // failed write must ROLL BACK and refuse, putting the retry in the
        // user's hands instead of pretending acceptance.
        // Phone polish §1.2: no usable AI provider — saved once, as any
        // message, then the fixed reply (history is this channel's UI).
        if runMode != .full {
            messages.append(userMessage)
            guard saveConversation() else {
                messages.removeAll { $0.id == userMessage.id }
                discardCopies()
                return .refused("could not persist your message (disk problem?) — it was NOT accepted, try again")
            }
            answerSetupExchange(to: userMessage)
            return .accepted
        }
        if activeRunId != nil || activeProcessingTask != nil {
            pendingMidTurnMessages.append(userMessage)
            guard persistPendingMidTurnQueue() else {
                pendingMidTurnMessages.removeAll { $0.id == userMessage.id }
                persistPendingMidTurnQueue()
                discardCopies()
                return .refused("could not persist your message (disk problem?) — it was NOT accepted, try again")
            }
            DebugTelemetry.log(
                .info,
                summary: "queued app msg during active turn",
                detail: String(userMessage.content.prefix(200))
            )
            noteMidTurnEnqueued(userMessage)
            statusMessage = "Message queued for in-flight turn"
            return .queuedMidTurn
        }

        messages.append(userMessage)
        guard saveConversation() else {
            messages.removeAll { $0.id == userMessage.id }
            discardCopies()
            return .refused("could not persist your message (disk problem?) — it was NOT accepted, try again")
        }
        statusMessage = "Generating response..."
        noteRoomHumanInput(userMessage)
        startActiveProcessing(for: userMessage)
        return .accepted
    }

    struct AppCopies {
        var images: [(fileName: String, fileSize: Int)] = []
        var documents: [(fileName: String, fileSize: Int)] = []
        var copiedURLs: [URL] = []
        func discard() {
            for url in copiedURLs { try? FileManager.default.removeItem(at: url) }
        }
    }

    struct AttachmentFailure: LocalizedError {
        let index: Int
        let disk: Bool
        let message: String
        var errorDescription: String? { message }
    }

    struct DestinationFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func copyAppAttachments(_ attachments: [URL], policy: AttachmentPolicy, submitting: Bool = false) async throws -> AppCopies {
        var copies = AppCopies()
        for (index, url) in attachments.enumerated() {
            let isImage = FilesystemTools.mimeType(forPath: url.path).hasPrefix("image/")
            let directory = isImage ? imagesDirectory : documentsDirectory
            // Name reservation is O_EXCL inside the copy: uniqueFileName's
            // pick can go stale during the awaited copy (a concurrent client
            // choosing the same name), so losing the exclusive create is not
            // an error — re-pick and retry, bounded against pathologia.
            var attemptsLeft = 5
            copyLoop: while true {
                let fileName = uniqueFileName(url.lastPathComponent, in: directory)
                let destination = directory.appendingPathComponent(fileName)
                do {
                    let size = try await Self.copyRegularFile(
                        from: url, to: destination,
                        maxBytes: policy.maxBytes,
                        allowEmpty: policy.allowEmpty)
                    copies.copiedURLs.append(destination)
                    if isImage {
                        // Provider-refused formats (HEIC/TIFF/BMP/…) are not
                        // filed as images (plan v2 §2.3): converted copy as
                        // the image, original kept as a document.
                        let outcome: ModelImage.Outcome?
                        if submitting {
                            outcome = await Task.detached { Self.classifyAppImage(destination) }.value
                        } else {
                            outcome = Self.classifyAppImage(destination)
                        }
                        let filed = fileIngestedImage(at: destination, fileName: fileName, size: size, outcome: outcome)
                        copies.copiedURLs.removeLast()
                        copies.copiedURLs.append(contentsOf: filed.created)
                        copies.images.append(contentsOf: filed.images)
                        copies.documents.append(contentsOf: filed.documents)
                    } else {
                        copies.documents.append((fileName, size))
                    }
                    break copyLoop
                } catch is CopyDestinationExists {
                    attemptsLeft -= 1
                    guard attemptsLeft > 0 else {
                        copies.discard()
                        throw AttachmentFailure(index: index, disk: true, message: "attachment \(url.lastPathComponent): could not reserve a destination file name")
                    }
                } catch {
                    // All-or-nothing: with acceptance now a durability
                    // promise, silently dropping one attachment would be a
                    // lie. Refuse the whole submission; the app restores the
                    // composer for a retry.
                    copies.discard()
                    throw AttachmentFailure(index: index, disk: error is DestinationFailure,
                                            message: "attachment \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
        return copies
    }

    nonisolated static func classifyAppImage(_ url: URL) -> ModelImage.Outcome? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return ModelImage.classifyCached(data: data)
    }

    /// Streamed, revalidating file copy for app attachments. Runs off the
    /// main actor (nonisolated async). The source is opened with O_NONBLOCK
    /// so a FIFO with no writer cannot block the open, then fstat on the OPEN
    /// descriptor must report a regular file — closing the classic
    /// check-then-open race and rejecting devices, FIFOs and sockets no
    /// matter what a pre-check saw. Bytes are copied in 1 MB chunks with the
    /// cap enforced on actual bytes read (a lying st_size can't help). The
    /// destination is created O_CREAT|O_EXCL: name reservation is atomic at
    /// the filesystem, so two concurrent copies can never truncate or
    /// interleave into the same file — the loser throws
    /// CopyDestinationExists and the caller picks a fresh name.
    /// Selftests: suspends an attachment copy before it opens the source.
    nonisolated(unsafe) static var copyRegularFileGateForTesting: (() async -> Void)?

    nonisolated static func copyRegularFile(
        from source: URL, to destination: URL, maxBytes: Int,
        allowEmpty: Bool = false
    ) async throws -> Int {
        if let gate = copyRegularFileGateForTesting { await gate() }
        struct CopyError: LocalizedError {
            let message: String
            var errorDescription: String? { message }
        }
        let fd = open(source.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else {
            throw CopyError(message: "could not open (\(String(cString: strerror(errno))))")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw CopyError(message: "could not stat")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw CopyError(message: "not a regular file — only ordinary files can be attached")
        }
        // Regular files never block on read; drop O_NONBLOCK for portability.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) & ~O_NONBLOCK)

        let destFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard destFD >= 0 else {
            if errno == EEXIST { throw CopyDestinationExists() }
            throw DestinationFailure(message: "could not create the destination file (\(String(cString: strerror(errno))))")
        }
        let output = FileHandle(fileDescriptor: destFD, closeOnDealloc: true)
        defer { try? output.close() }

        var total = 0
        var chunk = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                try? FileManager.default.removeItem(at: destination)
                throw CopyError(message: "read failed (\(String(cString: strerror(errno))))")
            }
            total += n
            guard total <= maxBytes else {
                try? FileManager.default.removeItem(at: destination)
                throw CopyError(message: "larger than \(maxBytes / 1_048_576) MB")
            }
            do {
                try output.write(contentsOf: Data(bytes: chunk, count: n))
                if total == n { AppChatSocketServer.submitCheckpointForTesting?("copy") }
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw DestinationFailure(message: "write failed (disk full?)")
            }
        }
        guard total > 0 || allowEmpty else {
            try? FileManager.default.removeItem(at: destination)
            throw CopyError(message: "the file is empty")
        }
        return total
    }

    /// Stop button in the app's chat composer — same blanket halt as /stop.
    /// Notification is routed to the app channel (a no-op send): the salvage
    /// path already appends a visible "turn interrupted" message to history.
    /// Only a refusal is returned to the socket. An executed stop carries
    /// update outcomes on the same local notice stream as the stop reply.
    @discardableResult
    func stopFromApp() async -> String? {
        guard !HostQuit.shared.accepted else { return HostQuit.closingText }
        // The intake stop: same rule as the /stop command (S3-R13-1). A stop
        // that passes is counted as a command for its whole run (S3-R14-2):
        // its registry cutoffs suspend before it writes the stop marker, and
        // a wipe/import must wait for it (no suspension between this check
        // and the increment).
        if isRestoringMind && Self.multiAssistantGateApplies {
            return Self.memoryReplacementRefusal
        }
        // (Codex Part B R3) The switch's one admission, before anything stops
        // or is marked: refused while it runs, counted otherwise.
        guard beginSwitchSensitive() else { return Self.startingRefusal }
        defer { endSwitchSensitive() }
        upgradeIngress += 1
        defer { upgradeIngress -= 1 }
        let update = cancelUpdates(stopped: true)
        browserSettingsCommandIngress += 1
        defer { browserSettingsCommandIngress -= 1 }
        await stopActiveExecution(notify: Self.appChannelAddress)
        if let update { stopNoticeEvents.send(update) }
        return nil
    }

    // MARK: - App-socket front-end support

    /// Absolute media folders for socket front-ends (the UT companion app).
    /// Message events carry attachment file NAMES; the app joins them onto
    /// these directories locally — no file bytes cross the socket.
    var mediaDirectoryPaths: (images: String, documents: String) {
        (imagesDirectory.path, documentsDirectory.path)
    }

    /// Voice note handed over by the app socket: transcribe with the same
    /// provider rules as a Telegram voice message and return the text or a
    /// user-facing reason. Never dispatches a turn — the socket server acks
    /// with the transcription first (so the app can replace its
    /// "transcribing…" placeholder), then submits it via sendFromApp.
    func transcribeAppVoice(audioURL: URL) async -> Result<String, AppVoiceTranscriptionError> {
        let provider = currentVoiceTranscriptionProvider()
        statusMessage = provider == .openAI
            ? "Transcribing audio with \(MediaRouting.transcription.viaOpenRouter ? "OpenRouter" : "OpenAI")..."
            : "Transcribing audio locally..."
        switch provider {
        case .openAI:
            let transcriptionRoute = MediaRouting.transcription
            let apiKey = transcriptionRoute.key
            guard !apiKey.isEmpty else {
                statusMessage = "No voice transcription key"
                return .failure(.notConfigured(
                    "no key for voice transcription is set up — add an OpenRouter or OpenAI key in briglia menu (Voice & images)"))
            }
            do {
                let transcription = try await OpenAITranscriptionService.shared
                    .transcribeAudioFile(url: audioURL, apiKey: apiKey, prompt: TranscriptionVocabulary.chatHint(), endpoint: .init(transcriptionRoute))
                guard !transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.failed("the recording sounded empty"))
                }
                return .success(transcription)
            } catch {
                return .failure(.failed(error.localizedDescription))
            }
        case .local:
            guard WhisperKitService.shared.isModelReady else {
                statusMessage = "Voice model not ready"
                return .failure(.notConfigured(
                    "local transcription isn't available in Briglia CLI — switch to OpenAI transcription (/transcribe_openai)"))
            }
            guard let transcription = await WhisperKitService.shared.transcribeAudioFile(url: audioURL),
                  !transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.failed("transcription failed"))
            }
            return .success(transcription)
        }
    }

    nonisolated static func appPhotoName(_ mimeType: String) -> String {
        let ext: String
        switch mimeType.lowercased() {
        case "image/jpeg", "image/jpg": ext = "jpg"
        case "image/gif": ext = "gif"
        case "image/webp": ext = "webp"
        case "image/heic": ext = "heic"
        default: ext = "png"
        }
        return "ada-\(UUID().uuidString.prefix(8)).\(ext)"
    }

    /// Persist an agent-sent photo (send_document_to_chat with an image, on
    /// an app-originated turn) and append it to history as a visible message.
    func appendAppChannelPhoto(data: Data, caption: String?, mimeType: String) async {
        let fileName = uniqueFileName(Self.appPhotoName(mimeType), in: imagesDirectory)
        do {
            try PrivateStorage.writeAtomically(data, to: imagesDirectory.appendingPathComponent(fileName))
        } catch {
            print("[ConversationManager] Failed to persist app-channel photo: \(error)")
            return
        }
        var message = Message(
            role: .assistant,
            content: caption ?? "",
            imageFileNames: [fileName],
            imageFileSizes: [data.count]
        )
        message.notifyApp = activeRunId != nil && submissionRun == activeRunId
        messages.append(message)
        saveConversation()
    }

    /// Persist an agent-sent document and append it to history as a visible
    /// message whose file chip can be revealed in Finder.
    func appendAppChannelDocument(data: Data, filename: String, caption: String?) async {
        let safeName = uniqueFileName(URL(fileURLWithPath: filename).lastPathComponent, in: documentsDirectory)
        do {
            try PrivateStorage.writeAtomically(data, to: documentsDirectory.appendingPathComponent(safeName))
        } catch {
            print("[ConversationManager] Failed to persist app-channel document: \(LogText.code(error))")
            return
        }
        var message = Message(
            role: .assistant,
            content: caption ?? "",
            documentFileNames: [safeName],
            documentFileSizes: [data.count]
        )
        message.notifyApp = activeRunId != nil && submissionRun == activeRunId
        messages.append(message)
        saveConversation()
    }

    /// Resolve a document attachment filename (documentFileNames,
    /// downloadedDocumentFileNames, referencedDocumentFileNames) to its URL in
    /// the conversation documents folder, or nil if the file no longer exists.
    func urlForDocumentAttachment(_ fileName: String) -> URL? {
        let url = documentsDirectory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// First free filename in `directory` for a proposed name: keeps the
    /// original name, appending "-2", "-3", … before the extension on clashes
    /// so attachments never overwrite one another.
    /// An image copied into the images directory, filed by what providers
    /// accept (ModelImage): a supported image stays as it is; a convertible
    /// one becomes a converted image plus the original as a document; a
    /// refused one (malformed, or no converter here) becomes a document only,
    /// where read_file explains why it cannot be attached. Any file-system
    /// failure keeps the original as an image (the request guard still
    /// converts or notes it at send time).
    private func fileIngestedImage(at url: URL, fileName: String, size: Int, outcome: ModelImage.Outcome?)
        -> (images: [(fileName: String, fileSize: Int)], documents: [(fileName: String, fileSize: Int)], created: [URL]) {
        let unchanged = ([(fileName: fileName, fileSize: size)], [(fileName: String, fileSize: Int)](), [url])
        guard let outcome else { return unchanged }
        if case .supported = outcome { return unchanged }
        let documentName = uniqueFileName(fileName, in: documentsDirectory)
        let documentURL = documentsDirectory.appendingPathComponent(documentName)
        do { try FileManager.default.moveItem(at: url, to: documentURL) } catch { return unchanged }
        guard case .converted(let converted, let mime, _) = outcome else {
            return ([], [(documentName, size)], [documentURL])
        }
        let base = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let imageName = uniqueFileName(base + (mime == "image/png" ? ".png" : ".jpg"), in: imagesDirectory)
        let imageURL = imagesDirectory.appendingPathComponent(imageName)
        do { try PrivateStorage.writeAtomically(converted, to: imageURL) } catch {
            return ([], [(documentName, size)], [documentURL])
        }
        return ([(imageName, converted.count)], [(documentName, size)], [imageURL, documentURL])
    }

    func uniqueFileName(_ proposed: String, in directory: URL) -> String {
        let proposedURL = URL(fileURLWithPath: proposed)
        let base = proposedURL.deletingPathExtension().lastPathComponent
        let ext = proposedURL.pathExtension
        var candidate = ext.isEmpty ? base : "\(base).\(ext)"
        var counter = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            counter += 1
        }
        return candidate
    }
    var maxToolRoundsSafetyLimit: Int {
        AgentTurnOverrides.override(forAgent: "main") ?? AgentTurnOverrides.mainAgentDefault
    }
    
    var conversationFileURL: URL {
        appFolder.appendingPathComponent("conversation.json")
    }

    var contextUsageFileURL: URL {
        appFolder.appendingPathComponent("context_usage.json")
    }

    var pendingContinuationFileURL: URL {
        appFolder.appendingPathComponent("pending_continuation.json")
    }

    /// Crash-proof mirror of the in-progress turn's salvage buffer. Present on
    /// disk only while a turn is running; consumed at launch if the previous
    /// process died mid-turn before any outcome reached conversation.json.
    var turnSalvageFileURL: URL {
        appFolder.appendingPathComponent("turn_salvage.json")
    }

    /// Durable mirror of pendingMidTurnMessages. The Telegram offset is
    /// confirmed per update as soon as processUpdate returns — for a mid-turn
    /// arrival that means "queued", not "answered", and Telegram will never
    /// re-serve a confirmed update. Without this file a crash during the
    /// active turn silently lost every queued message. Present on disk only
    /// while the queue is non-empty; consumed at the next startPolling.
    var pendingMidTurnFileURL: URL {
        appFolder.appendingPathComponent("pending_midturn.json")
    }

    /// Durable mirror of the pending inbound attachment buffers (captionless
    /// media waiting for its follow-up text). Restored at launch so a crash
    /// between "attachment received" and the text that triggers it doesn't
    /// orphan the files.
    var pendingAttachmentsFileURL: URL {
        appFolder.appendingPathComponent("pending_attachments.json")
    }

    /// Durable mirror of pendingAmbientTriggers (email arrivals deferred
    /// behind an active turn). The AgentMail poller checkpoints its
    /// watermark only after the handler reports the event durable — without
    /// this file, "durable" for the deferred path meant an in-memory queue,
    /// and a crash lost the notification while the restored checkpoint
    /// skipped refetching it (Codex round 6, 2026-08-22). Present on disk
    /// only while the queue is non-empty; consumed at the next startPolling.
    var pendingAmbientFileURL: URL {
        appFolder.appendingPathComponent("pending_ambient.json")
    }

    /// Present on disk only while a turn triggered by a real user message is
    /// running. The trigger is already in conversation history and its update
    /// confirmed to Telegram, so after a power failure nothing re-delivers —
    /// this marker is what lets startup notice the unanswered message and
    /// resume the turn.
    var activeTurnMarkerFileURL: URL {
        appFolder.appendingPathComponent("active_turn.json")
    }
    
    var imagesDirectory: URL {
        let dir = appFolder.appendingPathComponent("images", isDirectory: true)
        try? PrivateStorage.ensureDirectory(dir)
        return dir
    }
    
    var documentsDirectory: URL {
        let dir = appFolder.appendingPathComponent("documents", isDirectory: true)
        try? PrivateStorage.ensureDirectory(dir)
        return dir
    }

    var toolAttachmentsDirectory: URL {
        let dir = appFolder.appendingPathComponent("tool_attachments", isDirectory: true)
        try? PrivateStorage.ensureDirectory(dir)
        return dir
    }
}
