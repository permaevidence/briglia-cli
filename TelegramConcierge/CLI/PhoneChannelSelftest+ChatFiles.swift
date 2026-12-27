import ArgumentParser
import BrigliaLink
import Foundation

private actor ChatFileChannel: ChatChannel {
    nonisolated let kind: ChannelKind
    var names = [String]()
    init(_ kind: ChannelKind) { self.kind = kind }
    func sendText(chatId: String, text: String) async throws { names.append(text) }
    func sendPhoto(chatId: String, imageData: Data, caption: String?, mimeType: String) async throws {
        names.append(String(decoding: imageData, as: UTF8.self))
    }
    func sendDocument(chatId: String, documentData: Data, filename: String, caption: String?, mimeType: String) async throws {
        names.append(String(decoding: documentData, as: UTF8.self))
        if caption == "refused" { throw URLError(.cannotConnectToHost) }
    }
}

extension SubmitTest {
    func audience() async throws {
        let phone = ChatFileChannel(.phone), telegram = ChatFileChannel(.telegram)
        manager._svRegisterChannel(phone)
        manager._svRegisterChannel(telegram)
        manager.pairedChatId = nil
        let terminal = ConversationManager.appChannelAddress
        let mobile = PhoneLinkService.address
        for mode in ["Mac", "phone", "batch", "terminal", "reminder", "alarm"] {
            let client = try await Peer.open()
            try check(client.hello["turn_started"] == nil, "idle clock")
            let gate = TransportFlag()
            defer { gate.turnOff() }
            manager._svSetLastUserAddress(mode == "alarm" ? MidturnHarness.inboundTelegramOrigin : nil)
            manager.turnResponseForTesting = { [weak manager] in
                guard let manager, let run = manager.activeRunId else { throw ExitCode(2) }
                while gate.isOn { try await Task.sleep(nanoseconds: 5_000_000) }
                let destination = manager.activeTurnTriggerMessage?.originChannel ?? manager.replyAddress
                try await manager.deliverAgentMidTurnMessage("progress", for: run, to: destination)
                return .init(finalText: "answer", finalReasoning: nil, finalReasoningDetails: nil, compactToolLog: nil,
                             toolInteractions: [], accessedProjects: nil, measuredToolTokens: nil, measuredUserTokens: nil,
                             measuredAssistantTokens: nil, measuredAssistantCompletionTokens: nil, editedFilePaths: [],
                             generatedFilePaths: [], subagentSessionEvents: [])
            }
            let start = Date().timeIntervalSince1970
            let question = Message(role: .user, content: mode, originChannel: mode == "terminal" ? terminal : mobile)
            switch mode {
            case "Mac":
                try await peer.expect(request(), "accepted")
            case "batch":
                var first = Message(role: .user, content: "Mac batch", originChannel: terminal)
                first.submission = .voice
                manager.pendingMidTurnMessages = [first, question]
                manager.drainQueuedFollowUp()
            case "reminder", "alarm":
                manager._testStartTurn(for: Message(role: .user, content: mode, kind: .reminderFired))
            default: manager._testStartTurn(for: question)
            }
            let connected = try await Peer.open()
            guard let since = connected.hello["turn_started"] as? Double, since >= start, since <= Date().timeIntervalSince1970
            else { throw ValidationError("missing turn start in hello") }
            manager.statusMessage = "clock " + mode
            let status = try await connected.read("status")
            try check(status["turn_started"] as? Double == since, "status clock changed")
            gate.turnOff()
            try check(await manager._testAwaitIdle(timeout: 20), "turn did not finish")
            let meant = ["Mac", "batch", "reminder"].contains(mode)
            for expected in ["progress", "answer"] {
                let event = try await connected.read("message")
                try check(event["text"] as? String == expected && event["for"] as? String == (meant ? "app" : nil),
                          "wrong live audience for \(mode) \(expected)")
            }
            let page = try await connected.page()
            let rows = page["messages"] as? [Event] ?? []
            try check(!rows.isEmpty && rows.allSatisfy { $0["for"] == nil }, "live audience in history")
            if mode == "batch" {
                try check(rows.contains { $0["text"] as? String == "Mac batch" && $0["voice"] as? Bool == true },
                          "missing recording")
            }
        }
        try check(await phone.names == ["progress", "answer", "progress", "answer"], "phone routing changed")
        try check(await telegram.names == ["progress", "answer"], "reminder routing changed")
        manager._testSetActiveRunPlaceholder(true)
        ConversationManager.phoneVoiceTranscriberForTesting = { _ in .transcribed("spoken on phone") }
        defer {
            manager._testSetActiveRunPlaceholder(false)
            ConversationManager.phoneVoiceTranscriberForTesting = nil
        }
        let observer = try await Peer.open()
        let note = PhoneInboundFile(carrierID: UUID().uuidString, itemID: "one", device: "phone", bytes: [1, 2],
                                    mimeType: "audio/mp4", name: "voice.m4a", fileClass: .voice, attachedTo: nil)
        _ = await manager.savePhoneFile(note)
        let event = try await observer.read("message")
        let stored = try disk(manager.pendingMidTurnFileURL)
        try check(event["voice"] as? Bool == true && event["text"] as? String == "spoken on phone" &&
                  stored.last?.voice == true && stored.last?.submission == nil, "phone recording origin lost")
        let bytes = try Data(contentsOf: manager.conversationFileURL)
        try check(!String(decoding: bytes, as: UTF8.self).contains("notifyApp"), "live flag saved")
    }

