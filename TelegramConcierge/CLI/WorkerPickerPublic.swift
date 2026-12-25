#if os(macOS) && SWIFT_PACKAGE
import BrigliaLink
import Darwin
import Foundation

/// Public identity for the local app picker only. The checksum detects damage.
/// The checked primary supplies the key, never the picker request or an extra.
enum WorkerPickerPublic {
    private typealias File = PhonePrivateFile
    private typealias Denied = MachineDirectory.Failure
    private static let main = PhoneMainMembership.live
    static var document: URL { main.root.appendingPathComponent("worker-picker-public.json") }

    private struct Record: Codable, Equatable {
        let version: Int
        let computer: String
        let generation: String
        let stamp: String
        let epoch: String
        let binding: String

        private struct Checked: Codable {
            let record: Record
            let checksum: String
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let checksum = RuntimeFS.sha256(try encoder.encode(self))
            return try encoder.encode(Checked(record: self, checksum: checksum))
        }

        static func read() throws -> Self? {
            guard let bytes = try File.read(document, limit: 1024) else { return nil }
            let saved = try JSONDecoder().decode(Checked.self, from: bytes).record
            guard saved.version == 1, MachineDirectory.validGeneration(saved.generation),
                  UpgradeGeneration.hex(saved.stamp), UpgradeGeneration.hex(saved.binding),
                  saved.epoch == PhoneLinkEpoch.none || PhoneLinkEpoch.valid(saved.epoch),
                  try saved.encoded() == bytes else { throw Denied.damaged }
            _ = try LinkPublicKey(hex: saved.computer)
            return saved
        }
    }

    /// Only metadata survives the sample. Commit checks must not enter the
    /// registry, take a reader or load either profile's settings.
    struct Evidence: Sendable {
        let computer: LinkPublicKey
        let stamps: [URL: String]
        fileprivate var primary: (pid: Int32, start: String)?

        var primaryRunning: Bool {
            guard let primary else { return true }
            return ProcessIdentity.startTime(primary.pid) == primary.start &&
                FirstAddAdmission.executableIdentity == AppChatSocketServer.enrollmentImage
        }

        var current: Bool {
            primaryRunning && stamps.allSatisfy { (try? HostLocalPicker.Evidence.stamp($0.key)) == $0.value }
        }
    }

    private static func sample() throws -> [URL: String] {
        try File.directory(main.root)
        let config = MachinePaths.defaultConfigRoot()
        let pending = main.root.appendingPathComponent("upgrade/pending-wipe")
        try File.inner(pending.deletingLastPathComponent())
        var stamps = [config.appendingPathComponent("secrets.json"): try main.identity.stamp()]
        for file in [document, main.lockURL, main.document, main.pairings, pending,
                     PhoneLinkEpoch.url(main.root), main.root.appendingPathComponent(ReplacementEpoch.fileName)] {
            stamps[file] = try HostLocalPicker.Evidence.stamp(file)
        }
        guard stamps[pending] == "" else { throw Denied.busy }
        return stamps
    }

