import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The release sequence of the binary+bundle pair this process runs from
/// (MULTI_ASSISTANT_PLAN §5.1, §6). Normally the compiled-in sequence. In a
/// development build, with `BRIGLIA_TEST_BUNDLE_SEQUENCE=1`, it is read from
/// `<bundle next to the executable>/test-release-sequence`, so a barrier test
/// can install a "newer" pair made from the same binary.
enum ReleaseSequence {
    static let testKey = "BRIGLIA_TEST_BUNDLE_SEQUENCE"
    static let testFileName = "test-release-sequence"

    static func of(executable: URL) -> Int {
        guard adaCLIVersion.hasSuffix("-dev"), ProcessInfo.processInfo.environment[testKey] == "1" else {
            return adaCLIReleaseSequence
        }
        let file = executable.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)
            .appendingPathComponent(testFileName)
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let n = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return adaCLIReleaseSequence }
        return n
    }

    /// This running image (read once: the exec'd image reads it again).
    static let compiled: Int = of(executable: UpgradeService.executableURL)
}

/// A downloaded, verified pair waiting to be installed.
struct StagedUpgrade {
    var version: String
    var sequence: Int
    var binary: URL
    var bundle: URL
    /// Removed by the caller when the upgrade ends.
    var tempDirectory: URL?
}