    func fileWire(_ h: MidturnHarness) async throws {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let user = Message(role: .user, content: "question", timestamp: date)
        var answer = Message(role: .assistant, content: "answer", timestamp: date)
        let marker = MarkerNeutralizer.reservedPrefix + "display-only"
        let file = Message.SentFile(name: marker, storedName: "copy.pdf", size: 15, mimeType: "application/pdf", caption: marker)
        func body(_ messages: [Message]) async throws -> Data {
            h.server.clear()
            _ = try await manager.openRouterService.generateResponse(
                messages: messages, imagesDirectory: manager.imagesDirectory, documentsDirectory: manager.documentsDirectory,
                turnStartDate: date, lane: .main)
            guard h.server.completeRequests.count == 1, let request = h.server.completeRequests.first
            else { throw ValidationError("missing provider capture") }
            return request.body
        }
        let plain = try await body([user, answer])
        answer.sentFiles = [file]
        try check(try await body([user, answer]) == plain, "sent file changed the model request")
        var separate = Message(role: .assistant, content: "", timestamp: date)
        separate.sentFiles = [file]
        try check(try await body([user, answer, separate]) == plain, "file-only row reached the model")
        var own = Message(role: .assistant, content: "", documentFileNames: ["first.pdf"])
        own.sentFiles = [file]
        let event = AppChatSocketServer.renderMessageEvent(own, queued: false)
        try check(event?["documents"] as? [String] == ["first.pdf", "copy.pdf"] && event?["sentFiles"] == nil,
                  "wire names or order changed")
    }

