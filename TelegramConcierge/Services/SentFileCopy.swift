import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The tool read the bytes before it queued the send. The path might
/// already hold a different file by the time the channel gets them.
struct SentFileCopy {
    let temporary: URL
    let name: String
    let size: Int
    let mimeType: String
    let caption: String?

    private static let staging = ".sending-"

    /// What a process that ended while copying left behind.
    static func removeUnfinished(in directory: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix(staging) && UUID(uuidString: String(name.dropFirst(staging.count))) != nil {
            unlink(directory.appendingPathComponent(name).path)
        }
    }

    static func stage(_ file: ToolExecutor.QueuedDocument, caption: String?, in directory: URL) -> Self? {
        let temporary = directory.appendingPathComponent(staging + UUID().uuidString)
        if !clone(file.source, to: temporary, matching: file.data) {
            do {
                try PrivateStorage.writeExclusive(file.data, to: temporary)
            } catch {
                unlink(temporary.path)
                failed()
                return nil
            }
        }
        return Self(temporary: temporary, name: file.filename, size: file.data.count,
                    mimeType: file.mimeType, caption: caption)
    }

    private static func clone(_ source: URL, to url: URL, matching data: Data) -> Bool {
        let input = open(source.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { return false }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == off_t(data.count) else { return false }
        #if canImport(Darwin)
        guard fclonefileat(input, AT_FDCWD, url.path, 0) == 0 else { return false }
        let output = open(url.path, O_RDONLY | O_CLOEXEC)
        let cloned = output >= 0 && fchmod(output, 0o600) == 0 && PrivateStorage.clearExtendedACL(fd: output)
        if output >= 0 { close(output) }
        #else
        let output = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard output >= 0 else { return false }
        // Linux FICLONE takes the source descriptor as its argument.
        let cloned = ioctl(output, 0x40049409, input) == 0 && fsync(output) == 0
        close(output)
        #endif
        if cloned, let bytes = try? Data(contentsOf: url, options: .mappedIfSafe), bytes == data { return true }
        unlink(url.path)
        return false
    }

    static func failed() {
        print("[Chat] Could not keep a copy of an outgoing file.")
    }

    @MainActor func publish(_ manager: ConversationManager) -> Message.SentFile? {
        let directory = temporary.deletingLastPathComponent()
        let proposed = mimeType.hasPrefix("image/") ? ConversationManager.appPhotoName(mimeType) : name
        // An inbound file may claim the same name between the lookup and
        // publication. Never overwrite it. Linking the staged inode adds no copy.
        for _ in 0..<5 {
            let stored = manager.uniqueFileName(proposed, in: directory)
            if link(temporary.path, directory.appendingPathComponent(stored).path) == 0 {
                return .init(name: name, storedName: stored, size: size, mimeType: mimeType, caption: caption)
            }
            if errno != EEXIST { break }
        }
        Self.failed()
        return nil
    }
}

extension ConversationManager {
    func finishSentFiles(_ copies: [Task<SentFileCopy?, Never>], messageID: UUID?, generation: UInt64, notify: Bool) async {
        guard !copies.isEmpty else { return }
        var staged = [SentFileCopy]()
        for copy in copies {
            if let file = await copy.value { staged.append(file) }
        }
        defer { for file in staged { unlink(file.temporary.path) } }
        guard generation == archiveGeneration, !replacingChatHistory else { return }
        let files = staged.compactMap { $0.publish(self) }
        guard !files.isEmpty else { return }
        if let messageID, let index = messages.lastIndex(where: { $0.id == messageID && $0.role == .assistant }) {
            messages[index].sentFiles = (messages[index].sentFiles ?? []) + files
        } else {
            var row = Message(role: .assistant, content: "")
            row.sentFiles = files
            row.notifyApp = notify
            messages.append(row)
        }
        saveConversation()
    }
}
