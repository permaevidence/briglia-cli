import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Machine upgrade coordination records (MULTI_ASSISTANT_PLAN §6), all in
/// `<default data root>/machine/upgrade/`: `upgrade.lock` (the upgrader's
/// lease), `barrier.json`, `ack/<lease uuid>.json`, `journal.json`,
/// `installed.json` and the retained backups of the old binary and bundle.
enum UpgradeBarrier {
    // MARK: Paths

    struct Paths {
        var root: URL
        var lock: URL { root.appendingPathComponent("upgrade.lock") }
        var barrier: URL { root.appendingPathComponent("barrier.json") }
        var ackDir: URL { root.appendingPathComponent("ack", isDirectory: true) }
        func ack(_ leaseUUID: String) -> URL { ackDir.appendingPathComponent("\(leaseUUID).json") }
        var journal: URL { root.appendingPathComponent("journal.json") }
        var installed: URL { root.appendingPathComponent("installed.json") }
        var putBack: URL { root.appendingPathComponent("put-back.json") }

        static var live: Paths { Paths(root: MachinePaths.machineDir().appendingPathComponent("upgrade", isDirectory: true)) }
    }

    // MARK: Records

    enum State: String, Codable { case open, committed, cancelled, closed, stuck }

    struct Participant: Codable, Equatable {
        var profile: String
        var generation: String?
        var lease: String
        var incarnation: String
        var coordinator: Bool
    }

    struct Coordinator: Codable, Equatable {
        var lease: String
        var pid: Int32
        var processStartTime: String
    }

    struct Record: Codable, Equatable {
        var id: String
        var state: State
        var targetVersion: String
        var targetSequence: Int
        var openedAt: Date
        var coordinator: Coordinator
        var participants: [Participant]?
        /// Set at commit: the identity of the installed pair.
        var committedBinarySHA256: String?
        var reason: String?
        /// Set at closure: profiles whose participant process died after the
        /// commit without acking `restarted` (UpgradeBarrier+NotRestarted).
        /// Absent (never encoded) when everyone came back.
        var notRestarted: [String]? = nil
        /// When `notRestarted` was recorded.
        var closedAt: Date? = nil
        var executable: String?
        var intentID: String?
        var rolledBack: Identity?
        /// With `rolledBack`: it stopped before the first file was moved, so nothing had to be put back.
        var untouched: Bool?
        /// Signed reinstall receipt, independent of any surviving journal.
        var replacement: Installed?
        /// Only the journal present at verification can be retired on retry.
        var replacementJournalSHA256: String?

        /// A barrier that still holds admission (or blocks sessions).
        var isActive: Bool { state == .open || state == .committed || state == .stuck }
    }

    enum AckState: String, Codable { case busy, parked, restarted }

    struct Ack: Codable, Equatable {
        var barrierId: String
        var incarnation: String
        var state: AckState
        var reason: String?
        var releaseSequence: Int?
    }

    struct Identity: Codable, Equatable {
        var binarySHA256: String
        var bundleHash: String
    }

    enum Phase: String, Codable { case prepared, moving, placed, verified, committed }

    struct Journal: Codable, Equatable {
        var barrierId: String
        var phase: Phase
        /// The step about to run while `moving` (for diagnostics).
        var nextStep: String?
        var old: Identity
        var new: Identity
        var newVersion: String
        var newSequence: Int
        var executable: String
        var bundle: String
        var backupBinary: String
        var backupBundle: String
        var stagedBinary: String
        var stagedBundle: String
        var bundleExisted: Bool
        var stagedDevice: UInt64?
        var stagedInode: UInt64?
        var originalDevice: UInt64?
        var originalInode: UInt64?
        var intentID: String?
    }

    struct Installed: Codable, Equatable {
        var version: String
        var sequence: Int
        var executable: String
        var binarySHA256: String
        var bundleHash: String
    }

    /// The version whose files were last moved in here and that isn't in place: it was put back, or its update broke
    /// off. It never starts by itself again, whoever had asked for it. Kept apart from the barrier, which the next
    /// attempt replaces, also one that ends before anything is moved.
    struct PutBack: Codable, Equatable {
        var version: String
        var sequence: Int
    }

    // MARK: IO

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    enum ReadResult<T> { case absent, value(T), malformed(String) }

    static func readFile<T: Decodable>(_ url: URL, as type: T.Type) -> ReadResult<T> {
        let data: Data
        do {
            let dir = try UpgradeFiles.folder(url.deletingLastPathComponent(), create: false)
            switch dir.read(url.lastPathComponent) {
            case .absent: return .absent
            case .value(let bytes): data = bytes
            case .notKnown: throw UpgradeRefusal.unreadable
            }
            guard dir.stillNamed() else { throw UpgradeRefusal.unreadable }
        } catch UpgradeFiles.Missing.directory { return .absent }
        catch { return .malformed("cannot read \(url.lastPathComponent)") }
        guard let value = try? decoder().decode(T.self, from: data) else { return .malformed("\(url.lastPathComponent) is malformed") }
        return .value(value)
    }

