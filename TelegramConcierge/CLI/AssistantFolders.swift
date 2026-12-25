import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The two private folders of an extra, for every way to delete one. Never
/// a path from a request, its settings or a journal. No disk or file number
/// is kept: a restart or a restored backup can change them, and a deletion
/// that was decided must still come to its end.
enum AssistantFolders {
    typealias Refusal = AssistantLifecycle.Refusal

    // Never the id of an assistant, and new for each folder.
    private static let aside = ".deleted-"

    static func of(_ name: String) -> [URL] {
        let config = AssistantProfile.extraConfigRoot(name)
        let data = AssistantProfile.extraDataRoot(name)
        return config.path == data.path ? [config] : [config, data]
    }

    private static func path(_ file: URL) -> String { file.standardizedFileURL.resolvingSymlinksInPath().path + "/" }

    /// False when nothing is there. Anything but a folder of ours is refused.
    static func present(_ url: URL, linked: Bool = false) throws -> Bool {
        var info = stat()
        guard linked ? HostDir.followed(url.path, &info) : lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw Refusal(.unavailable)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw Refusal(.unavailable)
        }
        return true
    }

    /// Asked again before every step. Real folders in the place that belongs
    /// to this assistant, apart from all that the first assistant and the
    /// others have. Either may be gone already. The folder of all extras may
    /// be a link: people move that part to another disk.
    static func check(_ doc: AssistantRegistry.Document, _ name: String) throws {
        guard AssistantProfile.isUsableExtraName(name), doc.record(name) != nil else { throw Refusal(.invalid) }
        let extras = doc.records.map(\.name).filter { $0 != AssistantProfile.defaultName }
        let others = [MachinePaths.defaultDataRoot(), MachinePaths.defaultConfigRoot(), MachinePaths.sharedRoot()]
            + extras.filter { $0 != name }.flatMap(of)
        for url in of(name) {
            guard try present(url.deletingLastPathComponent(), linked: true), try present(url) else { continue }
            guard ProviderAccounts.distinctFromMain(url), others.allSatisfy({
                !path(url).hasPrefix(path($0)) && !path($0).hasPrefix(path(url))
            }), homeInside(url, of: extras) == nil else { throw Refusal(.unavailable) }
        }
        // Another folder that was put in its place is not this assistant.
        guard try present(AssistantProfile.extraConfigRoot(name)) else { return }
        var info = stat()
        guard lstat(AssistantProfile.metadataURL(name).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG
        else { throw Refusal(.unavailable) }
    }

    /// The work folder of an assistant that would go with this one.
    static func homeInside(_ url: URL, of names: [String]) -> String? {
        names.compactMap { AssistantProfile.readMetadata($0)?.homeFolder }
            .first { path(URL(fileURLWithPath: $0)).hasPrefix(path(url)) }
    }

    /// From here on the assistant has no such folder, whatever becomes of
    /// what is in it.
    static func moveAside(_ url: URL) throws {
        let parent = url.deletingLastPathComponent()
        let target = parent.appendingPathComponent(aside + UUID().uuidString.lowercased())
        if rename(url.path, target.path) != 0 {
            guard errno == ENOENT else {
                throw PrivateStorage.StorageError(description: "could not move \(url.path): \(String(cString: strerror(errno)))")
            }
            guard FileManager.default.fileExists(atPath: parent.path) else { return }
        }
        try PrivateStorage.fsyncDirectory(parent.path)
    }

    private static let removing = NSLock()
    /// Selftests: a file that can't be removed.
    nonisolated(unsafe) static var eraseForTesting: ((URL) throws -> Void)?

    /// Removes what was moved aside, here or before a crash. A file that
    /// can't be removed keeps nothing waiting: this is tried again at every
    /// start of the first assistant.
    static func removeLeftovers(in parents: [URL]? = nil) {
        removing.lock()
        defer { removing.unlock() }
        var left = false
        for parent in Set((parents ?? of("any").map { $0.deletingLastPathComponent() }).map(\.standardizedFileURL)) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
            for name in names where name.hasPrefix(aside) && UUID(uuidString: String(name.dropFirst(aside.count))) != nil {
                let url = parent.appendingPathComponent(name)
                do { try (eraseForTesting ?? erase)(url) } catch {
                    var info = stat()
                    left = left || lstat(url.path, &info) == 0
                }
            }
        }
        if left { print("[assistants] Some files of a deleted assistant could not be removed. The next start tries again.") }
    }

    private static func erase(_ url: URL) throws {
        let files = FileManager.default
        if (try? files.removeItem(at: url)) != nil { return }
        // Some tools write-protect the folders of what they download.
        func unprotect(_ path: String) {
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { chmod(path, 0o700) }
        }
        unprotect(url.path)
        let inside = files.enumerator(atPath: url.path)
        while let item = inside?.nextObject() as? String { unprotect(url.path + "/" + item) }
        try files.removeItem(at: url)
    }
}
