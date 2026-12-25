import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Public evidence follows the extra's private roots through removal. Only
/// the selected, leased generation may establish or refresh it. The digest
/// detects damage, it is neither authority nor a substitute for live stamps.
struct DirectoryIdentity {
    typealias File = PhonePrivateFile
    typealias Failure = MachineDirectory.Failure
    static let fileName = "directory-identity.json"
    let profile: String
    let generation: String
    let main: String
    let name: String
    var config: URL { AssistantProfile.extraConfigRoot(profile) }
    var data: URL { AssistantProfile.extraDataRoot(profile) }
    var document: URL { config.appendingPathComponent(Self.fileName) }

    private struct Record: Codable, Equatable {
        let version: Int
        let scope: String
        let basis: String
        let reset: String
        let key: String

        var publicKey: LinkPublicKey? {
            get throws { key == "none" ? nil : try LinkPublicKey(hex: key) }
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let digest = RuntimeFS.sha256(try encoder.encode(self))
            return try encoder.encode(Checked(record: self, checksum: digest))
        }
    }

    private struct Checked: Codable {
        let record: Record
        let checksum: String
    }

    /// The spelling is compared byte-for-byte, never used to locate a
    /// profile. No path, persona text or settings value is copied to disk.
    private var scope: String { SettingsDigest.of([main, profile, generation].joined(separator: "/")) }

    private func previous() throws -> Record? {
        guard let bytes = try File.read(document, limit: 1024) else { return nil }
        guard let saved = try? JSONDecoder().decode(Checked.self, from: bytes).record,
              saved.version == 1, saved.scope == scope, HostContext.isInstanceID(saved.basis),
              HostContext.isInstanceID(saved.reset), try saved.encoded() == bytes else { throw Failure.damaged }
        _ = try saved.publicKey
        return saved
    }

    /// The link key that this assistant last made known, for noticing a
    /// change. Not a proof: takes no lock and compares nothing.
    var knownKey: LinkPublicKey? { try? previous()?.publicKey }

    /// For an assistant without valid evidence, such as one that has not run
    /// since an update from 0.2.86: a phone knows its chat by the key alone.
    /// So the one in its settings, or else the one last made known.
    func unprovenKey() throws -> LinkPublicKey? {
        do {
            if let bytes = try File.read(config.appendingPathComponent("secrets.json")),
               let hex = try JSONDecoder().decode([String: String].self, from: bytes)[KeychainHelper.phoneLinkKeyKey] {
                return try LinkSecretKey(hex: hex).publicKey
            }
        } catch where AssistantChanges.passing(error) { throw error } catch {}
        return knownKey
    }

