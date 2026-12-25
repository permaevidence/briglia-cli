import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension ProfileProvisioning {
    /// Keep ownership evidence only for the lifetime of this add. The parent
    /// never reads the child's settings. Unknown entries prevent rmdir.
    struct ProvisionalFiles {
        private struct Stamp: Equatable {
            let id: HostDir.FileIdentity
            let size: Int64
            let seconds: Int
            let nanos: Int

            init(_ info: stat) {
                id = HostDir.FileIdentity(info)
                size = Int64(info.st_size)
                #if os(Linux)
                seconds = Int(info.st_ctim.tv_sec)
                nanos = Int(info.st_ctim.tv_nsec)
                #else
                seconds = Int(info.st_ctimespec.tv_sec)
                nanos = Int(info.st_ctimespec.tv_nsec)
                #endif
            }
        }

        private let config: URL
        private let data: URL
        private let metadata: URL
        private var roots: [URL: HostDir.FileIdentity] = [:]
        private var preparedMetadata: (bytes: Data, stamp: Stamp)?
        private var childFiles: [URL: Stamp] = [:]
        private var store: URL { config.appendingPathComponent("secrets.json") }
        private var lock: URL { config.appendingPathComponent("secrets.lock") }
        private var evidence: URL { config.appendingPathComponent(DirectoryIdentity.fileName) }
        private var changed: ProvisioningError { ProvisioningError("The assistant’s private folders changed during setup.") }

        init(_ name: String) {
            config = AssistantProfile.extraConfigRoot(name)
            data = AssistantProfile.extraDataRoot(name)
            metadata = AssistantProfile.metadataURL(name)
        }

        var started: Bool { !roots.isEmpty }

        private func directory(_ root: URL) -> HostDir.FileIdentity? {
            var info = stat()
            guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            return HostDir.FileIdentity(info)
        }

        private func stamp(_ file: URL) throws -> Stamp? {
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw changed
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw changed }
            return Stamp(info)
        }

        mutating func prepare(_ bytes: Data, home: URL) throws {
            let work = home.standardizedFileURL.resolvingSymlinksInPath().path
            for root in [config, data] where roots[root] == nil {
                let path = root.standardizedFileURL.resolvingSymlinksInPath().path
                guard work != path, !work.hasPrefix(path + "/"), ProviderAccounts.distinctFromMain(root) else {
                    throw ProvisioningError("Choose a work folder separate from the assistant’s private folders.")
                }
                try PrivateStorage.ensureDirectory(root.deletingLastPathComponent(), mode: 0o700)
                guard mkdir(root.path, 0o700) == 0, let id = directory(root) else {
                    throw ProvisioningError("could not create the assistant's private folder")
                }
                roots[root] = id
                try PrivateStorage.ensureDirectory(root, mode: 0o700)
            }
            guard directory(config) == roots[config], try stamp(metadata) == nil else { throw changed }
            do {
                try PrivateStorage.writeAtomicallyPhased(bytes, to: metadata, mode: 0o600) {
                    guard directory(config) == roots[config], try stamp(metadata) == nil else { throw changed }
                }
            } catch let error as PrivateStorage.ReplacedButNotDurable {
                if let written = try? stamp(metadata) { preparedMetadata = (bytes, written) }
                throw error
            }
            guard let written = try stamp(metadata) else { throw changed }
            preparedMetadata = (bytes, written)
        }

        private func ownsMetadata() -> Bool {
            guard let preparedMetadata, (try? stamp(metadata)) == preparedMetadata.stamp else { return false }
            return (try? AssistantRegistry.readFile(metadata, limit: preparedMetadata.bytes.count)) == preparedMetadata.bytes
        }

        func verify() throws {
            guard roots.allSatisfy({ directory($0.key) == $0.value }), ownsMetadata(),
                  try stamp(store) == childFiles[store], try stamp(lock) == childFiles[lock],
                  try stamp(evidence) == childFiles[evidence] else { throw changed }
        }

        /// Called immediately after a successful, synchronous init child.
        /// A bot update must still use the same empty settings lock.
        /// Only claim the child's verified public projection for rollback.
        mutating func initialized(main: String, generation: String) throws {
            guard directory(config) == roots[config], let settings = try stamp(store),
                  let sidecar = try stamp(lock), sidecar.size == 0,
                  childFiles.isEmpty || childFiles[lock] == sidecar else { throw changed }
            childFiles = [store: settings, lock: sidecar]
            if let observed = try stamp(evidence) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                guard ownsMetadata(), let preparedMetadata,
                      let meta = try? decoder.decode(AssistantProfile.Metadata.self, from: preparedMetadata.bytes),
                      meta.name == config.lastPathComponent else { throw changed }
                let child = DirectoryIdentity(profile: meta.name, generation: generation, main: main, name: meta.displayName)
                var readers: [ProfileFileLock] = []
                defer { for reader in readers { reader.release() } }
                guard try child.resolve(holding: &readers) == nil, try stamp(evidence) == observed else { throw changed }
                childFiles[evidence] = observed
            }
        }

        func cleanup() -> Bool {
            if let id = roots[config], directory(config) == id {
                for (file, expected) in childFiles where (try? stamp(file)) == expected {
                    unlink(file.path)
                }
                if ownsMetadata() { unlink(metadata.path) }
            }
            var clean = true
            for (root, id) in roots {
                if directory(root) != id || rmdir(root.path) != 0 { clean = false }
            }
            return clean
        }
    }
}
