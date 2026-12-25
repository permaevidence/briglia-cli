import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension LiveRename {
    /// Shorter than `app-chat.sock` beside it: it fits wherever that does.
    /// The peer's process and lease, not the name, tell which worker answers.
    static func endpoint(_ owners: Owners) -> URL {
        owners.extra.data.appendingPathComponent("rename.sock")
    }

    static func socketIdentity(_ url: URL) throws -> HostDir.FileIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFSOCK, info.st_mode & 0o777 == 0o600 else { throw Denied() }
        return HostDir.FileIdentity(info)
    }

    static func pending(_ slot: String) throws -> Receipt {
        let folder = paths.machine.appendingPathComponent("assistant-operations")
        let dir = try AssistantLifecycle.Journal.forReading()
        guard let record = try AssistantLifecycle.Journal.read(slot, in: dir),
              record.kind == "edit", record.code == nil, record.spelling != nil,
              AssistantProfile.isUsableExtraName(record.profile),
              MachineDirectory.validGeneration(record.generation),
              MachineDirectory.validGeneration(record.liveWorker ?? ""),
              try Owners.held(folder.appendingPathComponent("operations.lock")) != nil
        else { throw Denied() }
        return record
    }

    /// Everything except the registry and the two local mirror files must
    /// stay fixed from admission through acknowledgement. Both processes
    /// derive this independently. Neither opens the other's settings.
    struct Pair: Equatable {
        let main: Int32
        let extra: Int32
        let seal: String

        init(_ owners: Owners, _ record: Receipt, at step: (String) -> Void = { _ in }) throws {
            step("record")
            let mainID = AssistantProfile.defaultName
            guard owners.testLease == nil, owners.profile == record.profile,
                  owners.generation == record.generation, let worker = record.liveWorker,
                  let image = FirstAddAdmission.executableIdentity, image == owners.image,
                  MemberEntry.current?.sidecar.coordinator == false, !HostExitPlan.closing,
                  try pending(record.slot) == record, case .absent = UpgradeBarrier.journal(),
                  UpgradeBarrier.current()?.isActive != true else { throw Denied() }
            step("installed version")
            switch UpgradeBarrier.recordOfRunning() {
            case .absent: break
            case .value(let disk) where disk.sequence == ReleaseSequence.compiled &&
                disk.version == adaCLIVersion && disk.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8): break
            default: throw Denied()
            }
            step("installed program")
            try File.profileParent(owners.extra.data)
            try File.profileParent(owners.extra.config)
            var executable = stat()
            guard lstat(UpgradeService.executableURL.path, &executable) == 0,
                  HostDir.FileIdentity(executable) == image,
                  let placementID = try UpgradeFiles.heldInstallation() else { throw Denied() }
            step("rename socket")
            let socket = try socketIdentity(endpoint(owners))
            var parts = [record.proof, PhonePublicIdentity.fileStamp(executable), placementID,
                         String(socket.device), String(socket.inode), try owners.directory(paths.root),
                         try owners.inner(paths.machine)]
            step("first assistant")
            main = try owners.owner(owners.main, id: mainID, local: owners.localMain, evidence: &parts)
            step("other assistant")
            extra = try owners.owner(owners.extra, id: owners.profile, local: !owners.localMain, evidence: &parts)
            let users = try AssistantLifecycle.users(record)
            guard main != extra, users.count == 1, users.first?.uuid == worker,
                  users.first?.sidecar?.pid == extra, users.first?.sidecar?.coordinator == false,
                  users.first?.isAssistant == true else { throw Denied() }
            step("lock files")
            let operations = paths.machine.appendingPathComponent("assistant-operations")
            for url in [paths.lock, operations.appendingPathComponent("operations.lock"),
                        operations.appendingPathComponent(record.slot + ".json"),
                        UpgradeBarrier.Paths.live.lock] {
                guard let info = try File.info(url) else { throw Denied() }
                parts.append(PhonePublicIdentity.fileStamp(info))
            }
            guard try Owners.held(UpgradeBarrier.Paths.live.lock) != nil else { throw Denied() }
            for home in [owners.main, owners.extra] {
                parts += try [File.epoch(home.data), DirectoryIdentity.replacement(home.data)]
                for url in [home.config.appendingPathComponent("secrets.lock"),
                            home.data.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)] {
                    guard let info = try File.info(url) else { throw Denied() }
                    parts.append(PhonePublicIdentity.fileStamp(info))
                }
            }
            step("first assistant's settings")
            let mainKey = try LinkPublicKey(hex: record.computer)
            let identity = PhonePublicIdentity.stored(in: owners.main.config)
            let mainStamp = try owners.localMain ? identity.verified(mainKey) : identity.stamp()
            parts.append(mainStamp)
            step("update state")
            guard case .value(let snapshot) = UpgradeIntentStore.live.read(now: Int(Date().timeIntervalSince1970)),
                  snapshot.active == nil else { throw Denied() }
            let upgrade = UpgradeIntentStore.live.root.appendingPathComponent("upgrade")
            try File.inner(upgrade)
            guard try File.info(upgrade.appendingPathComponent("pending-wipe")) == nil,
                  let epoch = try File.info(upgrade.appendingPathComponent("generation")) else { throw Denied() }
            parts.append(PhonePublicIdentity.fileStamp(epoch))
            seal = RuntimeFS.sha256(Data(parts.joined(separator: "\u{0}").utf8))
        }

        func peer(_ owners: Owners, _ fd: Int32) throws {
            guard Owners.peer(fd) == (owners.localMain ? extra : main) else { throw Denied() }
        }
    }

    struct Basis {
        let owners: Owners
        let record: Receipt
        let pair: Pair
        let original: Document
        let old: String
        let stamp: String
        let metadata: String
        let seal: String

        init(_ owners: Owners, _ record: Receipt, borrowing reader: ProfileFileLock? = nil,
             at step: (String) -> Void = { _ in }) throws {
            self.owners = owners
            self.record = record
            pair = try Pair(owners, record, at: step)
            step("list of assistants")
            guard let file = try File.info(paths.registry), let doc = try AssistantRegistry.read(paths),
                  let revision = doc.directory, !revision.digest.isEmpty, revision.number == record.base,
                  doc.lifecycle?.transaction != record.transaction,
                  let row = doc.record(record.profile), row.autostart, row.generation == record.generation,
                  row.activeTx.isEmpty, doc.record(AssistantProfile.defaultName)?.generation == record.main
            else { throw Denied() }
            try revision.validate()
            var checked = doc
            try MachineDirectory.assign(&checked)
            _ = try MachineDirectory.roster(checked)
            original = doc
            old = row.displayName
            step("other assistant's identity")
            stamp = try PhonePublicIdentity.stored(in: owners.extra.config).stamp()
            let url = AssistantProfile.metadataURL(record.profile)
            guard let info = try File.info(url), let meta = AssistantProfile.readMetadata(record.profile),
                  meta.displayName.utf8.elementsEqual(row.displayName.utf8) else { throw Denied() }
            metadata = PhonePublicIdentity.fileStamp(info)
            let identity = DirectoryIdentity(profile: record.profile, generation: record.generation,
                                             main: record.main, name: row.displayName)
            var held: [ProfileFileLock] = []
            defer { for lock in held { lock.release() } }
            guard try identity.resolve(holding: &held, borrowing: reader)?.hex == record.knownKey else { throw Denied() }
            if !owners.localMain {
                step("own settings")
                guard KeychainHelper.preWriteGuard != nil, KeychainHelper.writeObserver != nil,
                      !SettingsSupersede.hasUnflushedInvalidations,
                      let bytes = try File.read(owners.extra.config.appendingPathComponent("secrets.json")),
                      let rawName = try ProviderAccounts.decode(bytes)[KeychainHelper.assistantNameKey],
                      rawName.utf8.elementsEqual(row.displayName.utf8) else { throw Denied() }
                let physical = try PhonePhysicalStore.readOwn(.stored(in: owners.extra.config))
                guard physical.stamp == stamp, physical.key?.publicKey.hex == record.knownKey,
                      physical.name.utf8.elementsEqual(row.displayName.utf8) else { throw Denied() }
                try SettingsPendingStore.checkIdleMainIdentity()
            }
            let data = try AssistantRegistry.encoded(doc)
            let parts = [pair.seal, stamp, metadata, PhonePublicIdentity.fileStamp(file), RuntimeFS.sha256(data)]
            seal = RuntimeFS.sha256(Data(parts.joined(separator: "/").utf8))
        }

        func match(_ request: AssistantLifecycle.Rename) throws {
            let op = request.operation
            guard owners.localMain, request.receipt == record, op.computer.hex == record.computer,
                  op.target.id == record.profile, op.target.generation == record.generation,
                  op.target.key?.hex == record.knownKey, op.revision == record.base,
                  request.lease.uuid == record.liveWorker, try AssistantLifecycle.users(record) == [request.lease],
                  request.member.name.utf8.elementsEqual(old.utf8),
                  request.member.character.rawValue == original.record(record.profile)?.character,
                  record.body == RuntimeFS.sha256(Data(op.json.encoded().utf8)),
                  case .edit(let name?, _) = op.action, record.spelling == RuntimeFS.sha256(Data(name.utf8))
            else { throw Denied() }
        }

        /// Only a single rename (possibly with a character edit) from the
        /// exact captured document can authorize either a mirror or an ack.
        func committed() throws -> String {
            guard try Pair(owners, record) == pair, let doc = try AssistantRegistry.read(paths),
                  doc.lifecycle == record.witness(.applied), doc.directory?.number == record.base + 1,
                  let i = original.index(record.profile), let row = doc.record(record.profile),
                  RuntimeFS.sha256(Data(row.displayName.utf8)) == record.spelling else { throw Denied() }
            var expected = original
            expected.records[i].displayName = row.displayName
            expected.records[i].character = row.character
            try expected.directory?.advance()
            expected.lifecycle = record.witness(.applied)
            try MachineDirectory.assign(&expected)
            _ = try MachineDirectory.roster(expected)
            guard try AssistantRegistry.encoded(expected) == AssistantRegistry.encoded(doc) else { throw Denied() }
            return row.displayName
        }
    }
}