    static func replacement(_ data: URL) throws -> String {
        let file = data.appendingPathComponent(ReplacementEpoch.fileName)
        guard let bytes = try File.read(file, limit: 32) else { return "-" }
        guard let text = String(data: bytes, encoding: .utf8),
              let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), value >= 0
        else { throw Failure.damaged }
        return String(value)
    }

    private func roots() throws {
        guard AssistantProfile.isUsableExtraName(profile), MachineDirectory.validGeneration(generation),
              MachineDirectory.validGeneration(main), generation != main, AssistantName.isExact(name)
        else { throw Failure.damaged }
        for root in [config, data] {
            try File.profileParent(root)
            try File.directory(root)
        }
    }

    /// Kept in a file, so without the numbers of disk and file: a restart or
    /// a restored backup can change them, and an assistant that is off can't
    /// write a new one. Every save of ours gives the file a new time.
    static func stamp(_ file: stat) -> String {
        #if canImport(Glibc)
        let written = file.st_mtim
        #else
        let written = file.st_mtimespec
        #endif
        return "\(file.st_size):\(written.tv_sec):\(written.tv_nsec)"
    }

    private func evidence(_ key: LinkPublicKey?) throws -> Record {
        try roots()
        guard let settings = try File.info(config.appendingPathComponent("secrets.json")),
              let meta = try File.info(AssistantProfile.metadataURL(profile)), settings.st_size > 0,
              settings.st_size <= File.limit, (1...65536).contains(meta.st_size) else { throw Failure.damaged }
        let parts = [Self.stamp(settings), Self.stamp(meta), try Self.replacement(data), SettingsDigest.of(name)]
        let reset = SettingsDigest.of(try File.epoch(data))
        if key == nil {
            for file in PhonePhysicalStore.linkFiles {
                guard try File.info(data.appendingPathComponent(file)) == nil else { throw Failure.invalidKey }
            }
        }
        return Record(version: 1, scope: scope, basis: SettingsDigest.of(parts.joined(separator: "/")),
                      reset: reset, key: key?.hex ?? "none")
    }

    /// No registry access here. The caller may already be validating the
    /// pre-removal roster under registry.lock. Only probe a shared reader.
    func resolve(holding readers: inout [ProfileFileLock], borrowing reader: ProfileFileLock? = nil) throws -> LinkPublicKey? {
        try roots()
        let url = config.appendingPathComponent("secrets.lock")
        if let reader {
            guard reader.path == url.path, try MainIdentity.named(reader) else { throw Failure.stale }
        } else {
            readers.append(try File.lock(url))
        }
        guard let saved = try previous() else { throw Failure.unavailable }
        let key = try saved.publicKey
        guard try evidence(key) == saved, try previous() == saved else { throw Failure.stale }
        return key
    }

    private static func owner() throws -> (identity: Self, removing: Bool) {
        let profile = AssistantProfile.selectedName
        guard AssistantProfile.isExtra, SettingsCapture.current == nil, let lease = MemberEntry.current,
              let generation = MemberEntry.generation, MachineDirectory.validGeneration(generation),
              lease.directory == MemberLeases.extraDirectory(profile, generation: generation),
              lease.verifiesCurrentProcess(), !lease.sidecar.recovery,
              StoragePaths.configRoot == AssistantProfile.extraConfigRoot(profile),
              StoragePaths.dataRoot == AssistantProfile.extraDataRoot(profile),
              ProviderAccounts.distinctFromMain(StoragePaths.configRoot),
              try File.info(AssistantRegistry.Paths.live.registry) != nil,
              var doc = try AssistantRegistry.read(.live) else { throw Failure.unavailable }
        try MachineDirectory.assign(&doc)
        guard let first = doc.record(AssistantProfile.defaultName), first.state == "active",
              let row = doc.record(profile), row.generation == generation,
              (row.state == "active" && row.addingOp == nil && row.removingOp == nil) ||
                (row.state == "removing" && row.removingOp != nil && row.addingOp == nil &&
                 lease.sidecar.role == "assistant" && InstanceLease.verifiedLocalOwner) ||
                MemberEntry.provisioningAdmits(row, role: MemberEntry.enteredRole)
        else { throw Failure.stale }
        return (Self(profile: profile, generation: generation, main: first.generation, name: row.displayName),
                row.state == "removing")
    }

    /// Best effort only. A failed refresh leaves old evidence unusable.
    /// After an ordinary rename, retry once the metadata mirror has landed.
    static func refresh(storeHeld: Bool = false) {
        guard AssistantProfile.isExtra else { return }
        do {
            let (owner, removing) = try Self.owner()
            try owner.roots()
            let reader = storeHeld ? nil : try File.lock(owner.config.appendingPathComponent("secrets.lock"))
            defer { reader?.release() }
            try owner.publish(removing: removing)
        } catch { /* No fallback, regeneration or repair. */ }
    }

    private func publish(removing: Bool) throws {
        let old = try previous()
        let identity = PhonePublicIdentity.stored(in: config)
        let stored = try PhonePhysicalStore.readOwn(identity)
        let key = stored.key?.publicKey
        let next = try evidence(key)
        // A final settings flush at shutdown may refresh an existing
        // identity. Never establish a new one during removal.
        if removing, old?.key != next.key || old?.reset != next.reset { throw Failure.stale }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard stored.name.utf8.elementsEqual(name.utf8),
              let bytes = try File.read(AssistantProfile.metadataURL(profile), limit: 65536),
              let fields = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 65536).members,
              fields.allSatisfy({ ["version", "name", "displayName", "createdAt", "homeFolder", "template"].contains($0.name) }),
              let meta = try? decoder.decode(AssistantProfile.Metadata.self, from: bytes),
              meta.version == 1, meta.name == profile, meta.displayName.utf8.elementsEqual(name.utf8),
              try identity.stamp() == stored.stamp else { throw Failure.stale }
        if let old, old.key != "none", old.key != next.key {
            guard next.reset != old.reset, try File.epoch(data) != PhoneLinkEpoch.none else { throw Failure.invalidKey }
        }
        guard old != next else { return }
        try PrivateStorage.writeAtomicallyPhased(try next.encoded(), to: document, mode: 0o600) {
            let (current, stopping) = try Self.owner()
            guard stopping == removing, current.scope == scope, current.name.utf8.elementsEqual(name.utf8),
                  try previous() == old, try evidence(key) == next else { throw Failure.stale }
        }
    }
}
