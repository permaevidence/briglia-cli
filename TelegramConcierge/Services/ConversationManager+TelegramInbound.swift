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
    @TaskLocal static var replayingTelegramUpdate = false

    // The transport can return bytes or a download error after stopPolling().
    // Only the cancelled task replaying a retained head must abandon intake.
    private var interruptedReplay: Bool { Self.replayingTelegramUpdate && Task.isCancelled }

    private func formatMegabytes(_ bytes: Int) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    /// Record an attachment the agent will never see on disk, so the next turn knows it existed.
    /// For attachments on the triggering message (not referenced ones), also notify the user
    /// immediately on Telegram — a captionless oversized file would otherwise fail in silence.
    private func noteUnavailableAttachment(name: String, detail: String, notifyUser: String? = nil) async {
        let note = "[Attachment '\(name)' could not be retrieved: \(detail) The file is NOT available on disk.]"
        pendingAttachmentNotes.append(note)
        print("[ConversationManager] An attachment (\(LogText.kind(name))) could not be retrieved: \(LogText.reason(detail))")
        if let notice = notifyUser {
            try? await sendText(notice)
        }
    }

    private func noteOversizedAttachment(name: String, sizeBytes: Int, referenced: Bool) async {
        let size = formatMegabytes(sizeBytes)
        let detail = "it is \(size), and Telegram bots can only download files up to 20 MB. Ask the user to provide it another way (a shared link, a path on this machine, or a split archive)."
        let notice = referenced ? nil :
            "⚠️ '\(name)' is \(size) — Telegram only lets bots download files up to 20 MB, so it never reached me. Send a download link, a path on this machine, or a split archive instead."
        await noteUnavailableAttachment(name: name, detail: detail, notifyUser: notice)
    }

    private func noteFailedAttachmentDownload(name: String, error: Error, referenced: Bool) async {
        let detail = "the download failed (\(error.localizedDescription))."
        let notice = referenced ? nil :
            "⚠️ I couldn't download '\(name)' from Telegram: \(error.localizedDescription)"
        await noteUnavailableAttachment(name: name, detail: detail, notifyUser: notice)
    }

    /// Items the Telegram path buffers for the next turn (files and
    /// attachment notes), for the per-update outcome.
    private var telegramBufferedItemCount: Int {
        pendingImages.count + pendingDocuments.count + pendingReferencedImages.count
            + pendingReferencedDocuments.count + pendingAttachmentNotes.count
    }

    private func replyUnreadableTelegramMessage(_ message: TelegramMessage, updateId: Int) async {
        var keys = ["u:\(updateId)", "m:\(message.chat.id):\(message.messageId)"]
        if let group = message.mediaGroupId { keys.append("g:\(message.chat.id):\(group)") }
        guard !keys.contains(where: unreadableReplyKeys.contains) else { return }
        let kind = TelegramMessage.UnreadableKind(rawValue: message.unreadableKinds[0])?.displayName ?? "this kind of"
        // Recorded when the reply is handled (sent, or parked by sendText for
        // redelivery), not before the attempt.
        do { try await sendText("⚠️ I can't read \(kind) messages yet. Send it as a file, a photo or text.") }
        catch { print("[ConversationManager] Unreadable-message reply not sent now: \(error.localizedDescription)") }
        unreadableReplyKeys.append(contentsOf: keys)
        if unreadableReplyKeys.count > Self.unreadableReplyKeyLimit {
            unreadableReplyKeys.removeFirst(unreadableReplyKeys.count - Self.unreadableReplyKeyLimit)
        }
    }

    /// Download an audio file / video note as a document (≤ 20 MB, the Bot
    /// API limit; larger → the existing oversize notice). Never transcribed.
    private func bufferTelegramAudioFile(fileId: String, fileSize: Int?, displayName: String, ext: String,
                                         referenced: Bool, details: String? = nil) async {
        if let declared = fileSize, declared > Self.telegramBotDownloadLimitBytes {
            await noteOversizedAttachment(name: displayName, sizeBytes: declared, referenced: referenced)
            return
        }
        statusMessage = referenced ? "Downloading referenced audio..." : "Downloading audio file..."
        do {
            let data = try await telegramService.downloadDocument(fileId: fileId)
            guard !interruptedReplay else { return }
            let fileName = "\(referenced ? "ref_" : "")\(UUID().uuidString.prefix(8)).\(ext)"
            let fileURL = documentsDirectory.appendingPathComponent(fileName)
            try PrivateStorage.writeAtomically(data, to: fileURL)
            if referenced {
                pendingReferencedDocuments.append((fileName: fileName, fileSize: data.count))
            } else {
                pendingDocuments.append((fileName: fileName, fileSize: data.count))
                let about = details.map { ", \(MarkerNeutralizer.escape($0))" } ?? ""
                pendingAttachmentNotes.append("[Audio file '\(MarkerNeutralizer.escape(displayName))'\(about) received as a file: \(fileURL.path) — not transcribed; use transcribe_media if the user asks about its content]")
            }
            print("[ConversationManager] Buffered audio file: \(fileName) (\(data.count) bytes)")
        } catch {
            guard !interruptedReplay else { return }
            await noteFailedAttachmentDownload(name: displayName, error: error, referenced: referenced)
        }
    }

    static func audioDisplayName(_ audio: TelegramAudio) -> String {
        if let name = audio.fileName, !name.isEmpty { return name }
        let title = [audio.performer, audio.title].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " – ")
        return title.isEmpty ? "audio file" : title
    }

    static func audioDetails(_ audio: TelegramAudio) -> String {
        var parts = [clockDuration(audio.duration)]
        let title = [audio.performer, audio.title].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " – ")
        if !title.isEmpty, title != audio.fileName { parts.append(title) }
        return parts.joined(separator: ", ")
    }

    static func clockDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// File extension from the original name, else the MIME type, else m4a.
    static func audioExtension(fileName: String?, mimeType: String?) -> String {
        let fromName = URL(fileURLWithPath: fileName ?? "").pathExtension.lowercased()
        if !fromName.isEmpty, fromName.count <= 5, fromName.allSatisfy({ $0.isLetter || $0.isNumber }) { return fromName }
        switch mimeType?.lowercased() {
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/ogg", "audio/opus": return "ogg"
        case "audio/x-wav", "audio/wav", "audio/wave": return "wav"
        case "audio/flac", "audio/x-flac": return "flac"
        default: return "m4a"
        }
    }

    /// A stored document's extension, from the sender's file name. The path is
    /// shown to the model and may end up in a shell command, so only plain
    /// letters and digits are kept.
    static func documentExtension(_ name: String) -> String {
        let kept = URL(fileURLWithPath: name).pathExtension.unicodeScalars
            .filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }.prefix(16)
        return kept.isEmpty ? "bin" : String(String.UnicodeScalarView(kept))
    }

    /// Sender filenames are labels for failure notices only. Keep the label on one line.
    private static func videoDisplayName(_ name: String?) -> String {
        let leaf = name?.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
        let label = leaf.components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
            .joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label != ".", label != ".." else { return "video" }
        return MarkerNeutralizer.escape(label)
    }

    func processUpdate(_ update: TelegramUpdate) async {
        guard !interruptedReplay else { return }
        // Clear any previous error when starting to process a new message
        error = nil

        if let query = update.callbackQuery {
            await processCallbackQuery(query, telegramUpdateId: update.updateId)
            return
        }
        
        guard let telegramMessage = update.message else {
            return
        }
        
        // Only process messages from the paired private chat, sent by the
        // paired user (TelegramPairing.acceptsPolledMessage: chat id, chat
        // type "private" and sender id must all match; fail closed).
        guard TelegramPairing.acceptsPolledMessage(
            chatId: telegramMessage.chat.id,
            chatType: telegramMessage.chat.type,
            fromId: telegramMessage.from?.id,
            pairedChatId: pairedChatId
        ) else {
            return
        }
        
        // Skip messages from the bot itself
        if telegramMessage.from?.isBot == true {
            return
        }

        // Record Telegram as the active user channel so command replies and
        // ambient output route here until the user writes on another channel.
        if let address = telegramAddress {
            noteUserActivity(on: address)
        }

        // Stage 4 (§28.6 S4-P2): a bot the owner created for this manager
        // (the default assistant; an extra takes the ordinary path).
        if let created = telegramMessage.managedBotCreated, managedBotsActiveHere {
            await handleManagedBotCreatedMessage(created, sender: telegramMessage.from)
            return
        }

        // Sign in with ChatGPT paste-back (SIWC plan §3.4): anything that
        // looks like a sign-in callback is held back here, before commands,
        // buffers, history, the mid-turn queue or the model — whether or not
        // a sign-in is waiting.
        if let text = telegramMessage.text, CallbackPaste.looksLikeCallback(text) {
            await interceptSIWCPaste(text, chatId: telegramMessage.chat.id, messageId: telegramMessage.messageId)
            return
        }
        // The same address as a photo/document caption: the whole message is
        // held back (its file is not taken either); the user is told why.
        if let caption = telegramMessage.caption, CallbackPaste.looksLikeCallback(caption) {
            await interceptSIWCPaste(caption, chatId: telegramMessage.chat.id, messageId: telegramMessage.messageId)
            return
        }

        if let text = telegramMessage.text,
           await handleControlCommandIfNeeded(text, telegramUpdateId: update.updateId) {
            return
        }
        
        // NOTE: messages arriving during an active turn are no longer dropped
        // here. They flow through the normal media/voice pipeline below and
        // dispatchUserTurn() queues them for mid-turn delivery to the model.

        // Per-update outcome (plan v2 §3.3 step 3): did THIS update add
        // anything (a buffered file, an attachment note, a trigger)? Counted
        // as a delta, never by looking at buffers an earlier update filled.
        let bufferedBefore = telegramBufferedItemCount

        // A replay can add context and referenced files before its own
        // download suspends. Keep earlier updates' buffers intact on unwind.
        var prior = Self.replayingTelegramUpdate
            ? (pendingImages, pendingDocuments, pendingReferencedImages, pendingReferencedDocuments,
               pendingForwardContext, pendingReplyContext, pendingAttachmentNotes) : nil
        defer {
            if let prior, interruptedReplay {
                (pendingImages, pendingDocuments, pendingReferencedImages, pendingReferencedDocuments,
                 pendingForwardContext, pendingReplyContext, pendingAttachmentNotes) = prior
            }
        }

        // Extract forward context if this is a forwarded message (accumulate with pending)
        if telegramMessage.isForwarded {
            var forwardSource = "unknown"
            
            if let origin = telegramMessage.forwardOrigin {
                forwardSource = origin.description
            } else if let fromUser = telegramMessage.forwardFrom {
                let name = [fromUser.firstName, fromUser.lastName].compactMap { $0 }.joined(separator: " ")
                forwardSource = name.isEmpty ? "a user" : name
            } else if let fromChat = telegramMessage.forwardFromChat {
                forwardSource = fromChat.title ?? "a chat"
            }
            
            let newForwardContext = "[Forwarded from \(forwardSource)]"
            if let existing = pendingForwardContext {
                pendingForwardContext = existing + "\n" + newForwardContext
            } else {
                pendingForwardContext = newForwardContext
            }
            print("[ConversationManager] User forwarded a message")
        }
        
        // Extract reply context if user is replying to a previous message
        if let replyToMsg = telegramMessage.replyToMessage {
            var replyContent = ""
            
            if let text = replyToMsg.text, !text.isEmpty {
                replyContent = text
            } else if let caption = replyToMsg.caption, !caption.isEmpty {
                replyContent = caption
            } else if replyToMsg.photo != nil {
                replyContent = "[Image]"
            } else if let doc = replyToMsg.document {
                replyContent = "[Document: \(doc.fileName ?? "file")]"
            } else if replyToMsg.voice != nil {
                replyContent = "[Voice message]"
            } else if let video = replyToMsg.video {
                replyContent = "[Video: \(video.duration)s]"
            } else if let audio = replyToMsg.audio {
                replyContent = "[Audio: \(MarkerNeutralizer.escape(Self.audioDisplayName(audio))), \(Self.clockDuration(audio.duration))]"
            } else if replyToMsg.audioState == .presentUndecodable {
                replyContent = "[Audio: unavailable]"
            } else if let note = replyToMsg.videoNote {
                replyContent = "[Video note: \(note.duration)s]"
            } else if replyToMsg.videoNoteState == .presentUndecodable {
                replyContent = "[Video note: unavailable]"
            }
            
            if !replyContent.isEmpty {
                let senderInfo: String
                if replyToMsg.from?.isBot == true {
                    senderInfo = "your previous message"
                } else {
                    senderInfo = "their previous message"
                }
                let newReplyContext = "[Replying to \(senderInfo): \"\(replyContent)\"]"
                if let existing = pendingReplyContext {
                    pendingReplyContext = existing + "\n" + newReplyContext
                } else {
                    pendingReplyContext = newReplyContext
                }
                print("[ConversationManager] User replied to a message (\(LogText.size(replyContent)))")
            }
            
            // Download attachments from replied-to message (add to pending referenced)
            if let photos = replyToMsg.photo, !photos.isEmpty {
                statusMessage = "Downloading referenced image..."
                let largestPhoto = photos.max(by: { $0.width * $0.height < $1.width * $1.height })!
                
                do {
                    let imageData = try await telegramService.downloadPhoto(fileId: largestPhoto.fileId)
                    guard !interruptedReplay else { return }
                    let fileName = "ref_\(UUID().uuidString.prefix(8)).jpg"
                    let fileURL = imagesDirectory.appendingPathComponent(fileName)
                    try PrivateStorage.writeAtomically(imageData, to: fileURL)
                    
                    pendingReferencedImages.append((fileName: fileName, fileSize: imageData.count))
                    print("[ConversationManager] Buffered referenced image: \(fileName) (\(imageData.count) bytes)")
                } catch {
                    guard !interruptedReplay else { return }
                    await noteFailedAttachmentDownload(name: "referenced photo", error: error, referenced: true)
                }
            }
            
            if let document = replyToMsg.document {
                let originalName = document.fileName ?? "document"

                if let declaredSize = document.fileSize, declaredSize > Self.telegramBotDownloadLimitBytes {
                    await noteOversizedAttachment(name: originalName, sizeBytes: declaredSize, referenced: true)
                } else {
                    statusMessage = "Downloading referenced document..."

                    do {
                        let documentData = try await telegramService.downloadDocument(fileId: document.fileId)
                        guard !interruptedReplay else { return }
                        let fileName = "ref_\(UUID().uuidString.prefix(8)).\(Self.documentExtension(originalName))"
                        let fileURL = documentsDirectory.appendingPathComponent(fileName)
                        try PrivateStorage.writeAtomically(documentData, to: fileURL)

                        pendingReferencedDocuments.append((fileName: fileName, fileSize: documentData.count))
                        print("[ConversationManager] Buffered referenced document: \(fileName) (\(documentData.count) bytes)")
                    } catch {
                        guard !interruptedReplay else { return }
                        await noteFailedAttachmentDownload(name: originalName, error: error, referenced: true)
                    }
                }
            }
            
            // Download referenced video if user replied to a video message
            if let video = replyToMsg.video {
                let displayName = video.fileName ?? "video"

                if let declaredSize = video.fileSize, declaredSize > Self.telegramBotDownloadLimitBytes {
                    await noteOversizedAttachment(name: displayName, sizeBytes: declaredSize, referenced: true)
                } else {
                    statusMessage = "Downloading referenced video..."

                    do {
                        let videoData = try await telegramService.downloadDocument(fileId: video.fileId)
                        guard !interruptedReplay else { return }
                        let ext: String
                        if let mimeType = video.mimeType {
                            switch mimeType {
                            case "video/mp4": ext = "mp4"
                            case "video/quicktime": ext = "mov"
                            case "video/webm": ext = "webm"
                            default: ext = "mp4"
                            }
                        } else {
                            ext = "mp4"
                        }
                        let fileName = "ref_\(UUID().uuidString.prefix(8)).\(ext)"
                        let fileURL = documentsDirectory.appendingPathComponent(fileName)
                        try PrivateStorage.writeAtomically(videoData, to: fileURL)

                        pendingReferencedDocuments.append((fileName: fileName, fileSize: videoData.count))
                        print("[ConversationManager] Buffered referenced video: \(fileName) (\(videoData.count) bytes)")
                    } catch {
                        guard !interruptedReplay else { return }
                        await noteFailedAttachmentDownload(name: displayName, error: error, referenced: true)
                    }
                }
            }

            // Referenced audio file / video note: a file, never transcribed.
            if let audio = replyToMsg.audio {
                await bufferTelegramAudioFile(fileId: audio.fileId, fileSize: audio.fileSize,
                                              displayName: Self.audioDisplayName(audio),
                                              ext: Self.audioExtension(fileName: audio.fileName, mimeType: audio.mimeType),
                                              referenced: true)
            } else if let note = replyToMsg.videoNote {
                await bufferTelegramAudioFile(fileId: note.fileId, fileSize: note.fileSize, displayName: "video note",
                                              ext: "mp4", referenced: true)
            }
        }
        
        guard !interruptedReplay else { return }
        // Determine what type of message this is and whether to trigger processing
        var triggerText: String? = nil
        
        // Text message → triggers processing
        if let text = telegramMessage.text, !text.isEmpty {
            triggerText = text
        }
        // Photo message
        else if let photos = telegramMessage.photo, !photos.isEmpty {
            statusMessage = "Downloading image..."
            
            let largestPhoto = photos.max(by: { $0.width * $0.height < $1.width * $1.height })!
            
            do {
                let imageData = try await telegramService.downloadPhoto(fileId: largestPhoto.fileId)
                guard !interruptedReplay else { return }
                
                let fileName = "\(UUID().uuidString.prefix(8)).jpg"
                let fileURL = imagesDirectory.appendingPathComponent(fileName)
                try PrivateStorage.writeAtomically(imageData, to: fileURL)
                
                // Also save to documents directory for email attachments
                let documentsFileURL = documentsDirectory.appendingPathComponent(fileName)
                try PrivateStorage.writeAtomically(imageData, to: documentsFileURL)
                
                pendingImages.append((fileName: fileName, fileSize: imageData.count))
                print("[ConversationManager] Buffered image: \(fileName) (\(imageData.count) bytes)")
            } catch {
                guard !interruptedReplay else { return }
                await noteFailedAttachmentDownload(name: "photo", error: error, referenced: false)
                self.error = "Failed to download image: \(error.localizedDescription)"
                statusMessage = "Image download failed"
            }

            // Caption triggers processing; no caption means buffer only
            if let caption = telegramMessage.caption, !caption.isEmpty {
                triggerText = caption
            }
        }
        // Voice message → transcription triggers processing
        else if let voice = telegramMessage.voice {
            let transcriptionProvider = currentVoiceTranscriptionProvider()
            statusMessage = transcriptionProvider == .openAI
                ? "Transcribing audio with \(MediaRouting.transcription.viaOpenRouter ? "OpenRouter" : "OpenAI")..."
                : "Transcribing audio locally..."
            
            // Every failure path below must TELL THE SENDER before returning.
            // These used to set a macOS-UI-only error string and silently drop
            // the message — from Telegram, indistinguishable from being ignored.
            do {
                let audioURL = try await telegramService.downloadVoiceFile(fileId: voice.fileId)
                defer { try? FileManager.default.removeItem(at: audioURL) }
                guard !interruptedReplay else { return }

                let result = await transcribeInboundVoice(at: audioURL, provider: transcriptionProvider)
                guard !interruptedReplay else { return }
                switch result {
                case .transcribed(let transcription):
                    triggerText = transcription
                    print("[ConversationManager] Transcribed voice (\(LogText.size(transcription)))")
                case .failed(let notice):
                    try? await sendText(notice)
                    return
                }
            } catch {
                guard !interruptedReplay else { return }
                self.error = "Failed to download voice file: \(error.localizedDescription)"
                statusMessage = "Voice download failed"
                try? await sendText("⚠️ I couldn't download your voice message from Telegram (\(error.localizedDescription)). Please try again or send it as text.")
                return
            }
        }
        // Document message
        else if let document = telegramMessage.document {
            let originalName = document.fileName ?? "document"

            if let declaredSize = document.fileSize, declaredSize > Self.telegramBotDownloadLimitBytes {
                // Telegram won't serve this file to a bot at all — skip the doomed download,
                // tell the user immediately, and let any caption still reach the agent.
                await noteOversizedAttachment(name: originalName, sizeBytes: declaredSize, referenced: false)
                statusMessage = "Document too large for Telegram bot download"
            } else {
                statusMessage = "Downloading document..."

                do {
                    let documentData = try await telegramService.downloadDocument(fileId: document.fileId)
                    guard !interruptedReplay else { return }

                    let fileName = "\(UUID().uuidString.prefix(8)).\(Self.documentExtension(originalName))"
                    let fileURL = documentsDirectory.appendingPathComponent(fileName)
                    try PrivateStorage.writeAtomically(documentData, to: fileURL)

                    pendingDocuments.append((fileName: fileName, fileSize: documentData.count))
                    print("[ConversationManager] Buffered document: \(fileName) (\(documentData.count) bytes)")
                } catch {
                    guard !interruptedReplay else { return }
                    await noteFailedAttachmentDownload(name: originalName, error: error, referenced: false)
                    self.error = "Failed to download document: \(error.localizedDescription)"
                    statusMessage = "Document download failed"
                }
            }

            // Caption triggers processing; no caption means buffer only
            if let caption = telegramMessage.caption, !caption.isEmpty {
                triggerText = caption
            }
        }
        // Audio file (.m4a/.mp3 from Files) or round video note: a FILE, like
        // a document — never transcribed automatically (owner rule: only
        // voice notes are). The agent transcribes it with transcribe_media
        // when asked. A malformed field still gets a visible outcome.
        else if let audio = telegramMessage.audio {
            await bufferTelegramAudioFile(fileId: audio.fileId, fileSize: audio.fileSize,
                                          displayName: Self.audioDisplayName(audio),
                                          ext: Self.audioExtension(fileName: audio.fileName, mimeType: audio.mimeType),
                                          referenced: false, details: Self.audioDetails(audio))
            if let caption = telegramMessage.caption, !caption.isEmpty { triggerText = caption }
        }
        else if telegramMessage.audioState == .presentUndecodable {
            await noteUnavailableAttachment(
                name: "audio file",
                detail: "Telegram sent it in a form Briglia could not read.",
                notifyUser: "⚠️ I couldn't read the audio file you sent (Telegram delivered it in an unexpected form). Please send it again as a file (📎 → File).")
            if let caption = telegramMessage.caption, !caption.isEmpty { triggerText = caption }
        }
        else if let note = telegramMessage.videoNote {
            await bufferTelegramAudioFile(fileId: note.fileId, fileSize: note.fileSize, displayName: "video note",
                                          ext: "mp4", referenced: false, details: "\(note.duration)s round video")
            if let caption = telegramMessage.caption, !caption.isEmpty { triggerText = caption }
        }
        else if telegramMessage.videoNoteState == .presentUndecodable {
            await noteUnavailableAttachment(
                name: "video note",
                detail: "Telegram sent it in a form Briglia could not read.",
                notifyUser: "⚠️ I couldn't read the video note you sent (Telegram delivered it in an unexpected form). Please send it again as a file (📎 → File).")
            if let caption = telegramMessage.caption, !caption.isEmpty { triggerText = caption }
        }
        // Video message - treated as a document for storage and email purposes
        else if let video = telegramMessage.video {
            let displayName = Self.videoDisplayName(video.fileName)

            if let declaredSize = video.fileSize, declaredSize > Self.telegramBotDownloadLimitBytes {
                await noteOversizedAttachment(name: displayName, sizeBytes: declaredSize, referenced: false)
                statusMessage = "Video too large for Telegram bot download"
            } else {
                statusMessage = "Downloading video..."

                do {
                    let videoData = try await telegramService.downloadDocument(fileId: video.fileId)
                    guard !interruptedReplay else { return }

                    // Only the MIME allowlist influences the generated storage name.
                    let ext: String
                    if let mimeType = video.mimeType {
                        switch mimeType {
                        case "video/mp4": ext = "mp4"
                        case "video/quicktime": ext = "mov"
                        case "video/webm": ext = "webm"
                        case "video/x-matroska": ext = "mkv"
                        default: ext = "mp4"
                        }
                    } else {
                        ext = "mp4"
                    }

                    let fileName = "\(UUID().uuidString).\(ext)"
                    let fileURL = documentsDirectory.appendingPathComponent(fileName)
                    try PrivateStorage.writeAtomically(videoData, to: fileURL)

                    pendingDocuments.append((fileName: fileName, fileSize: videoData.count))
                    print("[ConversationManager] Buffered video: \(fileName) (\(videoData.count) bytes, \(video.duration)s, \(video.width)x\(video.height))")
                } catch {
                    guard !interruptedReplay else { return }
                    await noteFailedAttachmentDownload(name: displayName, error: error, referenced: false)
                    self.error = "Failed to download video: \(error.localizedDescription)"
                    statusMessage = "Video download failed"
                }
            }

            // Caption triggers processing; no caption means buffer only
            if let caption = telegramMessage.caption, !caption.isEmpty {
                triggerText = caption
            }
        }
        
        // Helpers may have suspended. Stop before replying, consuming any
        // pending data or handing a caption to the durable inbound core.
        guard !interruptedReplay else { return }
        // If no trigger text, just show status and return (media is buffered)
        guard let promptText = triggerText else {
            // Safety net (plan v2 §3.3 step 5): THIS update produced nothing
            // and carried a user-content kind Briglia cannot read → one
            // visible reply instead of silence.
            if telegramBufferedItemCount == bufferedBefore, !telegramMessage.unreadableKinds.isEmpty {
                await replyUnreadableTelegramMessage(telegramMessage, updateId: update.updateId)
            }
            let imageCount = pendingImages.count
            let docCount = pendingDocuments.count
            if imageCount > 0 || docCount > 0 {
                var parts: [String] = []
                if imageCount > 0 { parts.append("\(imageCount) image\(imageCount > 1 ? "s" : "")") }
                if docCount > 0 { parts.append("\(docCount) file\(docCount > 1 ? "s" : "")") }
                statusMessage = "📎 \(parts.joined(separator: ", ")) waiting for your message..."
            }
            return
        }
        
        // Build message content with forward and reply context
        var messageContent = promptText
        if let fwdContext = pendingForwardContext {
            messageContent = fwdContext + "\n\n" + messageContent
        }
        if let replyCtx = pendingReplyContext {
            messageContent = replyCtx + "\n\n" + messageContent
        }
        if !pendingAttachmentNotes.isEmpty {
            messageContent = pendingAttachmentNotes.joined(separator: "\n") + "\n\n" + messageContent
        }
        
        // Combine all pending media into the normalized item; its origin is
        // stated here, by the adapter.
        let item = InboundItem(
            content: messageContent,
            images: pendingImages,
            documents: pendingDocuments,
            referencedImages: pendingReferencedImages,
            referencedDocuments: pendingReferencedDocuments,
            voice: telegramMessage.voice != nil,
            origin: telegramAddress
        )
        
        // From here the item owns the buffers, even if delivery later suspends.
        prior = nil
        // Clear all buffers
        pendingImages.removeAll()
        pendingDocuments.removeAll()
        pendingReferencedImages.removeAll()
        pendingReferencedDocuments.removeAll()
        pendingForwardContext = nil
        pendingReplyContext = nil
        pendingAttachmentNotes.removeAll()
        
        _ = await acceptInbound(item, via: telegramInboundTransport(messageId: telegramMessage.messageId))
    }

    /// Telegram's entry to the transport-neutral core for a message that is
    /// already built (the selftest seam `_testDispatchUser`).
    func dispatchUserTurn(_ userMessage: Message, telegramMessageId: Int? = nil) async {
        _ = await acceptInbound(InboundItem(message: userMessage),
                                via: telegramInboundTransport(messageId: telegramMessageId))
    }

    /// What Telegram does at the fixed points of the core (`acceptInbound`).
    func telegramInboundTransport(messageId telegramMessageId: Int?) -> InboundTransport {
        InboundTransport(
            // The update stays unconfirmed: the polling loop reads this flag
            // after `processUpdate` and enters the durability stall.
            notDurablyAccepted: { [self] in
                inboundDurabilityFailure = true
            },
            heldUntilHistoryLoads: { [self] userMessage in
                if !historyHoldNoticeSent {
                    historyHoldNoticeSent = true
                    try? await sendText(Self.historyHoldNotice)
                } else if userMessage.kind == .userText, let telegramMessageId, let chatId = pairedChatId {
                    let service = telegramService
                    Task { try? await service.setMessageReaction(chatId: chatId, messageId: telegramMessageId, emoji: "👀") }
                }
            },
            refusedHeldQueueUnreadable: { [self] in
                if !heldQueueRefusalNoticeSent {
                    heldQueueRefusalNoticeSent = true
                    try? await sendText(Self.heldQueueRefusalNotice)
                }
            },
            // A silent 👀 reaction, one attempt, errors ignored, never parked.
            queuedForRunningTurn: { [self] userMessage in
                if userMessage.kind == .userText, let telegramMessageId, let chatId = pairedChatId {
                    let service = telegramService
                    Task { try? await service.setMessageReaction(chatId: chatId, messageId: telegramMessageId, emoji: "👀") }
                }
            }
        )
    }
}