    func sentFiles(failCopy: Bool) async throws {
        let image = home.appendingPathComponent("photo.png")
        let doc = home.appendingPathComponent("report.pdf")
        let directory = manager.documentsDirectory
        if failCopy {
            try FileManager.default.removeItem(at: directory)
            try Data().write(to: directory)
        }
        @MainActor func queue(_ url: URL, _ text: String, caption: String) async throws {
            try Data(text.utf8).write(to: url)
            let data = try AppChatWire.encode(["file_path": url.path, "caption": caption])
            let call = ToolCall(id: UUID().uuidString, type: "function", function: FunctionCall(
                name: "send_document_to_chat", arguments: String(decoding: data, as: UTF8.self)))
            let answer = await manager.toolExecutor.executeSendDocumentToChat(call)
            try check(answer.contains("will be sent"), "tool refused file")
        }
        @MainActor func queueFiles() async throws {
            try await queue(image, "image", caption: "picture")
            try await queue(doc, "original", caption: "refused")
            try await queue(doc, "changed", caption: "report")
        }
        var urls = [URL]()
        var contents = [Data]()
        for kind in [ChannelKind.telegram, .phone] {
            let channel = ChatFileChannel(kind)
            manager._svRegisterChannel(channel)
            let target = ChannelAddress(kind: kind, chatId: "123")
            for middle in [true, false] {
                let observer = try await Peer.open()
                if middle {
                    // Exercise the drain before an assistant row exists.
                    let run = UUID()
                    manager.activeRunId = run
                    try await queueFiles()
                    try check(try await manager.deliverTurnMedia(run, to: target, messageID: nil), "lost run")
                    manager.activeRunId = nil
                } else {
                    manager.turnResponseForTesting = {
                        try await queueFiles()
                        return .init(finalText: "answer", finalReasoning: nil, finalReasoningDetails: nil, compactToolLog: nil,
                                     toolInteractions: [], accessedProjects: nil, measuredToolTokens: nil, measuredUserTokens: nil,
                                     measuredAssistantTokens: nil, measuredAssistantCompletionTokens: nil, editedFilePaths: [],
                                     generatedFilePaths: [], subagentSessionEvents: [])
                    }
                    manager._testStartTurn(for: Message(role: .user, content: "send", kind: .reminderFired, originChannel: target))
                    try check(await manager._testAwaitIdle(timeout: 20), "file turn did not finish")
                    manager.turnResponseForTesting = nil
                    let text = try await observer.read("message")
                    try check(text["text"] as? String == "answer" && text["id"] as? String == manager.messages.last?.id.uuidString,
                              "file created a second reply")
                }
                guard let row = manager.messages.last, let files = row.sentFiles, !files.isEmpty else {
                    throw ValidationError("no file row")
                }
                try check(row.sentFilesOnly == middle, "wrong file owner")
                let event = try await observer.read("message")
                try check(event["id"] as? String == row.id.uuidString && event["images"] as? [String] == [files[0].storedName] &&
                          files[0].name == "photo.png" &&
                          files[0].storedName.hasPrefix("ada-") && files[0].storedName.hasSuffix(".png"), "wrong photo")
                let shown = (middle ? [] : ["answer"]) + (failCopy ? ["picture"] : ["picture", "refused", "report"])
                try check(event["text"] as? String == shown.joined(separator: "\n\n") &&
                          row.content == (middle ? "" : "answer"), "captions not shown, or saved as the answer")
                if failCopy {
                    try check(files.count == 1 && event["documents"] == nil, "broken copy displayed")
                    continue
                }
                try check(files.count == 3 && files.map(\.caption) == ["picture", "refused", "report"] &&
                          files[1].storedName != files[2].storedName &&
                          event["documents"] as? [String] == [files[1].storedName, files[2].storedName], "document names")
                for (file, text) in zip(files, ["image", "original", "changed"]) {
                    let folder = file.mimeType.hasPrefix("image/") ? manager.imagesDirectory : directory
                    let url = folder.appendingPathComponent(file.storedName)
                    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                    try check(try Data(contentsOf: url) == Data(text.utf8) && file.size == text.utf8.count &&
                              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600, "wrong copy")
                    urls.append(url)
                    contents.append(Data(text.utf8))
                }
            }
            let expected = ["image", "original", "changed"]
            try check(await channel.names == expected + ["answer"] + expected, "copy failure changed sending")
        }
        if failCopy { return }

        // A quiet reminder has a stored outcome but no visible text.
        let silent = Message(role: .assistant, content: BackgroundReply.marker)
        manager._svSetLastUserAddress(nil)
        manager.pairedChatId = nil
        manager.turnResponseForTesting = {
            try await queue(doc, "local", caption: "reminder")
            return .init(finalText: silent.content, finalReasoning: nil, finalReasoningDetails: nil, compactToolLog: nil,
                         toolInteractions: [], accessedProjects: nil, measuredToolTokens: nil, measuredUserTokens: nil,
                         measuredAssistantTokens: nil, measuredAssistantCompletionTokens: nil, editedFilePaths: [],
                         generatedFilePaths: [], subagentSessionEvents: [])
        }
        let observer = try await Peer.open()
        manager._testStartTurn(for: Message(role: .user, content: "alarm", kind: .reminderFired))
        try check(await manager._testAwaitIdle(timeout: 20), "reminder never finished")
        manager.turnResponseForTesting = nil
        let live = try await observer.read("message")
        try check(live["for"] as? String == "app" && live["documents"] != nil, "missing local delivery")
        let event = try await peer.page()
        let rows = event["messages"] as? [Event] ?? []
        try check(rows.count == 5 && rows.last?["text"] as? String == "reminder" && rows.last?["documents"] != nil,
                  "reminder file missing or control text leaked")
        guard let local = manager.messages.last?.sentFiles?.first else { throw ValidationError("missing local file") }
        urls.append(directory.appendingPathComponent(local.storedName))
        contents.append(Data("local".utf8))
        try check(Set(urls).count == 13, "two copies share a name")
        let original = try disk(manager.conversationFileURL)
        var voice = Message(role: .user, content: "voice")
        voice.submission = .voice
        let telegramVoice = InboundItem(content: "recording", voice: true, origin: MidturnHarness.inboundTelegramOrigin).message
        let archived = (original + [voice, telegramVoice]).map(ConversationArchiveService.sanitizedForArchive)
        try check(archived.dropLast(2).map(\.sentFiles) == original.map(\.sentFiles), "archive dropped files")
        let part = try archive.chunk(archived, in: archive.folder)
        try archive.publish([part], in: archive.folder)
        manager.messages = []
        try check(manager.saveConversation(), "archive transfer")
        manager.cleanupOrphanedToolAttachmentSnapshots()
        let unfinished = directory.appendingPathComponent(".sending-" + UUID().uuidString)
        let own = directory.appendingPathComponent(".sending-notes.txt")
        for url in [unfinished, own] { try Data("x".utf8).write(to: url) }
        SentFileCopy.removeUnfinished(in: directory)
        try check(!FileManager.default.fileExists(atPath: unfinished.path) && FileManager.default.fileExists(atPath: own.path) &&
                  urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "wrong file cleaned up")
        let backup = home.appendingPathComponent("sent.mind")
        try await MindExportService.shared.exportMind(to: backup)
        _ = await manager.deleteAllMemory()
        try check(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "copies survived deletion")
        _ = await manager.performMindImport(from: backup)
        for (url, bytes) in zip(urls, contents) {
            try check(try Data(contentsOf: url) == bytes, "import lost file")
        }
        let after = try await Peer.open()
        let page = try await after.page()
        let restored = page["messages"] as? [Event] ?? []
        try check(restored.count == 7 && restored.suffix(2).allSatisfy { $0["voice"] as? Bool == true } &&
                  restored.dropLast(2).compactMap { $0["documents"] as? [String] } == rows.compactMap { $0["documents"] as? [String] },
                  "archived attachments or voice labels lost after import")
    }
}
