import BrigliaLink
import Foundation

extension LiveRename {
    /// Created only under the selected extra's writer, registry lock and
    /// replacement admission. The value comes from the witnessed row.
    struct Mirror {
        let old: String
        let name: String
        let validate: () throws -> Void

        fileprivate init(_ old: String, _ name: String, _ validate: @escaping () throws -> Void) {
            self.old = old
            self.name = name
            self.validate = validate
        }
    }
}

extension LiveRename.Basis {
    func mirror(current: @escaping @Sendable () -> Bool, phase: inout LiveRename.Phase) throws {
        typealias File = PhonePrivateFile
        guard current(), !owners.localMain, MemberEntry.current?.uuid == record.liveWorker,
              try AssistantRegistry.read(LiveRename.paths)?.lifecycle == record.witness(.applied),
              !SettingsSupersede.hasUnflushedInvalidations else { throw File.Unknown() }
        let replacement = try File.lock(MemoryReplacementLock.url)
        defer { replacement.release() }
        let registry = try File.lock(LiveRename.paths.lock, exclusive: true)
        defer { registry.release() }
        let name = try committed()
        let url = AssistantProfile.metadataURL(record.profile)
        let identity = PhonePublicIdentity.stored(in: owners.extra.config)
        func validate() throws {
            guard current(), try MainIdentity.named(replacement), try MainIdentity.named(registry),
                  try File.info(url).map(PhonePublicIdentity.fileStamp) == metadata,
                  try committed().utf8.elementsEqual(name.utf8), current() else { throw File.Unknown() }
        }
        try KeychainHelper.mirrorLiveName(.init(old, name) {
            try validate()
            guard try identity.stamp() == stamp else { throw File.Unknown() }
        })
        phase = .metadata
        try validate()
        guard var meta = AssistantProfile.readMetadata(record.profile),
              meta.displayName.utf8.elementsEqual(old.utf8) else { throw File.Unknown() }
        if !old.utf8.elementsEqual(name.utf8) {
            meta.displayName = name
            try PrivateStorage.writeAtomicallyPhased(try AssistantProfile.encodeMetadata(meta), to: url, mode: 0o600) {
                try validate()
                let own = try PhonePhysicalStore.readOwn(identity)
                guard own.key?.publicKey.hex == record.knownKey,
                      own.name.utf8.elementsEqual(name.utf8) else { throw File.Unknown() }
            }
        }
        DirectoryIdentity.refresh()
        try verifyMirror(name, phase: &phase)
    }

    func verifyMirror(_ name: String, phase: inout LiveRename.Phase) throws {
        phase = .resolve
        let identity = DirectoryIdentity(profile: record.profile, generation: record.generation,
                                         main: record.main, name: name)
        var readers: [ProfileFileLock] = []
        defer { for reader in readers { reader.release() } }
        guard try identity.resolve(holding: &readers)?.hex == record.knownKey else { throw PhonePrivateFile.Unknown() }
        phase = .verifyWitness
        guard try committed().utf8.elementsEqual(name.utf8) else { throw PhonePrivateFile.Unknown() }
    }
}