/// The publication journal and swap (§6.3 step 7) and the recovery table
/// (§6.5). Every journal transition is an atomic write with file and parent
/// fsync; backups of the old pair are KEPT until the barrier closes.
enum UpgradeJournal {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        let reason: UpgradeCoordinator.Reason
        init(_ text: String, reason: UpgradeCoordinator.Reason = .unwritable) {
            description = text
            self.reason = reason
        }
    }

    /// Dev-only kill points (`BRIGLIA_UPGRADE_KILL=<point>`): the process
    /// exits at once, like a crash, so recovery can be tested.
    static func killPoint(_ name: String) {
        guard adaCLIVersion.hasSuffix("-dev"), ProcessInfo.processInfo.environment["BRIGLIA_UPGRADE_KILL"] == name else { return }
        FileHandle.standardError.write(Data("[test] killed at \(name)\n".utf8))
        _exit(91)
    }

    static func names(barrierId: String, installDir: URL) -> (stagedBinary: URL, stagedBundle: URL, backupBinary: URL, backupBundle: URL) {
        let tag = String(barrierId.prefix(12))
        return (installDir.appendingPathComponent(".briglia-upgrade-staged-\(tag)-bin"),
                installDir.appendingPathComponent(".briglia-upgrade-staged-\(tag)-bundle"),
                installDir.appendingPathComponent(".briglia-upgrade-backup-\(tag)-bin"),
                installDir.appendingPathComponent(".briglia-upgrade-backup-\(tag)-bundle"))
    }

    /// Run the installed binary's resource check as an exempt installer
    /// probe (it carries the barrier token; valid only while this process
    /// holds `upgrade.lock` for that barrier).
    static func probeInstalled(_ binary: URL, barrierId: String) -> Bool {
        let p = Process()
        p.executableURL = binary
        p.arguments = ["bundle-check"]
        var env = ProcessInfo.processInfo.environment
        env["BRIGLIA_UPGRADE_PROBE"] = barrierId
        env.removeValue(forKey: AssistantProfile.environmentKey)
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// The update stopped before anything moved: the placement lock stayed
    /// busy, the check under it refused, or the installed pair could not be
    /// read. No journal was written and the staged copies are gone, so the
    /// caller cancels plainly (no recovery is needed).
    struct NothingMoved: Error, CustomStringConvertible {
        let description: String
        let reason: UpgradeCoordinator.Reason
    }
    nonisolated(unsafe) static var failSecondCopyForTesting = false

    /// prepared → moving → placed → verified. The caller then writes
    /// `installed.json`, commits the journal and the barrier (§6.3 step 8).
    /// `underLock` runs once the shared placement lock is held, before the
    /// installed pair is read and the journal written: a refusal (its text)
    /// ends the update with nothing moved, whatever another installer placed
    /// during the wait.
    static func swap(_ staged: StagedUpgrade, barrierId: String, executable: URL,
                     paths: UpgradeBarrier.Paths = .live,
                     expected: UpgradeIntent.Evidence? = nil,
                     afterJournal: () throws -> Void = {},
                     underLock: () -> String? = { nil }) throws -> UpgradeBarrier.Journal {
        let fm = FileManager.default
        let installDir = executable.deletingLastPathComponent()
        let bundle = installDir.appendingPathComponent(BundleCheck.bundleName)
        guard let new = UpgradeBarrier.identity(binary: staged.binary, bundle: staged.bundle) else {
            throw Failure("cannot read the downloaded build; nothing was changed")
        }
        let n = names(barrierId: barrierId, installDir: installDir)
        for leftover in [n.stagedBinary, n.stagedBundle] { try? fm.removeItem(at: leftover) }
        // Stage in the install directory under this barrier's own names
        // (same-volume renames below).
        var journaled = false
        defer {
            if !journaled {
                for p in [n.stagedBinary, n.stagedBundle] { try? fm.removeItem(at: p) }
            }
        }
        func nothingMoved(_ why: String, _ reason: UpgradeCoordinator.Reason = .trust) -> NothingMoved {
            NothingMoved(description: why, reason: reason)
        }
        do {
            try fm.copyItem(at: staged.binary, to: n.stagedBinary)
            if adaCLIVersion.hasSuffix("-dev"), failSecondCopyForTesting { throw POSIXError(.ENOSPC) }
            try fm.copyItem(at: staged.bundle, to: n.stagedBundle)
        } catch { throw nothingMoved(error.localizedDescription, .unwritable) }
        UpgradeService.swapHook("staged", staged.binary)
        // The shared placement lock, after the upgrade lock the caller holds,
        // and before the installed pair is read or anything is journaled.
        let placement: InstallPlacementLock?
        do { placement = try UpgradeService.placementLock(in: installDir) } catch {
            throw nothingMoved(error.localizedDescription, (error as? UpgradeService.UpgradeError)?.placementBusy == true ? .busy : .unwritable)
        }
        defer { placement?.release() }
        UpgradeService.swapHook("locked", staged.binary)
        if let expected {
            guard placement != nil, expected.executable == executable.path, expected.pair == new,
                  UpgradeBarrier.identity(binary: n.stagedBinary, bundle: n.stagedBundle) == new else {
                throw nothingMoved("trust_refused")
            }
        }
        // A bundle that is there but cannot be hashed is unreadable too (its
        // identity would otherwise read "absent").
        guard let old = UpgradeBarrier.identity(binary: executable, bundle: bundle),
              old.bundleHash != "absent" || !fm.fileExists(atPath: bundle.path) else {
            throw nothingMoved("cannot read the installed build; nothing was changed")
        }
        var stagedInfo = stat(), original = stat()
        guard lstat(executable.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
              lstat(n.stagedBinary.path, &stagedInfo) == 0, stagedInfo.st_mode & S_IFMT == S_IFREG else {
            throw nothingMoved("cannot verify the staged executable")
        }
        if let refusal = underLock() { throw nothingMoved(refusal) }
        var j = UpgradeBarrier.Journal(barrierId: barrierId, phase: .prepared, nextStep: nil, old: old, new: new,
                                       newVersion: staged.version, newSequence: staged.sequence,
                                       executable: executable.path, bundle: bundle.path,
                                       backupBinary: n.backupBinary.path, backupBundle: n.backupBundle.path,
                                       stagedBinary: n.stagedBinary.path, stagedBundle: n.stagedBundle.path,
                                       bundleExisted: fm.fileExists(atPath: bundle.path))
        j.originalDevice = UInt64(truncatingIfNeeded: original.st_dev)
        j.originalInode = UInt64(original.st_ino)
        j.stagedDevice = UInt64(truncatingIfNeeded: stagedInfo.st_dev)
        j.stagedInode = UInt64(stagedInfo.st_ino)
        if expected != nil { j.intentID = UpgradeBarrier.current(paths)?.intentID }
        try UpgradeBarrier.writeJournal(j, paths)
        journaled = true
        killPoint("prepared")
        try afterJournal()
        UpgradeService.swapHook("installing", staged.binary)
        func step(_ name: String, _ body: () throws -> Void) throws {
            j.phase = .moving; j.nextStep = name
            try UpgradeBarrier.writeJournal(j, paths)
            killPoint("moving-\(name)")
            try body()
            killPoint("moved-\(name)")
        }
        try step("binary-aside") {
            try UpgradeBarrier.noting(staged.version, staged.sequence, paths) {
                killPoint("noted-binary-aside")
                try fm.moveItem(at: executable, to: n.backupBinary)
            }
        }
        UpgradeService.swapHook("binary-aside", staged.binary)
        if j.bundleExisted { try step("bundle-aside") { try fm.moveItem(at: bundle, to: n.backupBundle) } }
        try step("binary-in") { try fm.moveItem(at: n.stagedBinary, to: executable) }
        try step("bundle-in") { try fm.moveItem(at: n.stagedBundle, to: bundle) }
        j.phase = .placed; j.nextStep = nil
        try UpgradeBarrier.writeJournal(j, paths)
        killPoint("placed")
        guard verifyPair(j, expect: j.new) else { throw Failure("the installed build does not match the download") }
        guard probeInstalled(executable, barrierId: barrierId) else { throw Failure("the installed build failed its resource check") }
        j.phase = .verified
        try UpgradeBarrier.writeJournal(j, paths)
        killPoint("verified")
        return j
    }

    static func verifyPair(_ j: UpgradeBarrier.Journal, expect: UpgradeBarrier.Identity) -> Bool {
        UpgradeBarrier.identity(binary: URL(fileURLWithPath: j.executable), bundle: URL(fileURLWithPath: j.bundle)) == expect
    }

    /// §6.3 step 8: installed.json, then journal committed, then barrier
    /// committed — each idempotent.
    static func commit(_ j: UpgradeBarrier.Journal, barrier: inout UpgradeBarrier.Record,
                       paths: UpgradeBarrier.Paths = .live) throws {
        var j = j
        let installed = UpgradeBarrier.Installed(version: j.newVersion, sequence: j.newSequence, executable: j.executable,
                                                 binarySHA256: j.new.binarySHA256, bundleHash: j.new.bundleHash)
        try UpgradeBarrier.writeFile(installed, to: paths.installed)
        killPoint("installed")
        j.phase = .committed
        try UpgradeBarrier.writeJournal(j, paths)
        killPoint("journal-committed")
        barrier.state = .committed
        barrier.committedBinarySHA256 = j.new.binarySHA256
        try UpgradeBarrier.writeBarrier(barrier, paths)
        killPoint("barrier-committed")
    }

    /// After an interrupted rollback a hash alone is ambiguous (two
    /// releases can ship the same binary). Require the original rename.
    /// The file number shows it: every rename stays in one folder. The
    /// number of the disk can be another one after a restart, so it is only
    /// written, for older versions, and never compared.
    static func originalInPlace(_ j: UpgradeBarrier.Journal) -> Bool {
        var info = stat()
        return lstat(j.executable, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && j.originalInode == UInt64(info.st_ino)
            && UpgradeBarrier.sha256(file: URL(fileURLWithPath: j.executable)) == j.old.binarySHA256
    }

    /// Put the old pair back from the recorded backups/staged paths, then
    /// verify it against `journal.old`. Never guesses a path.
    static func restoreOld(_ j: UpgradeBarrier.Journal) -> Bool {
        let fm = FileManager.default
        let exe = URL(fileURLWithPath: j.executable), bundle = URL(fileURLWithPath: j.bundle)
        let backupBin = URL(fileURLWithPath: j.backupBinary), backupBundle = URL(fileURLWithPath: j.backupBundle)
        // Renames back into place hold the shared placement lock too.
        var placement: InstallPlacementLock?
        if fm.fileExists(atPath: backupBin.path) || (j.bundleExisted && fm.fileExists(atPath: backupBundle.path)) {
            do { placement = try UpgradeService.placementLock(in: exe.deletingLastPathComponent(),
                                                              timeout: 2 * UpgradeService.placementLockWait) } catch { return false }
            if j.intentID != nil && placement == nil { return false }
        }
        defer { placement?.release() }
        // Never overwrite an independent install, including a repair during
        // the binary-aside gap. An unknown pair requires explicit repair.
        if fm.fileExists(atPath: exe.path) {
            guard let disk = UpgradeBarrier.sha256(file: exe),
                  disk == j.old.binarySHA256 || disk == j.new.binarySHA256 else { return false }
            if fm.fileExists(atPath: backupBin.path) {
                var info = stat()
                guard !fm.fileExists(atPath: j.stagedBinary), lstat(exe.path, &info) == 0,
                      j.stagedInode == UInt64(info.st_ino) else { return false }
            }
        }
        if (j.intentID != nil || j.phase == .moving), fm.fileExists(atPath: bundle.path) {
            guard let disk = UpgradeBarrier.bundleHash(bundle), disk == j.old.bundleHash || disk == j.new.bundleHash else { return false }
        }
        var proof = j
        if fm.fileExists(atPath: backupBin.path) {
            var original = stat()
            guard lstat(backupBin.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
                  UpgradeBarrier.sha256(file: backupBin) == j.old.binarySHA256 else { return false }
            // Older journals can still prove a rename made in this call.
            // Never fill missing identity from the installed path itself.
            let inode = UInt64(original.st_ino)
            if proof.originalInode == nil { proof.originalInode = inode }
            guard proof.originalInode == inode else { return false }
            try? fm.removeItem(at: exe)
            guard (try? fm.moveItem(at: backupBin, to: exe)) != nil else { return false }
        }
        killPoint("recovery-binary-restored")
        if j.bundleExisted, fm.fileExists(atPath: backupBundle.path) {
            guard originalInPlace(proof), UpgradeBarrier.bundleHash(backupBundle) == j.old.bundleHash else { return false }
            try? fm.removeItem(at: bundle)
            guard (try? fm.moveItem(at: backupBundle, to: bundle)) != nil else { return false }
        }
        try? fm.removeItem(at: URL(fileURLWithPath: j.stagedBinary))
        try? fm.removeItem(at: URL(fileURLWithPath: j.stagedBundle))
        return verifyPair(j, expect: j.old)
    }

    static func valid(_ j: UpgradeBarrier.Journal, for barrier: UpgradeBarrier.Record) -> Bool {
        guard UUID(uuidString: barrier.id) != nil, j.barrierId == barrier.id, j.intentID == barrier.intentID,
              j.newVersion == barrier.targetVersion, j.newSequence == barrier.targetSequence,
              j.executable == (barrier.executable ?? UpgradeService.executableURL.path),
              j.executable.hasPrefix("/") else { return false }
        let exe = URL(fileURLWithPath: j.executable)
        let dir = exe.deletingLastPathComponent()
        let n = names(barrierId: barrier.id, installDir: dir)
        guard exe.standardizedFileURL.path == j.executable,
              j.bundle == dir.appendingPathComponent(BundleCheck.bundleName).path,
              j.backupBinary == n.backupBinary.path, j.backupBundle == n.backupBundle.path,
              j.stagedBinary == n.stagedBinary.path, j.stagedBundle == n.stagedBundle.path else { return false }
        for file in [j.executable, j.bundle, j.backupBinary, j.backupBundle, j.stagedBinary, j.stagedBundle] {
            var info = stat()
            if lstat(file, &info) == 0 {
                let binary = file == j.executable || file == j.backupBinary || file == j.stagedBinary
                guard info.st_mode & S_IFMT == (binary ? S_IFREG : S_IFDIR) else { return false }
            } else if errno != ENOENT { return false }
        }
        return true
    }

    static let repairReason = "independent installer repair"
    nonisolated(unsafe) static var failRepairUnlinkForTesting = false

    static func repairJournalDigest(_ paths: UpgradeBarrier.Paths) throws -> String? {
        switch HostFiles.read(paths.journal) {
        case .absent: return nil
        case .value(let data): return ReleaseSecurity.digest(data)
        case .notKnown: throw UpgradeRefusal.unreadable
        }
    }

    static func removeRepairJournal(_ paths: UpgradeBarrier.Paths) throws {
        if adaCLIVersion.hasSuffix("-dev"), failRepairUnlinkForTesting { throw UpgradeRefusal.unreadable }
        try UpgradeFiles.remove(paths.journal)
    }

    /// Caller holds upgrade.lock. Re-acquire placement before trusting the
    /// closed receipt. Never follow or delete paths from a retired journal.
    @discardableResult
    static func finishRepair(_ barrier: UpgradeBarrier.Record, _ paths: UpgradeBarrier.Paths) throws -> UpgradeBarrier.Installed {
        guard barrier.state == .closed, barrier.reason == repairReason, let path = barrier.executable,
              !HostContext.isHosted || path == UpgradeService.executableURL.path else { throw UpgradeRefusal.stale }
        let exe = URL(fileURLWithPath: path)
        guard let placement = try UpgradeService.placementLock(in: exe.deletingLastPathComponent(), timeout: 0)
        else { throw UpgradeRefusal.busy }
        defer { placement.release() }
        guard UpgradeBarrier.current(paths) == barrier,
              let receipt = UpgradeBarrier.validatedInstalled(paths, executable: exe),
              receipt.bundleHash != "absent", receipt.binarySHA256 == barrier.committedBinarySHA256,
              barrier.rolledBack == nil else { throw UpgradeRefusal.unreadable }
        let journal = UpgradeBarrier.journal(paths)
        if let signed = barrier.replacement {
            guard signed == receipt else { throw UpgradeRefusal.unreadable }
            if let surviving = try repairJournalDigest(paths) {
                guard surviving == barrier.replacementJournalSHA256 else { throw UpgradeRefusal.unreadable }
            }
        } else {
            // Previous writers recorded the binary digest in the barrier
            // and the full pair in installed.json. Require corroboration
            // for a surviving journal before retiring it.
            if case .value(let j) = journal {
                guard valid(j, for: barrier), j.new.binarySHA256 == receipt.binarySHA256,
                      j.new.bundleHash == receipt.bundleHash, j.newSequence == receipt.sequence,
                      j.newVersion == receipt.version else { throw UpgradeRefusal.unreadable }
            } else if case .malformed = journal { throw UpgradeRefusal.unreadable }
        }
        guard let image = UpgradeBarrier.releaseIdentity(of: exe),
              image.version == receipt.version, image.sequence == receipt.sequence else { throw UpgradeRefusal.unreadable }
        UpgradeBarrier.tookIn(receipt.sequence, paths)
        if case .absent = journal { return receipt }
        try removeRepairJournal(paths)
        return receipt
    }

    /// Closure cleanup: backups, the note of a version that was put back, and the journal go.
    static func cleanup(_ paths: UpgradeBarrier.Paths = .live) {
        guard let barrier = UpgradeBarrier.current(paths), barrier.state == .closed else { return }
        if barrier.reason == repairReason {
            _ = try? finishRepair(barrier, paths)
            return
        }
        guard case .value(let j) = UpgradeBarrier.journal(paths), j.phase == .committed, valid(j, for: barrier) else { return }
        for p in [j.backupBinary, j.backupBundle, j.stagedBinary, j.stagedBundle] { try? FileManager.default.removeItem(atPath: p) }
        // Only now can nothing put the previous version back any more. The journal goes last: interrupted before that, this
        // runs again.
        UpgradeBarrier.tookIn(j.newSequence, paths)
        try? UpgradeFiles.remove(paths.journal)
    }

    static let evidenceConflict = "The update evidence conflicts. Reinstall Briglia and run briglia upgrade --recover --accept-reinstall."

    // MARK: Recovery (§6.5)

    nonisolated(unsafe) static var failRollbackUnlinkForTesting = false

    enum RecoveryOutcome: Equatable {
        case nothing(String)
        case cancelled(String)
        case committed(String)
        case closedCleanup
        case stuck(String)
        case malformed(String)
    }

    /// The decision table over (journal phase × barrier state). The caller
    /// holds `upgrade.lock` and has re-read the barrier. `allowStuck`: only
    /// `briglia upgrade --recover` acts on a stuck barrier.
    static func recover(_ barrierIn: UpgradeBarrier.Record, allowStuck: Bool,
                        paths: UpgradeBarrier.Paths = .live,
                        probe: (URL, String) -> Bool = probeInstalled) -> RecoveryOutcome {
        var barrier = barrierIn
        if barrier.state == .closed, barrier.reason == repairReason {
            do { try finishRepair(barrier, paths); return .closedCleanup }
            catch { return .stuck(UpgradeBarrier.stuckMessage) }
        }
        if barrier.reason == evidenceConflict {
            return .stuck(evidenceConflict)
        }
        let journal: UpgradeBarrier.Journal?
        switch UpgradeBarrier.journal(paths) {
        case .absent: journal = nil
        case .value(let j):
            guard j.barrierId == barrier.id else { return .malformed("the update journal belongs to another update (\(j.barrierId)); nothing was changed") }
            guard valid(j, for: barrier) else { return .malformed("unsafe update journal paths; reinstall and run briglia upgrade --recover --accept-reinstall") }
            journal = j
        case .malformed(let why): return .malformed(why)
        }
        func write(_ state: UpgradeBarrier.State, _ reason: String? = nil) -> Bool {
            barrier.state = state
            if let reason { barrier.reason = reason }
            return (try? UpgradeBarrier.writeBarrier(barrier, paths)) != nil
        }
        func reverify(_ j: UpgradeBarrier.Journal) -> Bool {
            verifyPair(j, expect: j.new) && probe(URL(fileURLWithPath: j.executable), barrier.id)
        }
        func finishCommit(_ j: UpgradeBarrier.Journal) -> RecoveryOutcome {
            do { try commit(j, barrier: &barrier, paths: paths) } catch { return .stuck("could not record the finished update: \(error)") }
            return .committed("the new version \(j.newVersion) was already installed; the update is finished")
        }
        func rollBack(_ j: UpgradeBarrier.Journal) -> RecoveryOutcome {
            // The journal names each move before it is made: up to the first one, everything may still be where it was.
            let untouched = (j.phase == .prepared || j.nextStep == "binary-aside") && originalInPlace(j) && !FileManager.default.fileExists(atPath: j.backupBinary)
                && !FileManager.default.fileExists(atPath: j.backupBundle)
            if restoreOld(j) {
                // A rollback after commit (the stuck rows): installed.json must
                // not keep naming the pair that was just taken out.
                if case .value(let rec) = UpgradeBarrier.readFile(paths.installed, as: UpgradeBarrier.Installed.self),
                   rec.binarySHA256 == j.new.binarySHA256 {
                    try? UpgradeFiles.remove(paths.installed)
                }
                barrier.committedBinarySHA256 = nil
                barrier.rolledBack = j.old
                barrier.untouched = untouched ? true : nil
                // It was noted before the first move, except by a version that didn't do that yet. The previous version is
                // back either way, so nothing here depends on it.
                if !untouched { try? UpgradeBarrier.wasPutBack(j.newVersion, j.newSequence, paths) }
                guard write(.cancelled, "rolled back after an interrupted update") else { return .stuck("could not record rollback") }
                killPoint("rollback-recorded")
                return retireRollback(j)
            }
            if !FileManager.default.fileExists(atPath: j.backupBinary),
               FileManager.default.fileExists(atPath: j.backupBundle), !originalInPlace(j) {
                _ = write(.stuck, UpgradeBarrier.repairMessage)
                return .stuck(UpgradeBarrier.repairMessage)
            }
            _ = write(.stuck, "restoring the previous version failed")
            return .stuck("restoring the previous version failed; restore \(j.executable) from \(j.backupBinary) and \(j.bundle) from \(j.backupBundle)")
        }
        func retireRollback(_ j: UpgradeBarrier.Journal) -> RecoveryOutcome {
            guard barrier.rolledBack == j.old, barrier.committedBinarySHA256 == nil,
                  verifyPair(j, expect: j.old) else { return .malformed(evidenceConflict) }
            do {
                if adaCLIVersion.hasSuffix("-dev"), failRollbackUnlinkForTesting { throw UpgradeRefusal.unreadable }
                try UpgradeFiles.remove(paths.journal)
                return .cancelled("the interrupted update was undone; the previous version is installed")
            } catch { return .stuck("The rollback was verified but its journal could not be retired. Run briglia upgrade --recover.") }
        }
        switch barrier.state {
        case .closed:
            cleanup(paths)
            guard case .absent = UpgradeBarrier.journal(paths) else { return .stuck(UpgradeBarrier.stuckMessage) }
            return .closedCleanup
        case .cancelled:
            if let journal { return retireRollback(journal) }
            return .nothing("no update is in progress")
        case .stuck where !allowStuck:
            return .stuck(UpgradeBarrier.stuckMessage)
        case .open, .committed, .stuck:
            break
        }
        guard let j = journal else {
            switch barrier.state {
            case .open:
                _ = write(.cancelled, "the update stopped before installing anything")
                return .cancelled("the interrupted update had not installed anything")
            case .committed:
                return .nothing("the update is finished; assistants are restarting")
            default:
                // R5-3: a stuck barrier without its journal stays stuck.
                return .stuck("The update journal is missing. Reinstall Briglia and run briglia upgrade --recover --accept-reinstall.")
            }
        }
        switch (j.phase, barrier.state) {
        case (.prepared, .open), (.moving, .open), (.placed, .open):
            return rollBack(j)
        case (.verified, .open), (.committed, .open):
            // Re-verify the installed pair against `journal.new`; success
            // completes the idempotent commit writes (installed.json, journal,
            // barrier); failure → stuck (a committed journal is never treated
            // as an untouched install).
            guard reverify(j) else {
                _ = write(.stuck, "the installed build failed verification")
                return .stuck("the installed build failed verification; run `briglia upgrade --recover`")
            }
            return finishCommit(j)
        case (.committed, .committed):
            return .nothing("the update is finished; assistants are restarting")
        case (.prepared, .stuck), (.moving, .stuck), (.placed, .stuck):
            return rollBack(j)
        case (.verified, .stuck), (.committed, .stuck):
            if reverify(j) { return finishCommit(j) }
            return rollBack(j)
        default:
            return .stuck("unexpected update state (\(j.phase.rawValue), \(barrier.state.rawValue))")
        }
    }
}