    static func writeFile<T: Encodable>(_ value: T, to url: URL) throws {
        let dir = try UpgradeFiles.folder(url.deletingLastPathComponent(), create: true)
        try dir.replace(url.lastPathComponent, with: encoder().encode(value))
        guard dir.stillNamed() else { throw UpgradeRefusal.unreadable }
    }

    /// The current barrier; a malformed file reads as a stuck barrier (fail
    /// closed: admission stays paused, sessions refuse).
    static func current(_ paths: Paths = .live) -> Record? {
        switch readFile(paths.barrier, as: Record.self) {
        case .absent: return nil
        case .value(let r): return r
        case .malformed(let why):
            return Record(id: "malformed", state: .stuck, targetVersion: "?", targetSequence: 0, openedAt: Date(),
                          coordinator: Coordinator(lease: "", pid: 0, processStartTime: ""), participants: nil,
                          committedBinarySHA256: nil, reason: why)
        }
    }

    static func writeBarrier(_ record: Record, _ paths: Paths = .live) throws { try writeFile(record, to: paths.barrier) }

    /// One note is enough for all up to its version (`automaticRefusal`), so that of a newer one stays.
    static func wasPutBack(_ version: String, _ sequence: Int, _ paths: Paths = .live) throws {
        if case .value(let last) = readFile(paths.putBack, as: PutBack.self), last.sequence > sequence { return }
        try writeFile(PutBack(version: version, sequence: sequence), to: paths.putBack)
    }

    /// Makes the first move of an update, and notes the version before that: from then on nothing can lose it, whatever
    /// interrupts the update or its rollback. If nothing is moved, only what an earlier attempt left here stays, unless that
    /// can't be read or brought back: then this version waits for a person.
    static func noting(_ version: String, _ sequence: Int, _ paths: Paths = .live, firstMove: () throws -> Void) throws {
        let earlier = readFile(paths.putBack, as: PutBack.self)
        do {
            try wasPutBack(version, sequence, paths)
            try firstMove()
        } catch {
            switch earlier {
            case .absent: tookIn(sequence, paths)
            case .value(let last): try? writeFile(last, to: paths.putBack)
            case .malformed: break
            }
            throw error
        }
    }

    /// Once that version, or a newer one, is in place for good, it says nothing any more. Nor does one that can't be read.
    /// As long as a recovery could still put the previous version back, it stays.
    static func tookIn(_ sequence: Int, _ paths: Paths = .live) {
        switch readFile(paths.putBack, as: PutBack.self) {
        case .absent: return
        case .value(let last) where last.sequence > sequence: return
        case .value, .malformed: try? UpgradeFiles.remove(paths.putBack)
        }
    }

    /// Why nobody but a person may start this version, if so: it was put back, or a newer one was. Without a readable answer
    /// it isn't started either.
    static func automaticRefusal(_ sequence: Int, _ paths: Paths = .live) -> UpgradeRefusal? {
        switch readFile(paths.putBack, as: PutBack.self) {
        case .absent: return nil
        case .value(let last): return last.sequence >= sequence ? .putBack : nil
        case .malformed: return .busy
        }
    }

    static func readAck(_ uuid: String, _ paths: Paths = .live) -> Ack? {
        guard !uuid.contains("/") else { return nil }
        if case .value(let a) = readFile(paths.ack(uuid), as: Ack.self) { return a }
        return nil
    }

    static func writeAck(_ ack: Ack, lease: String, _ paths: Paths = .live) {
        guard !lease.contains("/") else { return }
        try? writeFile(ack, to: paths.ack(lease))
    }

