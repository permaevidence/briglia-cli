import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Telegram through the adapter: the real update handler, the real Telegram
/// channel answered in process. These rows pin what Telegram did before the
/// split, at every point where the core now calls a transport callback.
extension MidturnHarness {

    // MARK: telegram — accepted and queued updates

    func inboundTelegramAcceptSection() async throws {
        defer { ConversationManager.heldQueueWriteFaultForTesting = false }
        // IT1: an ordinary text update while idle.
        do {
            let tg = InboundTGLog()
            let manager = await inboundManager(tg)
            server.script([Self.chatText("IT1 reply")])
            await manager._testProcessUpdate(Self.tgUpdate(7001, ["text": "IT1 hello"]))
            _ = await manager._testAwaitIdle()
            _ = await waitUntil(timeout: 5) { tg.sent.contains("IT1 reply") }
            let stored = inboundSavedHistory().first { $0.role == .user }
            check("IT1a idle text update: one request; the saved message carries the Telegram origin",
                  server.completeRequests.count == 1 && stored?.content == "IT1 hello"
                    && stored?.originChannel == Self.inboundTelegramOrigin,
                  "requests \(server.completeRequests.count) content \(stored?.content ?? "-") origin \(String(describing: stored?.originChannel))")
            check("IT1b idle text update: the reply goes to Telegram; no reaction; the update may be confirmed",
                  tg.sent == ["IT1 reply"] && tg.reactions.isEmpty && !manager._testInboundDurabilityFailure,
                  "sent \(tg.sent) reactions \(tg.reactions)")
        }
        // IT2: a text update while a turn runs → queued, silent 👀.
        do {
            let tg = InboundTGLog()
            let manager = await inboundManager(tg)
            manager._testSetActiveRunPlaceholder(true)
            await manager._testProcessUpdate(Self.tgUpdate(7002, ["text": "IT2 mid-turn"]))
            _ = await waitUntil(timeout: 5) { !tg.reactions.isEmpty }
            try? await Task.sleep(nanoseconds: 200_000_000)
            let reaction = tg.all.first { $0.method == "setMessageReaction" }?.body ?? [:]
            let emoji = String(decoding: (try? JSONSerialization.data(withJSONObject: reaction)) ?? Data(), as: UTF8.self)
            check("IT2a busy text update: one 👀 on that message in the paired chat, no text",
                  tg.reactions == [7002] && (reaction["chat_id"] as? Int) == Self.tgChatId && emoji.contains("👀") && tg.sent.isEmpty,
                  "reactions \(tg.reactions) sent \(tg.sent)")
            check("IT2b busy text update: queued in memory and on disk with the Telegram origin; confirmable",
                  manager._testQueue.map(\.content) == ["IT2 mid-turn"]
                    && manager._testQueue.first?.originChannel == Self.inboundTelegramOrigin
                    && queuedIds(manager) == manager._testQueue.map(\.id) && !manager._testInboundDurabilityFailure)
            // A queued message that is not user text gets no reaction.
            tg.clear()
            await manager.dispatchUserTurn(Message(role: .user, content: "IT2 a reminder fired", kind: .reminderFired),
                                           telegramMessageId: 7003)
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IT2c a queued message that is not user text gets no 👀", tg.reactions.isEmpty && manager._testQueue.count == 2,
                  "reactions \(tg.reactions)")
            // Without a Telegram message id (the selftest seam) there is nothing to react to.
            await manager._testDispatchUser(user("IT2 no message id"))
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IT2d a queued message without a Telegram message id gets no 👀", tg.reactions.isEmpty && manager._testQueue.count == 3)
            // The carrier rule is off for Telegram: the same built message
            // given twice is queued twice, as before (no id check).
            let dup = user("IT2 the same message twice")
            await manager._testDispatchUser(dup)
            await manager._testDispatchUser(dup)
            check("IT2e rule off: the same message given twice is queued twice (no id check on Telegram's path)",
                  manager._testQueue.filter { $0.id == dup.id }.count == 2 && manager._testQueue.count == 5)
            manager._testSetActiveRunPlaceholder(false)
        }
        // IT3: idle, the history save fails: Telegram processes the message
        // anyway and leaves the update unconfirmed.
        do {
            let tg = InboundTGLog()
            let manager = await inboundManager(tg)
            try inboundBreakHistory()
            defer { inboundRepairHistory() }
            server.script([Self.chatText("IT3 answered although unsaved")])
            manager._testClearInboundDurabilityFailure()
            await manager._testProcessUpdate(Self.tgUpdate(7004, ["text": "IT3 unsaved"]))
            let flagged = manager._testInboundDurabilityFailure
            _ = await manager._testAwaitIdle()
            check("IT3a idle update, failed save: the update stays unconfirmed (durability flag set)", flagged)
            check("IT3b idle update, failed save: the turn starts all the same (Telegram re-delivers)",
                  server.completeRequests.count == 1 && manager._testMessages.contains { $0.content == "IT3 unsaved" },
                  "requests \(server.completeRequests.count)")
        }
        // IT4: busy, the queue write fails: the message stays queued, the
        // update stays unconfirmed, the 👀 is still sent.
        do {
            let tg = InboundTGLog()
            let manager = await inboundManager(tg)
            manager._testSetActiveRunPlaceholder(true)
            manager._testClearInboundDurabilityFailure()
            ConversationManager.heldQueueWriteFaultForTesting = true
            await manager._testProcessUpdate(Self.tgUpdate(7005, ["text": "IT4 queued although unsaved"]))
            ConversationManager.heldQueueWriteFaultForTesting = false
            _ = await waitUntil(timeout: 5) { !tg.reactions.isEmpty }
            check("IT4a busy update, failed queue write: the update stays unconfirmed (durability flag set)",
                  manager._testInboundDurabilityFailure)
            check("IT4b busy update, failed queue write: still queued for the running turn, with its wake and its 👀",
                  manager._testQueue.map(\.content) == ["IT4 queued although unsaved"]
                    && manager._testQueue.first.map { manager.midTurnGeneration[$0.id] != nil } == true
                    && tg.reactions == [7005], "queue \(manager._testQueue.count) reactions \(tg.reactions)")
            manager._testSetActiveRunPlaceholder(false)
        }
    }

    // MARK: telegram — history or the held file cannot be read

    func inboundTelegramHeldSection() async throws {
        defer { ConversationManager.heldQueueWriteFaultForTesting = false }
        // IT5: unreadable history: the first message is answered with the
        // hold notice, later ones with a 👀; all are held; confirmable.
        do {
            let tg = InboundTGLog(), api = TGFakeBotAPI()
            _ = await inboundManager(tg, api: api)
            let (manager, _, _, _) = try await unreadableWithInterruptedTurn()
            await manager._svRegisterTelegram()
            await inboundSettle(tg)
            server.clear()
            server.script([Self.chatText("must not run")])
            await manager._testProcessUpdate(Self.tgUpdate(7010, ["text": "IT5 first while unreadable"]))
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IT5a unreadable history, first message: the hold notice once, no 👀",
                  tg.sent == [ConversationManager.historyHoldNotice] && tg.reactions.isEmpty && manager._testHoldNoticeSent,
                  "sent \(tg.sent.count) reactions \(tg.reactions)")
            await manager._testProcessUpdate(Self.tgUpdate(7011, ["text": "IT5 second while unreadable"]))
            _ = await waitUntil(timeout: 5) { !tg.reactions.isEmpty }
            try? await Task.sleep(nanoseconds: 200_000_000)
            check("IT5b unreadable history, second message: a 👀 on it, no second notice",
                  tg.sent.count == 1 && tg.reactions == [7011], "sent \(tg.sent.count) reactions \(tg.reactions)")
            check("IT5c unreadable history: both held in the queue file, no request, both updates confirmable",
                  manager._testQueue.map(\.content) == ["IT5 first while unreadable", "IT5 second while unreadable"]
                    && queuedIds(manager) == manager._testQueue.map(\.id)
                    && server.completeRequests.isEmpty && !manager._testInboundDurabilityFailure)
            // IT6: the hold write fails: unconfirmed, nothing said.
            tg.clear()
            manager._testClearInboundDurabilityFailure()
            ConversationManager.heldQueueWriteFaultForTesting = true
            await manager._testProcessUpdate(Self.tgUpdate(7012, ["text": "IT6 cannot be held"]))
            ConversationManager.heldQueueWriteFaultForTesting = false
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IT6 unreadable history, the hold write fails: the update stays unconfirmed; no notice, no 👀, not held",
                  manager._testInboundDurabilityFailure && tg.adapterCalls.isEmpty && manager._testQueue.count == 2,
                  "calls \(tg.adapterCalls) queue \(manager._testQueue.count)")
        }
        // IT7: unreadable held-message file: refused with one explanation.
        do {
            let tg = InboundTGLog(), api = TGFakeBotAPI()
            _ = await inboundManager(tg, api: api)
            let (manager, garbage) = try await inboundManagerWithUnreadableQueue()
            await manager._svRegisterTelegram()
            await inboundSettle(tg)
            server.clear()
            server.script([Self.chatText("must not run")])
            manager._testClearInboundDurabilityFailure()
            await manager._testProcessUpdate(Self.tgUpdate(7020, ["text": "IT7 first while the held file is unreadable"]))
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IT7a unreadable held file, first message: unconfirmed, the refusal notice once",
                  manager._testInboundDurabilityFailure && tg.sent == [ConversationManager.heldQueueRefusalNotice]
                    && manager._testHeldQueueRefusalNoticeSent, "sent \(tg.sent.count)")
            manager._testClearInboundDurabilityFailure()
            await manager._testProcessUpdate(Self.tgUpdate(7021, ["text": "IT7 second while the held file is unreadable"]))
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IT7b unreadable held file, second message: unconfirmed again, no second notice, no 👀",
                  manager._testInboundDurabilityFailure && tg.sent.count == 1 && tg.reactions.isEmpty,
                  "sent \(tg.sent.count) reactions \(tg.reactions)")
            check("IT7c unreadable held file: nothing starts, nothing is queued, the file is kept byte for byte",
                  server.completeRequests.isEmpty && manager._testQueue.isEmpty
                    && (try? Data(contentsOf: inboundQueueURL)) == garbage)
            try? FileManager.default.removeItem(at: inboundQueueURL)
        }
    }

    // MARK: voice — the neutral transcription sends nothing itself

    func inboundVoiceSection() async throws {
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("inbound-voice-\(UUID().uuidString).ogg")
        try Data((0..<2048).map { UInt8(truncatingIfNeeded: $0 &* 17) }).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        let keyNotice = "⚠️ I couldn't process your voice message: no key for voice transcription is set up (add an OpenRouter or OpenAI key in briglia menu, Voice & images). Type the message as text, or add a key."
        // IV1: no key.
        do {
            let tg = InboundTGLog(), transcription = TGFakeTranscription()
            let manager = await inboundManager(tg, transcription: transcription, openAIKey: nil)
            let result = await manager.transcribeInboundVoice(at: audio, provider: .openAI)
            try? await Task.sleep(nanoseconds: 200_000_000)
            check("IV1a no transcription key: failed, with the notice for the sender",
                  result == .failed(notice: keyNotice), "\(result)")
            check("IV1b no transcription key: the core sent nothing and asked the provider nothing",
                  tg.adapterCalls.isEmpty && transcription.bodies.isEmpty
                    && manager._testLastError == "No key for voice transcription. Add an OpenRouter or OpenAI key in briglia menu (Voice & images).",
                  "calls \(tg.adapterCalls)")
            // The Telegram shell around it: the notice is sent, once, and nothing is dispatched.
            let api = TGFakeBotAPI()
            api.files["iv-voice"] = try Data(contentsOf: audio)
            inboundRecord(tg, api: api)
            tg.clear()
            await manager._testProcessUpdate(Self.tgUpdate(7030, ["voice": ["file_id": "iv-voice", "file_unique_id": "uiv", "duration": 3]]))
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("IV1c a voice update without a key: Telegram sends that notice once; nothing reaches history or the model",
                  tg.sent == [keyNotice.replacingOccurrences(of: "`", with: "")] && manager._testMessages.isEmpty && server.completeRequests.isEmpty, "sent \(tg.sent)")
        }
        // IV2: transcribed; IV3: the provider fails.
        do {
            let tg = InboundTGLog(), transcription = TGFakeTranscription()
            let manager = await inboundManager(tg, transcription: transcription)
            let result = await manager.transcribeInboundVoice(at: audio, provider: .openAI)
            check("IV2 with a key: transcribed with one provider request; nothing sent",
                  result == .transcribed("transcribed voice text") && transcription.bodies.count == 1 && tg.adapterCalls.isEmpty,
                  "\(result)")
            transcription.clear()
            transcription.failWith = 500
            let failed = await manager.transcribeInboundVoice(at: audio, provider: .openAI)
            var notice = ""
            if case .failed(let text) = failed { notice = text }
            check("IV3 the provider fails: failed, with the reason in the notice; nothing sent by the core",
                  notice.hasPrefix("⚠️ I couldn't transcribe your voice message (") && notice.hasSuffix("). Try again, or type it as text.")
                    && tg.adapterCalls.isEmpty && manager._testLastError == "Failed to transcribe audio", "\(failed)")
        }
    }

    // MARK: signin — the neutral interception sends and deletes nothing itself

    func inboundSignInSection() async throws {
        SIWCFlow.shared.resetForTests()
        let tg = InboundTGLog()
        let manager = await inboundManager(tg)
        let stray = "127.0.0.1:5555/auth/callback?code=SYNTHETIC-STRAY-CODE&state=abc"
        let taken = await manager.takeSignInPaste(stray)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("IS1a a pasted sign-in address with nothing waiting: the fixed reply, not reported by a sign-in",
              taken == SignInPasteOutcome(reply: CallbackPaste.Rejection.noneWaiting.rawValue, reportedBySignIn: false), "\(taken)")
        check("IS1b the neutral interception sends nothing, deletes nothing, and keeps the address out of history and the queue",
              tg.adapterCalls.isEmpty && manager._testMessages.isEmpty && manager._testQueue.isEmpty, "\(tg.adapterCalls)")
        // The Telegram shell around it: delete the pasted message, send the reply.
        await manager._testProcessUpdate(Self.tgUpdate(7040, ["text": stray]))
        _ = await waitUntil(timeout: 5) { !tg.deletions.isEmpty && !tg.sent.isEmpty }
        check("IS2 the same address as a Telegram message: that message is deleted and the fixed reply is sent once",
              tg.deletions == [7040] && tg.sent == [CallbackPaste.Rejection.noneWaiting.rawValue]
                && manager._testMessages.isEmpty && manager._testQueue.isEmpty
                && !tg.sent.contains { $0.contains("SYNTHETIC-STRAY-CODE") }, "deleted \(tg.deletions) sent \(tg.sent)")
    }
}
