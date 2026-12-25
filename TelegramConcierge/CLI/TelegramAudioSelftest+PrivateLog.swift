import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// What a person says, sends and gets stays in the chat. The log says only
/// that it happened.
extension MidturnHarness {
    func tgPrivateLogSection() async throws {
        let api = TGFakeBotAPI(), transcription = TGFakeTranscription()
        let manager = await tgManager(api: api, transcription: transcription)
        let said = "violet harbour tomorrow", earlier = "amber lantern doctor", answer = "silver compass"
        let described = "crimson orchard invoice", file = "copper-meadow.pdf"
        transcription.text = said
        api.files["voice-log"] = Data(repeating: 3, count: 512)
        server.clear(); server.script([Self.chatText(answer)])
        let log = try await logged {
            await manager._testProcessUpdate(Self.tgUpdate(9101, [
                "voice": ["file_id": "voice-log", "file_unique_id": "uvl", "duration": 4, "mime_type": "audio/ogg", "file_size": 512],
                "reply_to_message": ["message_id": 5, "date": 0, "chat": ["id": Self.tgChatId, "type": "private"], "text": earlier]]))
            _ = await manager._testAwaitIdle(timeout: 30)
            await FileDescriptionService.shared.save(filename: file, description: described)
            await FileDescriptionService.shared.saveMultiple([file: described])
        }
        let turn = manager._testMessages.first { $0.role == .user }?.content ?? ""
        let answered = manager._testMessages.contains { $0.role == .assistant && $0.content.contains(answer) }
        check("PL1 the voice message and the message it answers reach the turn, and the log says that they came",
              turn.contains(said) && turn.contains(earlier) && answered
                && log.contains("Transcribed voice") && log.contains("User replied to a message") && log.contains("Saved a description"), log)
        let folder = StoragePaths.dataRoot.appendingPathComponent("logs").path
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).compactMap {
            FileManager.default.contents(atPath: folder + "/" + $0).map { String(decoding: $0, as: UTF8.self) }
        }
        let found = [said, earlier, answer, described, "copper-meadow"].filter { words in ([log] + files).contains { $0.contains(words) } }
        check("PL2 none of the words are in the log: not said, answered, described or in a file name", found.isEmpty, "\(found)\n\(log)")
        TelegramBotService.transportOverrideForTesting = nil
        OpenAITranscriptionService.overrideForTesting = nil
    }

    /// Everything this process prints meanwhile.
    private func logged(_ work: @MainActor () async -> Void) async throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("printed-\(UUID().uuidString)")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: file) }
        let before = [STDOUT_FILENO, STDERR_FILENO].map { ($0, dup($0)) }
        fflush(stdout); fflush(stderr)
        for (number, _) in before { dup2(fd, number) }
        close(fd)
        await work()
        fflush(stdout); fflush(stderr)
        for (number, saved) in before { dup2(saved, number); close(saved) }
        return try String(contentsOf: file, encoding: .utf8)
    }
}
