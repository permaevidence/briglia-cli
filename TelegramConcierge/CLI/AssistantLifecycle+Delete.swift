import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension AssistantLifecycle {
    typealias Stop = (AssistantIdentity, () throws -> Void) async throws -> Void

    static func nextStart(_ row: Registry.Record) throws -> Int {
        let old = row.startRevision ?? 0
        guard old >= 0, old < Int.max else { throw Refusal(.unavailable) }
        return old + 1
    }

    /// Missing is possible before first startup. A failed enumeration,
    /// symlink, unknown holder or changing lease cannot prove quiescence.
    static func users(_ record: Receipt) throws -> [MemberLeases.Entry] {
        let leases = MemberLeases.extraDirectory(record.profile, generation: record.generation)
        return try users(in: leases)
    }

    static func users(in dir: URL) throws -> [MemberLeases.Entry] {
        for folder in [dir.deletingLastPathComponent().deletingLastPathComponent(),
                       dir.deletingLastPathComponent(), dir] {
            var info = stat()
            guard lstat(folder.path, &info) == 0 else {
                if errno == ENOENT { return [] }
                throw Refusal(.stopFailed)
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw Refusal(.stopFailed) }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        var entries: [MemberLeases.Entry] = []
        for name in names where name.hasSuffix(".lock") {
            let uuid = String(name.dropLast(5))
            let file = dir.appendingPathComponent(name)
            var info = stat()
            guard Directory.validGeneration(uuid), lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid() else { throw Refusal(.stopFailed) }
            switch ProfileFileLock.probe(file) {
            case .dead: continue
            case .unknown: throw Refusal(.stopFailed)
            case .live:
                guard let side = MemberLeases.readSidecar(dir.appendingPathComponent(uuid + ".json")),
                      side.profile == dir.deletingLastPathComponent().lastPathComponent,
                      side.role == "assistant" || side.role == "session" else { throw Refusal(.stopFailed) }
                entries.append(.init(uuid: uuid, probe: .live, sidecar: side))
            }
        }
        return entries
    }

    static func suspended(_ target: AssistantIdentity) -> Bool {
        guard AssistantProfile.isUsableExtraName(target.id), Directory.validGeneration(target.generation),
              let users = try? users(in: MemberLeases.extraDirectory(target.id, generation: target.generation)) else { return false }
        return users.contains(where: ProfileLifecycle.isSuspended)
    }

    /// Whether it runs the installed program. After an update it can still be
    /// on the version of before, until it is free or was restarted.
    static func upToDate(_ side: MemberLease.Sidecar) -> Bool {
        side.executable == UpgradeService.executableURL.path && side.releaseSequence == ReleaseSequence.compiled
    }

    /// The ordinary profiles stop path has a fixed SIGTERM and validates
    /// start time and executable. Additionally require the one exact holder
    /// of this installation's instance AND generation leases at signal time.
    static func stopOwner(_ target: AssistantIdentity, check: () throws -> Void) async throws {
        let dir = MemberLeases.extraDirectory(target.id, generation: target.generation)
        let data = AssistantProfile.extraDataRoot(target.id)
        let users = try Self.users(in: dir)
        try check()
        if users.isEmpty, UnleasedInstances.probe(data) == .free { return }
        guard users.count == 1, let entry = users.first, entry.isAssistant,
              let side = entry.sidecar, side.pid != getpid(), side.pid > 1 else { throw Refusal(.stopFailed) }
        guard upToDate(side) else { throw Refusal(.restartFirst) }
        let result: ProfileLifecycle.StopResult = withoutActuallyEscaping(check) { validate in
            ProfileLifecycle.stop(name: target.id, leaseDirectory: dir) { current in
                guard current == entry, UnleasedInstances.probe(data) == .held,
                      UnleasedInstances.holderPid(data) == side.pid,
                      (try? Self.users(in: dir)) == [entry] else { return false }
                do { try validate(); return true } catch { return false }
            }
        }
        if case .failed = result { throw Refusal(.stopFailed) }
    }

    func delete(_ op: AssistantOperation, _ access: Access, _ record: Receipt, _ journal: Journal) async throws {
        let paths = directory.paths
        guard !op.target.isMain, AssistantProfile.isUsableExtraName(record.profile),
              op.target.id == record.profile, op.target.generation == record.generation else { throw Refusal(.invalid) }
        trail.at("installed program")
        let admission = try AssistantChanges.wait { try FirstAddAdmission() }
        defer { withExtendedLifetime(admission) {} }
        try admission.verifyImage()
        trail.at("closing the entry")
        try PrivateStorage.ensureDirectory(paths.txDir, mode: 0o700)
        guard case .acquired(let remover) = ProfileFileLock.take(paths.txLease(record.transaction)) else {
            throw Refusal(.busy)
        }
        defer {
            remover.release()
            try? FileManager.default.removeItem(at: paths.txLease(record.transaction))
        }

        func check(_ frozen: Document) throws {
            try journal.verify(record)
            try admission.verify()
            guard frozen.lifecycle == record.witness(.stopping), let i = frozen.index(record.profile),
                  frozen.records[i].state == "removing", frozen.records[i].removingOp == record.transaction,
                  frozen.records[i].generation == record.generation else { throw Refusal(.stale) }
            try AssistantFolders.check(frozen, record.profile)
            var prior = frozen
            prior.records[i].state = "active"
            prior.records[i].removingOp = nil
            try validate(op, access, prior)
        }

        // Removing excludes all new entrants and both supervisors, while
        // preserving the exact enabled flag. Never wait for exit under a
        // sharing, identity, registry, settings or publication lock.
        do {
            let identity = try Directory.identityLock(paths)
            defer { identity.release() }
            let share = try ChatGPTShare.takeLock()
            defer { share?.release() }
            let publish = Publication { try check($0) }
            try Registry.withLock(paths, publication: publish) { stored in
                guard var doc = stored, let i = doc.index(record.profile) else { throw Refusal(.stale) }
                try AssistantChanges.wait { try validate(op, access, doc) }
                _ = try Self.nextStart(doc.records[i])
                var preview = doc.directory
                try preview?.advance()
                doc.records[i].state = "removing"
                doc.records[i].removingOp = record.transaction
                doc.lifecycle = record.witness(.stopping)
                stored = doc
            }
        }

        func validateStop() throws {
            try AssistantChanges.wait {
                guard let frozen = try Registry.read(paths) else { throw Refusal(.unavailable) }
                try check(frozen)
            }
        }
        trail.at("stopping")
        try validateStop()
        do { try await stop(op.target, validateStop) }
        catch { try validateStop(); throw Refusal((error as? Refusal)?.code == .restartFirst ? .restartFirst : .stopFailed) }
        try validateStop()
        // A worker can release its member lease just before exiting.
        // Never retire its ticket while the same process is still alive.
        for _ in 0..<20 {
            if try Self.workerGone(record) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
            try validateStop()
        }

        // This is the irreversible decision. Persist it, with the positive
        // stop, BEFORE any unit, preferences or file removal.
        trail.at("final decision")
        let seal = Publication { _ in
            try checkpoint(.beforePublication)
            guard let frozen = try Registry.read(paths) else { throw Refusal(.unavailable) }
            try Self.drained(record, frozen)
            try check(frozen)
        }
        do {
            let identity = try Directory.identityLock(paths)
            defer { identity.release() }
            let share = try ChatGPTShare.takeLock()
            defer { share?.release() }
            try Registry.withLock(paths, publication: seal) { stored in
                guard var doc = stored else { throw Refusal(.unavailable) }
                try AssistantChanges.wait { try check(doc) }
                try Self.drained(record, doc)
                doc.lifecycle = record.witness(.erasing)
                stored = doc
            }
        }
        trail.at("removing the folders")
        try checkpoint(.afterConfirmation)
        try finishDeletion(record, journal, access, admission)
        AssistantFolders.removeLeftovers()
    }

    static func drained(_ record: Receipt, _ doc: Document) throws {
        var checked = doc
        try Directory.assign(&checked)
        guard let row = doc.record(record.profile), row.generation == record.generation, row.addingOp == nil,
              RuntimeFS.sha256(Data(row.displayName.utf8)) == record.spelling,
              row.state == "removing", row.removingOp == record.transaction,
              try users(record).isEmpty, try workerGone(record),
              UnleasedInstances.probe(AssistantProfile.extraDataRoot(record.profile)) == .free,
              row.activeTx.values.allSatisfy({ Directory.validGeneration($0.txId)
                  && ProfileFileLock.probe(Registry.Paths.live.txLease($0.txId)) == .dead })
        else { throw Refusal(.stopFailed) }
    }

    /// Runner reservations are outside the profile. A late claim rechecks
    /// active membership under this same worker lock. Leave other tickets
    /// intact, including those of a supervisor that outlived its starter.
    static func workerGone(_ record: Receipt, retire: Bool = false) throws -> Bool {
        let dir = try ExtrasRunner.directory(.live)
        if case .absent = dir.read(ExtrasRunner.ledger) {
            guard case .absent = dir.read(ExtrasRunner.address), dir.stillNamed() else { throw Refusal(.stopFailed) }
            return true
        }
        func gone(_ slots: ExtrasRunner.Slots) throws -> Bool {
            guard let slot = slots[record.profile] else { return true }
            guard slot.ticket.mainGeneration == record.main, slot.ticket.generation == record.generation,
                  slot.ticket.profile == record.profile else { throw Refusal(.stopFailed) }
            return slot.worker?.gone != false
        }
        // A busy ledger is no answer. Look again for up to a second.
        if retire {
            return try ExtrasRunner.edit(dir, wait: 1) { slots in
                guard try gone(slots) else { return false }
                slots.removeValue(forKey: record.profile)
                return true
            }
        }
        let lock = try ExtrasRunner.lockWorkers(dir, wait: 1, shared: true)
        defer { lock.release() }
        guard let slots = try ExtrasRunner.workers(in: dir), dir.stillNamed() else { throw Refusal(.unavailable) }
        return try gone(slots)
    }

    /// After sealing there is no rollback or new stop. The registry row
    /// reserves the id until both folders are out of the way. They are only
    /// moved here: what is in them goes later, and can't stop anything.
    func finishDeletion(_ record: Receipt, _ journal: Journal, _ access: Access,
                        _ admission: FirstAddAdmission) throws {
        let paths = directory.paths
        let identity = try Directory.identityLock(paths)
        defer { identity.release() }
        let share = try ChatGPTShare.takeLock()
        defer { share?.release() }
        guard record.kind == "delete", AssistantProfile.isUsableExtraName(record.profile) else { throw Refusal(.unavailable) }
        let witness = record.witness(.erasing)
        func verify() throws {
            try AssistantChanges.wait {
                try journal.verify(record)
                try admission.verify()
                guard let doc = try Registry.read(paths), doc.lifecycle == witness,
                      doc.record(AssistantProfile.defaultName)?.generation == record.main,
                      doc.directory?.number == record.base else {
                    throw Refusal(.stale)
                }
                try Self.drained(record, doc)
                try AssistantFolders.check(doc, record.profile)
                try authorize(access)
            }
        }
        try verify()
        try PrivateStorage.fsyncDirectory(paths.root.path)
        guard try Self.workerGone(record, retire: true) else { throw Refusal(.stopFailed) }
        try verify()
        removal.disableUnit(record.profile)
        try verify()
        removal.removePreferences(record.profile)
        // Drain migrations that started while the registry still said active.
        // Never acquire registry.lock or the in-process keychain lock under
        // the account lock. No migration may freshly select a removing row.
        do {
            guard case .acquired(let accounts) = ProfileFileLock.take(
                MachinePaths.defaultConfigRoot().appendingPathComponent("secrets.lock"), waitSeconds: 10, shared: true
            ) else { throw Refusal(.busy) }
            accounts.release()
        }
        let folders = AssistantFolders.of(record.profile)
        for (index, url) in folders.enumerated() {
            try verify()
            try AssistantFolders.moveAside(url)
            if index == 0 { try checkpoint(.afterFirstRoot) }
        }
        try verify()
        AssistantBoard.removeFiles(profile: record.profile)
        let publish = Publication { _ in
            try verify()
            for url in folders {
                if try AssistantFolders.present(url) { throw Refusal(.unavailable) }
            }
        }
        try Registry.withLock(paths, publication: publish) { stored in
            guard var doc = stored, doc.lifecycle == witness, doc.index(record.profile) != nil else {
                throw Refusal(.stale)
            }
            try Self.drained(record, doc)
            try Self.publishRemoval(&doc, record)
            stored = doc
        }
    }

    static func publishRemoval(_ doc: inout Document, _ record: Receipt) throws {
        guard record.kind == "delete", AssistantProfile.isUsableExtraName(record.profile),
              doc.lifecycle == record.witness(.erasing),
              doc.directory?.number == record.base, doc.record(AssistantProfile.defaultName)?.generation == record.main,
              let i = doc.index(record.profile), doc.records[i].generation == record.generation,
              doc.records[i].state == "removing", doc.records[i].removingOp == record.transaction,
              doc.records[i].addingOp == nil, RuntimeFS.sha256(Data(doc.records[i].displayName.utf8)) == record.spelling
        else { throw Refusal(.stale) }
        doc.records.remove(at: i)
        try doc.directory?.advance()
        _ = try Directory.roster(doc)
        doc.lifecycle = record.witness(.applied)
    }
}