    static func clearAcks(_ paths: Paths = .live) {
        guard let dir = try? UpgradeFiles.folder(paths.ackDir, create: false),
              let entries = fdopendir(dup(dir.descriptor)) else { return }
        defer { closedir(entries) }
        while let entry = readdir(entries) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) { String(cString: $0) }
            }
            if name.hasSuffix(".json") { try? dir.remove(name) }
        }
    }

    static func journal(_ paths: Paths = .live) -> ReadResult<Journal> { readFile(paths.journal, as: Journal.self) }

    static func writeJournal(_ j: Journal, _ paths: Paths = .live) throws { try writeFile(j, to: paths.journal) }

    // MARK: Identities

    static func sha256(file url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        } catch { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A content hash of a bundle directory: sorted relative paths, each
    /// with its file's SHA-256 (symlinks by target). nil when unreadable.
    static func bundleHash(_ dir: URL) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              let walker = fm.enumerator(atPath: dir.path) else { return nil }
        var lines: [String] = []
        while let rel = walker.nextObject() as? String {
            let url = dir.appendingPathComponent(rel)
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            switch st.st_mode & S_IFMT {
            case S_IFREG:
                guard let h = sha256(file: url) else { return nil }
                lines.append("f \(rel) \(h)")
            case S_IFLNK:
                lines.append("l \(rel) \((try? fm.destinationOfSymbolicLink(atPath: url.path)) ?? "?")")
            case S_IFDIR:
                lines.append("d \(rel)")
            default:
                lines.append("o \(rel)")
            }
        }
        lines.sort()
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func identity(binary: URL, bundle: URL) -> Identity? {
        guard let b = sha256(file: binary) else { return nil }
        let h = bundleHash(bundle) ?? "absent"
        return Identity(binarySHA256: b, bundleHash: h)
    }

    // MARK: Installed release (§5.1)

    /// `installed.json` only when its recorded identities equal what is on
    /// disk now; otherwise nil (a stale record after an external install is
    /// never trusted).
    static func validatedInstalled(_ paths: Paths = .live, executable: URL = UpgradeService.executableURL) -> Installed? {
        guard case .value(let rec) = readFile(paths.installed, as: Installed.self) else { return nil }
        guard rec.executable == executable.path, sha256(file: executable) == rec.binarySHA256 else { return nil }
        let bundle = executable.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)
        guard (bundleHash(bundle) ?? "absent") == rec.bundleHash else { return nil }
        return rec
    }

    /// `installed.json` for whoever needs the running program to be the
    /// installed one. Only an update writes that file, the installer does
    /// not: over a program that was installed by hand since, it still has
    /// the lower number of the last update. Then it says nothing about the
    /// running program and reads as absent.
    static func recordOfRunning(_ paths: Paths = .live, running: Int = ReleaseSequence.compiled) -> ReadResult<Installed> {
        let result = readFile(paths.installed, as: Installed.self)
        if case .value(let record) = result, isOutdated(record, paths, running: running) { return .absent }
        return result
    }

    /// An unfinished update has yet to write its record, or to take its
    /// program out again. Until then the old record stands as it is.
    static func isOutdated(_ record: Installed, _ paths: Paths = .live, running: Int = ReleaseSequence.compiled) -> Bool {
        guard record.sequence > 0, record.sequence < running, case .absent = journal(paths) else { return false }
        return current(paths)?.isActive != true
    }

    /// The installed release sequence: from a validated `installed.json`,
    /// else from the disk binary itself (`__release-identity`), else this
    /// binary's own compiled sequence when the disk binary is this image.
    static func installedSequence(_ paths: Paths = .live, executable: URL = UpgradeService.executableURL) -> Int? {
        if let rec = validatedInstalled(paths, executable: executable) { return rec.sequence }
        return releaseIdentity(of: executable)?.sequence
    }

    struct ReleaseIdentity: Codable { var version: String; var sequence: Int }

    /// Run `<binary> __release-identity` (resource-free, exempt from gates).
    static func releaseIdentity(of binary: URL) -> ReleaseIdentity? {
        let p = Process()
        p.executableURL = binary
        p.arguments = ["__release-identity"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: AssistantProfile.environmentKey)
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return try? JSONDecoder().decode(ReleaseIdentity.self, from: data)
    }

    /// §6.1: a member whose compiled sequence is older than the validated
    /// installed release re-execs the binary on disk (same argv). Returns
    /// only when no re-exec is needed.
    static let reexecGuardKey = "BRIGLIA_REEXEC_GUARD"
    /// `<barrier id> <old lease uuid>` set by `reexecIfOlder` for the new
    /// image; consumed (and unset) by `MemberEntry.enter`.
    static let reexecFromKey = "BRIGLIA_REEXEC_FROM_BARRIER"

    /// §6.1: a member whose RUNNING image (its compiled/loaded sequence, read
    /// once at start) is older than the disk-validated installed release
    /// re-execs the binary on disk (same argv). The running image is never
    /// identified by re-reading its pathname (that reads the replacement;
    /// Codex stage-2 R3). One attempt per installed identity
    /// (`BRIGLIA_REEXEC_GUARD`); a failed required exec fails closed (exit 75)
    /// instead of continuing on the old image. Returns only when no re-exec is
    /// needed.
    static func reexecIfOlder(_ paths: Paths = .live, runningSequence: Int = ReleaseSequence.compiled,
                              executable: URL = UpgradeService.executableURL,
                              exec: (String, [String]) -> Void = { path, args in
                                  var argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
                                  argv.append(nil)
                                  fflush(stdout); fflush(stderr)
                                  execv(path, argv)
                              }) {
        let rec: Installed
        if let barrier = current(paths), let old = barrier.rolledBack,
           let path = barrier.executable, path == executable.path,
           identity(binary: executable, bundle: executable.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)) == old {
            guard let disk = releaseIdentity(of: URL(fileURLWithPath: path)) else { MemberEntry.fail(stuckMessage, code: 75) }
            guard disk.sequence != runningSequence || disk.version != adaCLIVersion else { return }
            rec = Installed(version: disk.version, sequence: disk.sequence, executable: path,
                            binarySHA256: old.binarySHA256, bundleHash: old.bundleHash)
        } else {
            // A hosted launch belongs to the resolved executable selected
            // by the launcher. Only non-hosted enrolled members follow the
            // shared installation across paths.
            guard case .value(let raw) = readFile(paths.installed, as: Installed.self), raw.sequence > runningSequence else { return }
            let adopted = !HostContext.isHosted && CoordinationMode.active ? URL(fileURLWithPath: raw.executable) : executable
            guard let installed = validatedInstalled(paths, executable: adopted),
                  installed.sequence > runningSequence else { return }
            rec = installed
        }
        if ProcessInfo.processInfo.environment[reexecGuardKey] == "\(rec.binarySHA256):\(rec.sequence)" {
            // Already re-executed once for this installed identity and still
            // older: the installed record does not match the binary. Refuse.
            FileHandle.standardError.write(Data("✖ The installed Briglia (\(rec.version)) does not start as the recorded release; run `briglia upgrade --recover` or reinstall.\n".utf8))
            // Host contract: a start that ends here was refused, not lost.
            HostExitRecord.write(.startFailed, detail: "installed release")
            exit(75)
        }
        setenv(reexecGuardKey, "\(rec.binarySHA256):\(rec.sequence)", 1)
        // A participant of a committed barrier restarting this way carries
        // the barrier and its old lease across the exec, so the new image
        // acks `restarted` for it (it is not a missed restart; Codex R1).
        if let barrier = current(paths), barrier.state == .committed, let lease = MemberEntry.current,
           barrier.participants?.contains(where: { $0.lease == lease.uuid }) == true {
            setenv(reexecFromKey, "\(barrier.id) \(lease.uuid)", 1)
        }
        // Host contract: the updated image is this same launch (the host's
        // launch stays the host's launch: the same instance, the next
        // image), exactly as across `/restart`.
        if HostContext.isAdopted {
            HostContext.prepareForReexec()
            HostExitRecord.write(.reexec)
        }
        // (0.2.80) A descriptor 2 that was closed at this process's start
        // crosses this exec, and only this one (the new image consumes it).
        if AdaCLI.stderrWasClosedAtStart { setenv(AdaCLI.stderrWasClosedKey, "1", 1) }
        exec(rec.executable, RestartArgv.current)
        unsetenv(AdaCLI.stderrWasClosedKey)
        // Only reached when exec failed: never continue on the old image.
        let failure = String(cString: strerror(errno))
        FileHandle.standardError.write(Data("✖ Could not start the updated Briglia (\(failure)); try again in a minute.\n".utf8))
        // A controlled refusal of this start, in place of the restart's
        // record written just above.
        HostExitRecord.write(.startFailed, detail: "update exec")
        exit(75)
    }

    /// The pair on disk is the committed one (§6.3 step 9 boundary): the
    /// barrier's committed binary hash equals the installed binary's.
    static func committedPairOnDisk(_ barrier: Record, paths: Paths = .live) -> Bool {
        guard let expected = barrier.committedBinarySHA256, case .value(let rec) = readFile(paths.installed, as: Installed.self),
              rec.binarySHA256 == expected, barrier.executable == nil || barrier.executable == rec.executable,
              !HostContext.isHosted || rec.executable == UpgradeService.executableURL.path else { return false }
        return validatedInstalled(paths, executable: URL(fileURLWithPath: rec.executable)) != nil
    }

    // MARK: Messages (EN/IT)

    static let repairMessage = "If the executable is missing, rerun the Briglia installer, then run briglia upgrade --recover --accept-reinstall."
    static let updatingMessage = "Briglia is updating; try again in a minute. / Briglia si sta aggiornando; riprova tra un minuto."
    static let stuckMessage = "Briglia's update could not be completed or undone automatically; run `briglia upgrade --recover`. / L'aggiornamento di Briglia non si è potuto completare né annullare da solo; esegui `briglia upgrade --recover`."
}