    // Both sides identify the same admitted daemon and installation. Include
    // the checked roster, so a change of spelling or generation needs a new prepare.
    private static func unpaired(_ key: LinkPublicKey, generation: String, stamps: inout [URL: String])
        throws -> (Record, Evidence) {
        let config = MachinePaths.defaultConfigRoot()
        let paths = AssistantRegistry.Paths.live
        let instance = main.root.appendingPathComponent("instance.lock")
        guard stamps[main.document] == "", stamps[main.pairings] == "" else { throw Denied.unavailable }
        let users = try ExtrasRunner.assistants(base: main.root, components: ["machine", "members"])
        guard users.count == 1, let user = users.first, MachineDirectory.validGeneration(user.uuid),
              let owner = user.sidecar, owner.profile == AssistantProfile.defaultName, owner.sessionKind == "daemon",
              !owner.coordinator, !owner.recovery, MachineDirectory.validGeneration(owner.incarnation),
              owner.releaseSequence == ReleaseSequence.compiled,
              owner.pid > 1, owner.processStartTime == ProcessIdentity.startTime(owner.pid),
              owner.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8),
              ProcessIdentity.executable(owner.pid)?.utf8.elementsEqual(owner.executable.utf8) == true,
              let image = FirstAddAdmission.executableIdentity, image == AppChatSocketServer.enrollmentImage,
              try PhoneEnrollmentOwners.held(instance, alone: true) != nil,
              try File.read(instance, limit: 128) == Data("\(owner.pid) daemon\n".utf8)
        else { throw Denied.unavailable }
        // A refresh before the first pairing can leave an empty lock alone.
        if let lock = try File.info(main.lockURL), lock.st_size != 0 { throw Denied.damaged }
        let members = MemberLeases.defaultDirectory()
        var parts = try [main.root, config, paths.root].map(PhonePickerAuthority.directoryID)
        let inside = try File.inner(members)
        parts += ["\(inside.device)/\(inside.inode)", key.hex, generation, String(image.device), String(image.inode), user.uuid, owner.incarnation,
                  stamps[main.lockURL] ?? "", try DirectoryIdentity.replacement(main.root)]
        for file in [paths.registry, instance, members.appendingPathComponent(user.uuid + ".lock"),
                     members.appendingPathComponent(user.uuid + ".json"), config.appendingPathComponent("secrets.lock"),
                     main.root.appendingPathComponent("host/intent.lock"), main.root.appendingPathComponent("host/intent.json"),
                     main.root.appendingPathComponent("upgrade/generation")] {
            guard let info = try File.info(file) else { throw Denied.unavailable }
            let stamp = PhonePublicIdentity.fileStamp(info)
            stamps[file] = stamp
            parts.append(stamp)
        }
        let record = Record(version: 1, computer: key.hex, generation: generation, stamp: try main.identity.stamp(),
                            epoch: try File.epoch(main.root), binding: SettingsDigest.of(parts.joined(separator: "/")))
        let proof = Evidence(computer: key, stamps: stamps, primary: (owner.pid, owner.processStartTime))
        guard proof.current else { throw Denied.stale }
        return (record, proof)
    }

    static func publish(_ view: ComputerDirectory, from source: DirectoryObservations, current: () -> Bool) throws {
        guard AssistantProfile.isDefault, view.entries.count > 1, let first = view.entries.first,
              first.identity.isMain, first.identity.key == view.computer,
              let member = MemberEntry.current, member.directory == MemberLeases.defaultDirectory(),
              member.verifiesCurrentProcess(), InstanceLease.verifiedLocalOwner, current() else { throw Denied.stale }
        var stamps = try sample()
        // iPhones paired before there were other assistants, and iPhone
        // access off since then: no phone link has written their list, and
        // `read` needs it. An existing list is never touched here.
        if stamps[main.document] == "", stamps[main.pairings] != "" {
            guard try source.creationPrimary() == first.identity else { throw Denied.stale }
            return main.refresh(key: view.computer)
        }
        let old = try Record.read()
        let (record, proof) = try unpaired(view.computer, generation: first.identity.generation, stamps: &stamps)
        guard try source.creationPrimary() == first.identity, try main.identity.verified(view.computer) == record.stamp,
              old == nil || old?.computer == record.computer ||
                  (record.epoch != PhoneLinkEpoch.none && old?.epoch != record.epoch),
              let doc = try AssistantRegistry.read(.live), let revision = doc.directory,
              !revision.digest.isEmpty, revision.number == view.revision else { throw Denied.stale }
        let roster = try MachineDirectory.roster(doc)
        guard roster.members.count == view.entries.count, zip(roster.members, view.entries).allSatisfy({
            $0.id == $1.identity.id && $0.generation == $1.identity.generation && $0.name.utf8.elementsEqual($1.name.utf8)
        }) else { throw Denied.stale }
        guard record != old else { return }
        let folder = try UpgradeFiles.folder(main.root, create: false)
        try folder.replace(document.lastPathComponent, with: record.encoded()) {
            guard MemberEntry.current === member, member.verifiesCurrentProcess(),
                  InstanceLease.verifiedLocalOwner, current(), proof.current else { throw Denied.stale }
        }
    }

    static func read(generation: String) throws -> Evidence {
        var stamps = try sample()
        let saved = try Record.read()
        // Neither partial nor stale phone evidence can fall through to the
        // local projection. Never publish, reconcile or repair phone state.
        if let record = try main.record() {
            let key = try LinkPublicKey(hex: record.computer)
            guard try File.info(main.lockURL) != nil,
                  UUID(uuidString: record.identity)?.uuidString == record.identity,
                  try main.belongs(record), record.epoch == (try File.epoch(main.root)),
                  record.active == PhoneMainMembership.active(try main.committed(key)),
                  record.active.allSatisfy({ record.exits["\($0.key).\($0.value)"] == nil }),
                  saved?.epoch != record.epoch || saved?.computer == key.hex else { throw Denied.stale }
            let proof = Evidence(computer: key, stamps: stamps)
            guard proof.current else { throw Denied.stale }
            return proof
        }
        guard let saved else { throw Denied.unavailable }
        let key = try LinkPublicKey(hex: saved.computer)
        let (expected, proof) = try unpaired(key, generation: generation, stamps: &stamps)
        guard expected == saved else { throw Denied.stale }
        return proof
    }
}
#endif
