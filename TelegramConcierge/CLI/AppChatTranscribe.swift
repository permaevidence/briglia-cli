import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct AppChatTranscribe: Decodable {
    let ref: String
    let id: UUID
    let target: AppChatTarget
    let epoch: Int
    let path: String

    var audio: URL { URL(fileURLWithPath: path) }
    var sidecar: URL { audio.deletingPathExtension().appendingPathExtension("transcript.json") }

    struct Saved: Codable {
        let id: UUID
        let target: AppChatTarget
        let epoch: Int
        let text: String
    }

    enum Code: String, CaseIterable {
        case malformed, replaced, unsettled, file, provider, failed, empty, disk

        func explanation(_ language: String) -> String {
            func l(_ en: String, _ it: String) -> String { language == "it" ? it : en }
            switch self {
            case .malformed: return l("Invalid transcription request.", "Richiesta di trascrizione non valida.")
            case .replaced: return l("The assistant or conversation has changed.", "L’assistente o la conversazione è cambiata.")
            case .unsettled: return l("The conversation is not ready.", "La conversazione non è pronta.")
            case .file: return l("The recording is missing, unreadable, empty or larger than 50 MiB.",
                                 "La registrazione è mancante, illeggibile, vuota o supera 50 MiB.")
            case .provider: return l("Set up a voice provider first.", "Configura prima un servizio di trascrizione.")
            case .failed: return l("Transcription failed.", "Trascrizione non riuscita.")
            case .empty: return l("No speech was detected.", "Nessuna voce rilevata.")
            case .disk: return l("The transcript could not be saved.", "Non è stato possibile salvare la trascrizione.")
            }
        }
    }

    enum Result {
        case transcript(String)
        case refused(Code, charged: Bool)

        var charged: Bool {
            if case .refused(_, let charged) = self { return charged }
            return true
        }

        func event(ref: String?, id: String?, language: String = MenuEnvironment.defaultLanguage()) -> AppChatWire.Event {
            var fields: AppChatWire.Event = [:]
            fields["ref"] = ref
            fields["id"] = id
            switch self {
            case .transcript(let text):
                fields["type"] = "transcript"
                fields["text"] = text
            case .refused(let code, let charged):
                fields["type"] = "nack"
                fields["outcome"] = "refused"
                fields["code"] = code.rawValue
                fields["retry"] = false
                fields["charged"] = charged
                fields["error"] = code.explanation(language)
            }
            return fields
        }
    }

    static func decode(_ data: Data) -> Self? {
        guard let request = try? JSONDecoder().decode(Self.self, from: data),
              !request.ref.isEmpty, !request.target.profile.isEmpty, !request.target.generation.isEmpty,
              request.path.hasPrefix("/"), !request.path.utf8.contains(0) else { return nil }
        return request
    }

    func saved() -> Saved? {
        var info = stat()
        guard lstat(sidecar.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let bytes = try? Data(contentsOf: sidecar),
              let saved = try? JSONDecoder().decode(Saved.self, from: bytes),
              saved.id == id, saved.target == target, saved.epoch == epoch,
              !saved.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return saved
    }

    @MainActor func recognize() async -> Result {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= off_t(AppChatSocketServer.maxVoiceBytes),
              access(path, R_OK) == 0 else { return .refused(.file, charged: false) }
        let route = MediaRouting.transcription
        guard !route.key.isEmpty else { return .refused(.provider, charged: false) }
        do {
            let text = try await OpenAITranscriptionService.forAppTranscript.transcribeAudioFile(
                url: audio, apiKey: route.key, prompt: TranscriptionVocabulary.chatHint(), endpoint: .init(route))
            return .transcript(text)
        } catch let error as OpenAITranscriptionService.TranscriptionServiceError {
            return .refused(error.noSpeech ? .empty : .failed, charged: error.mayHaveSent)
        } catch {
            return .refused(.failed, charged: true)
        }
    }
}
