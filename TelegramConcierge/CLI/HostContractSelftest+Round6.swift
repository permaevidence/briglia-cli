import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The host folder is never written through a link; the restart clean-up
/// and the supervisor's lock; the exact `discover` verb; JSON booleans; the
/// hard stop of an accepted quit; late answers; the wording under the app.
enum HostContractRound6 {
    // MARK: Units

    static func units(_ log: HostCheckLog) {
        links(log)
        supervisorScan(log)
        entry(log)
        words(log)
    }

    private static func contents(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// Links where the host contract's folder and files belong: what they
    /// point to is never written, created or tightened.
    private static func links(_ log: HostCheckLog) {
        StoragePaths.ensureRoots()
        let fm = FileManager.default
        // The user's own files, on the same disk as the data root.
        let base = StoragePaths.dataRoot.deletingLastPathComponent().appendingPathComponent("users-own-\(UUID().uuidString.prefix(6))").path
        try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: base) }
        let userFile = base + "/notes.txt"
        try? Data("keep".utf8).write(to: URL(fileURLWithPath: userFile))
        HostContext.setForTesting(nil)
        let path = ["PATH": "/usr/bin:/bin"]

        try? fm.removeItem(at: HostFiles.directory)
        try? HostFiles.ensureDirectory()
        symlink(userFile, HostFiles.lastPath.path)
        let wrote = LastPath.recordAtStart(environment: path)
        log.check("HF1 a start does not write its tool folders through a link at host/last-path.json: the linked file keeps its contents and the link stays a link",
                  !wrote && contents(userFile) == "keep" && isLink(HostFiles.lastPath.path), "wrote=\(wrote) \(String(describing: contents(userFile)))")

        try? fm.removeItem(at: HostFiles.directory)
        let userFolder = base + "/folder"
        try? fm.createDirectory(atPath: userFolder, withIntermediateDirectories: true)
        chmod(userFolder, 0o755)
        symlink(userFolder, HostFiles.directory.path)
        let wroteThere = LastPath.recordAtStart(environment: path)
        var folder = stat()
        _ = stat(userFolder, &folder)
        let inside = (try? fm.contentsOfDirectory(atPath: userFolder)) ?? ["(unreadable)"]
        log.check("HF2 a `host` that is a link to another folder is left alone: nothing is written in that folder and its permissions stay as they were",
                  !wroteThere && folder.st_mode & 0o777 == 0o755 && inside.isEmpty && isLink(HostFiles.directory.path),
                  "wrote=\(wroteThere) mode=\(String(folder.st_mode & 0o777, radix: 8)) \(inside)")

        // A hosted Briglia: the exit record, the intent and the intent's lock.
        try? fm.removeItem(at: HostFiles.directory)
        try? HostFiles.ensureDirectory()
        HostContext.setForTesting(HostContractLab.hostedState(nonce: "nonce-links"))
        symlink(userFile, HostFiles.exit.path)
        let recorded = HostExitRecord.write(.signal)
        symlink(userFile, HostFiles.intent.path)
        var intentFailed = false
        if case .failed = HostIntent.writeStop(requestID: "r6") { intentFailed = true }
        unlink(HostFiles.intent.path)
        // (The attempt above took the lock first: its plain file is there.)
        unlink(HostFiles.intentLock.path)
        let wouldBeCreated = base + "/made-by-a-lock"
        symlink(wouldBeCreated, HostFiles.intentLock.path)
        var lockFailed = false
        if case .failed = HostIntent.writeStop(requestID: "r7") { lockFailed = true }
        HostContext.setForTesting(nil)
        log.check("HF3 a hosted Briglia writes neither its exit record nor its stop through a link (the record, the intent, the intent's lock): nothing is changed, and nothing is created where a link points",
                  !recorded && intentFailed && lockFailed && contents(userFile) == "keep" && !fm.fileExists(atPath: wouldBeCreated)
                  && !fm.fileExists(atPath: HostFiles.intent.path),
                  "recorded=\(recorded) intent=\(intentFailed) lock=\(lockFailed)")

        // A record that shares its file with another name: replaced, never
        // written into.
        try? fm.removeItem(at: HostFiles.directory)
        try? HostFiles.ensureDirectory()
        let hardLinked = link(userFile, HostFiles.lastPath.path) == 0
        let replaced = LastPath.recordAtStart(environment: path)
        log.check("HF4 a record that shares its file with another name (a hard link) is replaced, not written into: the other name keeps its contents",
                  hardLinked && replaced && contents(userFile) == "keep" && (contents(HostFiles.lastPath.path) ?? "").contains("\"schema\""),
                  "linked=\(hardLinked) replaced=\(replaced)")

        // A plain `host` open to the group, with the record a link: refused
        // before anything is tightened.
        try? fm.removeItem(at: HostFiles.directory)
        try? fm.createDirectory(at: HostFiles.directory, withIntermediateDirectories: true)
        chmod(HostFiles.directory.path, 0o755)
        symlink(userFile, HostFiles.lastPath.path)
        let refused = LastPath.recordAtStart(environment: path)
        var plain = stat()
        _ = stat(HostFiles.directory.path, &plain)
        log.check("HF6 a record that is refused changes nothing: a plain `host` of mode 0755 keeps its mode when its record is a link",
                  !refused && plain.st_mode & 0o777 == 0o755 && contents(userFile) == "keep", "mode=\(String(plain.st_mode & 0o777, radix: 8))")

        // The restart record of this launch, found through a `host` that is
        // a link: left where it is.
        try? fm.removeItem(at: HostFiles.directory)
        let movedHost = base + "/moved-host"
        try? fm.createDirectory(atPath: movedHost, withIntermediateDirectories: true)
        let nonce = "nonce-reexec-6"
        let record = HostExitRecord.payload(reason: .reexec, requestID: nil, intentCounter: 0, detail: nil, nonce: nonce,
                                            instanceID: "i", image: 1, now: 1)
        try? JSONSerialization.data(withJSONObject: record).write(to: URL(fileURLWithPath: movedHost + "/exit.json"))
        symlink(movedHost, HostFiles.directory.path)
        HostContext.setForTesting(HostContractLab.hostedState(nonce: nonce))
        HostExitRecord.clearReexecAtStart()
        HostContext.setForTesting(nil)
        let kept = fm.fileExists(atPath: movedHost + "/exit.json")
        unlink(HostFiles.directory.path)
        // The control: the same record in a plain `host` is removed.
        try? HostFiles.ensureDirectory()
        try? JSONSerialization.data(withJSONObject: record).write(to: HostFiles.exit)
        HostContext.setForTesting(HostContractLab.hostedState(nonce: nonce))
        HostExitRecord.clearReexecAtStart()
        HostContext.setForTesting(nil)
        log.check("HF5 a daemon's start does not remove a restart record through a `host` that is a link (the record stays where the link points); in a plain `host` it removes it as before",
                  kept && !fm.fileExists(atPath: HostFiles.exit.path), "kept=\(kept)")

        // An existing `host` is used as it is: its mode is never changed,
        // when the record is written and when it cannot be.
        try? fm.removeItem(at: HostFiles.directory)
        try? fm.createDirectory(at: HostFiles.directory, withIntermediateDirectories: true)
        chmod(HostFiles.directory.path, 0o755)
        let writtenWide = LastPath.recordAtStart(environment: path)
        var wide = stat()
        _ = stat(HostFiles.directory.path, &wide)
        try? fm.removeItem(at: HostFiles.directory)
        try? fm.createDirectory(at: HostFiles.directory, withIntermediateDirectories: true)
        chmod(HostFiles.directory.path, 0o555)
        let writtenReadOnly = getuid() == 0 ? false : LastPath.recordAtStart(environment: path)
        var readOnly = stat()
        _ = stat(HostFiles.directory.path, &readOnly)
        chmod(HostFiles.directory.path, 0o700)
        log.check("HF7 an existing `host` keeps its mode: written into at 0755 (the record is there, the folder still 0755), and at 0555, where the record cannot be written, still 0555 with nothing in it",
                  writtenWide && wide.st_mode & 0o777 == 0o755 && (getuid() == 0 || (!writtenReadOnly && readOnly.st_mode & 0o777 == 0o555))
                  && ((try? fm.contentsOfDirectory(atPath: HostFiles.directory.path)) ?? ["?"]).isEmpty,
                  "wide=\(String(wide.st_mode & 0o777, radix: 8)) readOnly=\(String(readOnly.st_mode & 0o777, radix: 8)) \(writtenWide) \(writtenReadOnly)")

        // `host` replaced by a link to a user's folder after it was opened:
        // the record goes into the folder that was opened, never through
        // the link.
        try? fm.removeItem(at: HostFiles.directory)
        try? HostFiles.ensureDirectory()
        let movedAway = base + "/opened-host"
        let usersFolder = base + "/users-folder"
        try? fm.createDirectory(atPath: usersFolder, withIntermediateDirectories: true)
        HostDir.afterOpenForTesting = {
            _ = rename(HostFiles.directory.path, movedAway)
            symlink(usersFolder, HostFiles.directory.path)
        }
        let swapped = LastPath.recordAtStart(environment: path)
        HostDir.afterOpenForTesting = nil
        let inOpened = fm.fileExists(atPath: movedAway + "/last-path.json")
        let inUsers = ((try? fm.contentsOfDirectory(atPath: usersFolder)) ?? ["?"]).isEmpty == false
        unlink(HostFiles.directory.path)
        try? fm.removeItem(atPath: movedAway)
        log.check("HF8 a `host` replaced by a link after it was opened is not followed: the record lands in the folder that was opened, and nothing in the folder the link points to",
                  swapped && inOpened && !inUsers, "written=\(swapped) inOpened=\(inOpened) inUsers=\(inUsers)")

        // A record that becomes a link while the new one is written: the
        // last look, right before the rename, leaves it alone.
        try? fm.removeItem(at: HostFiles.directory)
        try? HostFiles.ensureDirectory()
        try? Data("{\"schema\":1}".utf8).write(to: HostFiles.lastPath)
        HostDir.beforeFinalLookForTesting = { name in
            guard name == HostFiles.lastPath.lastPathComponent else { return }
            unlink(HostFiles.lastPath.path)
            symlink(userFile, HostFiles.lastPath.path)
        }
        let late = LastPath.recordAtStart(environment: path)
        HostDir.beforeFinalLookForTesting = nil
        let temporaries = ((try? fm.contentsOfDirectory(atPath: HostFiles.directory.path)) ?? ["?"]).filter { $0.hasPrefix(".") || $0 == "?" }
        log.check("HF9 a record that becomes a link while the new one is written is left alone: the last look, right before the rename, refuses; the link stays, the file it points to keeps its contents, and no temporary file is left",
                  !late && isLink(HostFiles.lastPath.path) && contents(userFile) == "keep" && temporaries.isEmpty, "late=\(late) \(temporaries)")

        // The restart record removed at the start is the file that was read:
        // another file that took its name since (a newer record of the same
        // launch) stays.
        try? fm.removeItem(at: HostFiles.directory)
        try? HostFiles.ensureDirectory()
        let restartNonce = "nonce-reexec-9"
        let restartRecord = HostExitRecord.payload(reason: .reexec, requestID: nil, intentCounter: 0, detail: nil, nonce: restartNonce,
                                                   instanceID: "i", image: 1, now: 1)
        let newerRecord = HostExitRecord.payload(reason: .stop, requestID: "r9", intentCounter: 2, detail: nil, nonce: restartNonce,
                                                 instanceID: "i", image: 2, now: 2)
        try? JSONSerialization.data(withJSONObject: restartRecord).write(to: HostFiles.exit)
        HostDir.beforeFinalLookForTesting = { name in
            guard name == HostFiles.exit.lastPathComponent else { return }
            let beside = HostFiles.directory.appendingPathComponent("newer-record")
            try? JSONSerialization.data(withJSONObject: newerRecord).write(to: beside)
            _ = rename(beside.path, HostFiles.exit.path)
        }
        HostContext.setForTesting(HostContractLab.hostedState(nonce: restartNonce))
        HostExitRecord.clearReexecAtStart()
        HostContext.setForTesting(nil)
        HostDir.beforeFinalLookForTesting = nil
        let remaining = (try? Data(contentsOf: HostFiles.exit)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        log.check("HF10 the restart record removed at a hosted start is the file that was read: a newer record that took its name after it was read stays",
                  remaining?["reason"] as? String == "stop" && remaining?["request_id"] as? String == "r9", "\(String(describing: remaining))")

        // The same file rewritten in place with a newer record (a restore
        // that copies over it) after it was read: it stays too.
        try? JSONSerialization.data(withJSONObject: restartRecord).write(to: HostFiles.exit)
        var before = stat()
        _ = stat(HostFiles.exit.path, &before)
        HostDir.beforeFinalLookForTesting = { name in
            guard name == HostFiles.exit.lastPathComponent, let handle = try? FileHandle(forWritingTo: HostFiles.exit),
                  let newer = try? JSONSerialization.data(withJSONObject: newerRecord) else { return }
            handle.truncateFile(atOffset: 0)
            handle.write(newer)
            handle.closeFile()
        }
        HostContext.setForTesting(HostContractLab.hostedState(nonce: restartNonce))
        HostExitRecord.clearReexecAtStart()
        HostContext.setForTesting(nil)
        HostDir.beforeFinalLookForTesting = nil
        var after = stat()
        let sameFile = stat(HostFiles.exit.path, &after) == 0 && after.st_ino == before.st_ino
        let rewritten = (try? Data(contentsOf: HostFiles.exit)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        log.check("HF14 the restart record is removed only while it holds the bytes that were read: the same file rewritten in place with a newer record stays",
                  sameFile && rewritten?["reason"] as? String == "stop", "same=\(sameFile) \(String(describing: rewritten))")

        // A newer record renamed over the restart record while its last
        // read is under way (after that read's descriptor was opened): the
        // entry is looked at once more before the removal, and it stays.
        try? JSONSerialization.data(withJSONObject: restartRecord).write(to: HostFiles.exit)
        // (The newer record is written into a file this check makes
        // exclusively, under a name of its own, then renamed over the entry.)
        final class Swapped: @unchecked Sendable { var done = false }
        let renamedOver = Swapped()
        HostDir.afterFinalReadForTesting = { name in
            guard name == HostFiles.exit.lastPathComponent, let newer = try? JSONSerialization.data(withJSONObject: newerRecord) else { return }
            let beside = HostFiles.directory.appendingPathComponent("newer-\(UUID().uuidString)").path
            let fd = open(beside, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let written = newer.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == newer.count
            close(fd)
            renamedOver.done = written && rename(beside, HostFiles.exit.path) == 0
            if !renamedOver.done { unlink(beside) }
        }
        HostContext.setForTesting(HostContractLab.hostedState(nonce: restartNonce))
        HostExitRecord.clearReexecAtStart()
        HostContext.setForTesting(nil)
        HostDir.afterFinalReadForTesting = nil
        let duringRead = (try? Data(contentsOf: HostFiles.exit)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        log.check("HF15 a newer record renamed over the restart record during its last read stays: the entry is looked at once more right before the removal",
                  renamedOver.done && duringRead?["reason"] as? String == "stop", "renamed=\(renamedOver.done) \(String(describing: duringRead))")

        // The intent, read by the folder's descriptor: absent with no `host`;
        // not known through a `host` that is a link (never the counter of
        // the folder it points to); read in a plain `host`.
        try? fm.removeItem(at: HostFiles.directory)
        let noFolder = HostIntent.read()
        let linkedHost = base + "/linked-host"
        try? fm.createDirectory(atPath: linkedHost, withIntermediateDirectories: true)
        let foreign = HostIntent.Record(desired: HostIntent.stopped, counter: 7, writer: "starter", requestID: "f", at: 1)
        try? JSONEncoder().encode(foreign).write(to: URL(fileURLWithPath: linkedHost + "/intent.json"))
        symlink(linkedHost, HostFiles.directory.path)
        let throughLink = HostIntent.read()
        unlink(HostFiles.directory.path)
        try? HostFiles.ensureDirectory()
        try? JSONEncoder().encode(foreign).write(to: HostFiles.intent)
        let plainFolder = HostIntent.read()
        var absentOK = false, linkNotKnown = false
        if case .absent = noFolder { absentOK = true }
        if case .notKnown = throughLink { linkNotKnown = true }
        log.check("HF11 the intent is read by the folder's descriptor: absent with no `host`, not known through a `host` that is a link (never the linked folder's counter), read in a plain `host`",
                  absentOK && linkNotKnown && plainFolder.value?.counter == 7, "\(noFolder) \(throughLink) \(plainFolder)")

        // A strict umask: a `host` this start makes is 0700 and the record
        // goes into it; the intent's lock it makes is 0600 and is taken
        // again by the next stop.
        try? fm.removeItem(at: HostFiles.directory)
        let maskBefore = umask(0o277)
        let wroteUnderMask = LastPath.recordAtStart(environment: path)
        umask(maskBefore)
        var madeFolder = stat()
        _ = stat(HostFiles.directory.path, &madeFolder)
        try? fm.removeItem(at: HostFiles.directory)
        let fullMask = umask(0o777)
        let wroteUnderFullMask = LastPath.recordAtStart(environment: path)
        umask(fullMask)
        var madeUnderFull = stat()
        _ = stat(HostFiles.directory.path, &madeUnderFull)
        let recordUnderFull = fm.fileExists(atPath: HostFiles.lastPath.path)
        log.check("HF12 a `host` made under a strict umask is 0700 and the record is written into it: under 0277, and under 0777 (where the folder could not even be opened as made)",
                  wroteUnderMask && madeFolder.st_mode & 0o777 == 0o700 && wroteUnderFullMask && madeUnderFull.st_mode & 0o777 == 0o700 && recordUnderFull,
                  "0277: wrote=\(wroteUnderMask) mode=\(String(madeFolder.st_mode & 0o777, radix: 8)); 0777: wrote=\(wroteUnderFullMask) mode=\(String(madeUnderFull.st_mode & 0o777, radix: 8))")
        HostContext.setForTesting(HostContractLab.hostedState(nonce: "nonce-mask"))
        let maskAgain = umask(0o277)
        let firstStop = HostIntent.writeStop(requestID: "m1")
        umask(maskAgain)
        let secondStop = HostIntent.writeStop(requestID: "m2")
        HostContext.setForTesting(nil)
        var lockFile = stat()
        _ = stat(HostFiles.intentLock.path, &lockFile)
        var firstWritten = false, secondWritten = false
        if case .written = firstStop { firstWritten = true }
        if case .written = secondStop { secondWritten = true }
        log.check("HF13 the intent's lock made under a strict umask is 0600, and the next stop takes it again",
                  firstWritten && secondWritten && lockFile.st_mode & 0o777 == 0o600,
                  "\(firstStop) \(secondStop) mode=\(String(lockFile.st_mode & 0o777, radix: 8))")
        try? fm.removeItem(at: HostFiles.directory)
    }

    /// What the supervisor's invocation is, and whether a supervisor runs,
    /// from the process table and without its lock (for `discover` and
    /// `host_status`; the restart clean-up is the released one).
    private static func supervisorScan(_ log: HostCheckLog) {
        func isSupervisor(_ words: [String], runs: Bool = false) -> Bool {
            SupervisorScan.isSupervisorInvocation(words, ownName: "briglia", runsOwnProgram: runs)
        }
        log.check("HU32 the supervisor's invocation: this program, then `daemon`, with `--all` among its options; with the default profile's option before it (both spellings); through either trampoline. Not an assistant (`--profile <name> daemon`), not a plain daemon, not `--all` before the subcommand, not another profile",
                  isSupervisor(["/b/briglia", "daemon", "--all"]) && isSupervisor(["briglia", "daemon", "--extras-only", "--all"])
                  && isSupervisor(["/b/briglia", "--profile", "default", "daemon", "--all"]) && isSupervisor(["/b/briglia", "--profile=default", "daemon", "--all"])
                  && isSupervisor(["/b/briglia", "__setsid-exec", "--", "/b/briglia", "daemon", "--all", "--extras-only"])
                  && isSupervisor(["/b/briglia", "__detach-spawn", "--", "/b/briglia", "daemon", "--all", "--extras-only"])
                  && !isSupervisor(["/b/briglia", "--profile", "work", "daemon"]) && !isSupervisor(["/b/briglia", "daemon"])
                  && !isSupervisor(["/b/briglia", "--all", "daemon"]) && !isSupervisor(["/b/briglia", "__setsid-exec", "/b/briglia", "daemon", "--all"])
                  && !isSupervisor(["/b/briglia", "--profile", "work", "daemon", "--all"]))
        log.check("HU35 another program is never the supervisor, whatever its arguments: a history search across all refs for a path named `daemon`, a program with the same subcommand, and a trampoline of this program that is waiting for another program with those words (its own name stands for itself, never for its target)",
                  !isSupervisor(["/usr/bin/git", "log", "--all", "--", "daemon"]) && !isSupervisor(["/usr/local/bin/other", "daemon", "--all"])
                  && !isSupervisor(["/b/briglia", "__setsid-exec", "--", "/usr/local/bin/other", "daemon", "--all"], runs: true)
                  && !isSupervisor(["git", "daemon", "--all"]) && isSupervisor(["/b/old-name", "daemon", "--all"], runs: true))
        let ownArguments = SupervisorScan.arguments(of: getpid())
        log.check("HU33 the arguments of a process are read without starting anything (this process's own, as it was started), and its program's name",
                  ownArguments == CommandLine.arguments && SupervisorScan.programName(of: getpid()) != nil,
                  "\(String(describing: ownArguments)) vs \(CommandLine.arguments)")

        // Whether a supervisor runs, from the process table.
        let words: [Int32: [String]] = [5: ["/x/briglia", "daemon", "--all", "--extras-only"], 6: ["/x/briglia", "--profile", "work", "daemon"],
                                        7: ["/usr/bin/git", "log", "--all", "--", "daemon"], 9: ["/x/briglia", "--profile=default", "daemon", "--all"],
                                        10: ["/usr/local/bin/other", "daemon", "--all"], 11: ["/x/briglia", "daemon", "--all", "--extras-only"],
                                        12: ["/x/briglia", "daemon", "--all"]]
        // The short names the system keeps (5: started as `briglia`, its
        // file since renamed by an update), and the programs they run now.
        let shortNames: [Int32: String] = [5: "briglia", 6: "briglia", 7: "git", 8: "briglia", 9: "briglia", 10: "other",
                                           11: "briglia", 12: "briglia"]
        let programs: [Int32: String] = [5: ".briglia-upgrade-old-bin", 6: "briglia", 7: "git", 8: "briglia", 9: "briglia", 10: "other",
                                         11: "briglia", 12: "briglia"]
        // Which of them holds this installation's supervisor lock open (11:
        // another installation's supervisor, holding its own; 12: its open
        // files cannot be read).
        let ourLock = HostDir.FileIdentity(device: 7, inode: 4242)
        let holding: [Int32: Bool] = [5: true, 9: true, 11: false]
        var looked: [Int32] = []
        func runs(_ pids: [Int32]?, lock: HostStored<HostDir.FileIdentity> = .value(HostDir.FileIdentity(device: 7, inode: 4242))) -> Bool? {
            SupervisorScan.supervisorRuns(processes: { pids.map { $0.map { ($0, shortNames[$0] ?? "") } } },
                                          arguments: { looked.append($0); return words[$0] }, programName: { programs[$0] },
                                          lock: { lock }, holds: { pid, file in file == ourLock ? holding[pid] : false },
                                          ownName: "briglia", me: 1)
        }
        let renamed = runs([5, 6, 7])
        looked.removeAll()
        let other = runs([7, 10])
        let otherRead = looked
        let withDefault = runs([9]), onlyAssistant = runs([6, 7]), unreadable = runs([6, 8]), noTable = runs(nil)
        log.check("HU37 whether a supervisor runs comes from the process table and the arguments of this program's processes only: yes with one started as the supervisor, also when its program file was renamed by an update or it was started with `--profile=default`; no with only an assistant and other programs (whose arguments are not read); not known when a process of this program cannot be read, or the table cannot be",
                  renamed == true && withDefault == true && onlyAssistant == false && other == false && otherRead.isEmpty
                  && unreadable == nil && noTable == nil,
                  "\(String(describing: renamed)) \(String(describing: withDefault)) \(String(describing: onlyAssistant)) \(String(describing: other)) \(otherRead) \(String(describing: unreadable)) \(String(describing: noTable))")
        let elsewhere = runs([11, 6]), bothInstallations = runs([11, 5]), filesUnknown = runs([12])
        let noLock = runs([5], lock: .absent), lockUnknown = runs([5], lock: .notKnown)
        log.check("HU38 only the supervisor that holds this installation's lock counts: another installation's supervisor (holding its own lock) does not; with this one's too, yes; one whose open files cannot be read makes the answer not known; with no lock file for this installation, no; when the lock cannot be looked at, not known",
                  elsewhere == false && bothInstallations == true && filesUnknown == nil && noLock == false && lockUnknown == nil,
                  "\(String(describing: elsewhere)) \(String(describing: bothInstallations)) \(String(describing: filesUnknown)) \(String(describing: noLock)) \(String(describing: lockUnknown))")
        // Files this process holds open, by their identity, in a folder the
        // check makes for itself: the lock's name opened, a file of another
        // name opened (the same file under another name does not count), and
        // a lock file it does not hold.
        var template = Array((StoragePaths.dataRoot.deletingLastPathComponent().path + "/hu39-XXXXXX").utf8CString)
        let folder: String? = template.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress, let made = mkdtemp(base) else { return nil }
            return String(cString: made)
        }
        var holdsIt: Bool?, holdsOther: Bool?, holdsOtherName: Bool?
        var opened = false
        if let folder {
            let heldPath = folder + "/" + SupervisorScan.lockName
            let otherPath = folder + "/other/" + SupervisorScan.lockName
            let logPath = folder + "/supervisor.log"
            try? FileManager.default.createDirectory(atPath: folder + "/other", withIntermediateDirectories: false)
            FileManager.default.createFile(atPath: heldPath, contents: Data())
            FileManager.default.createFile(atPath: otherPath, contents: Data())
            FileManager.default.createFile(atPath: logPath, contents: Data())
            let heldFD = open(heldPath, O_RDONLY | O_CLOEXEC)
            let logFD = open(logPath, O_RDONLY | O_CLOEXEC)
            opened = heldFD >= 0 && logFD >= 0
            var heldInfo = stat(), otherInfo = stat(), logInfo = stat()
            _ = stat(heldPath, &heldInfo)
            _ = stat(otherPath, &otherInfo)
            _ = stat(logPath, &logInfo)
            holdsIt = SupervisorScan.holds(getpid(), HostDir.FileIdentity(heldInfo))
            holdsOther = SupervisorScan.holds(getpid(), HostDir.FileIdentity(otherInfo))
            holdsOtherName = SupervisorScan.holds(getpid(), HostDir.FileIdentity(logInfo))
            if heldFD >= 0 { close(heldFD) }
            if logFD >= 0 { close(logFD) }
            try? FileManager.default.removeItem(atPath: folder)
        }
        log.check("HU40 a path names the lock only by its last component as given: a removed file's link (\"supervisor.lock (deleted)\") and a live file of that longer name do not, nor the log",
                  SupervisorScan.isLockPath("/x/briglia-shared/supervisor.lock") && !SupervisorScan.isLockPath("/x/briglia-shared/supervisor.lock (deleted)")
                  && !SupervisorScan.isLockPath("/x/briglia-shared/supervisor.log"))
        log.check("HU39 which files a process holds open is read without starting anything: this process holds the lock file it opened, not a lock file it did not open, and a file it holds under another name (as a supervisor holds its log) does not count",
                  opened && holdsIt == true && holdsOther == false && holdsOtherName == false,
                  "\(String(describing: holdsIt)) \(String(describing: holdsOther)) \(String(describing: holdsOtherName))")
    }

    private static func entry(_ log: HostCheckLog) {
        func role(_ words: [String]) -> String {
            guard let r = MemberEntry.classify(words, environment: [:]) else { return "none" }
            return "\(r)"
        }
        let plain = role(["setup-api", "status"])
        log.check("HU28 only `setup-api discover` itself enters with no member lease; `setup-api status discover` and the verb with an extra argument enter as every setup-api command always did",
                  role(["setup-api", "discover"]) == "none" && plain != "none"
                  && role(["setup-api", "status", "discover"]) == plain && role(["setup-api", "discover", "x"]) == plain
                  && role(["setup-api", "apply", "discover"]) == plain,
                  "\(plain) \(role(["setup-api", "status", "discover"])) \(role(["setup-api", "discover", "x"]))")
    }

    /// Texts that named a terminal command: under the app they name none;
    /// without it they are the release's, word for word.
    private static func words(_ log: HostCheckLog) {
        let released: [(String, String)] = [
            (SetupModeText.reply(phoneOn: true, hosted: false),
             "I can't answer yet: no AI provider is set up. On the computer, run `briglia menu` and add one (OpenRouter is the quickest). You can also add one in the Briglia app: Settings → Provider.\n\nNon posso ancora rispondere: nessun fornitore AI è configurato. Sul computer esegui `briglia menu` e aggiungine uno (OpenRouter è il più rapido). Puoi aggiungerlo anche nell'app Briglia: Impostazioni → Fornitore."),
            (SetupModeText.reply(phoneOn: false, hosted: false),
             "I can't answer yet: no AI provider is set up. On the computer, run `briglia menu` and add one (OpenRouter is the quickest).\n\nNon posso ancora rispondere: nessun fornitore AI è configurato. Sul computer esegui `briglia menu` e aggiungine uno (OpenRouter è il più rapido)."),
            (SetupModeText.startupLine(hosted: false),
             "⚠ No AI provider is set up yet: Briglia runs in setup mode. Messages get a short reply saying how to add one (`briglia menu`)."),
            (SetupModeText.statusSetupLine(phoneOn: true, hosted: false),
             "⚠️ No AI provider set up yet — Briglia is in setup mode. Run `briglia menu` on the computer or Settings → Provider in the app"),
            (SetupModeText.turnFailure(hosted: false),
             "No AI provider is set up now. Restart Briglia to set one up (it starts in setup mode: run `briglia menu`).\n\nOra non c'è nessun fornitore AI configurato. Riavvia Briglia per configurarne uno (si avvia in modalità di configurazione: esegui `briglia menu`)."),
            (SetupModeText.wipeSignedOutStillReady(hosted: false),
             "ChatGPT was signed out. To keep using Briglia, sign in again or choose another provider with `briglia menu`.\n\nChatGPT è stato disconnesso. Per continuare a usare Briglia, accedi di nuovo o scegli un altro fornitore con `briglia menu`."),
            (SetupModeText.wipeSelectionCleared(hosted: false),
             "This assistant no longer uses the shared ChatGPT login, so no AI provider is set up now. Restart Briglia to set one up (it starts in setup mode: run `briglia menu`).\n\nQuesto assistente non usa più l'accesso ChatGPT condiviso, quindi ora non c'è nessun fornitore AI configurato. Riavvia Briglia per configurarne uno (si avvia in modalità di configurazione: esegui `briglia menu`)."),
            (SetupModeText.wipeSignedOutAndCleared(hosted: false),
             "ChatGPT was signed out and this assistant no longer uses it, so no AI provider is set up now. Restart Briglia to set one up (it starts in setup mode: run `briglia menu`).\n\nChatGPT è stato disconnesso e questo assistente non lo usa più, quindi ora non c'è nessun fornitore AI configurato. Riavvia Briglia per configurarne uno (si avvia in modalità di configurazione: esegui `briglia menu`)."),
            (TerminalSession.noTelegramLine(hosted: false),
             "⚠ Telegram is not configured — the daemon will listen only on the companion-app socket. Run `briglia setup` to add Telegram."),
        ]
        let differing = released.enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        let plainSecurity = SecurityStatus.summaryLine(components: [], host: nil, now: Date(), hosted: false)
        log.check("HU30 without the app the setup-mode, provider-loss, daemon-start and security texts are the release's, word for word",
                  differing.isEmpty && plainSecurity.contains("OS updates: checking… (ask again in a moment, or run `briglia doctor`)"),
                  "differing: \(differing)")
        let hosted = [
            SetupModeText.reply(phoneOn: true, hosted: true), SetupModeText.reply(phoneOn: false, hosted: true),
            SetupModeText.startupLine(hosted: true), SetupModeText.statusSetupLine(phoneOn: true, hosted: true),
            SetupModeText.statusSetupLine(phoneOn: false, hosted: true), SetupModeText.turnFailure(hosted: true),
            SetupModeText.wipeSignedOutStillReady(hosted: true), SetupModeText.wipeSelectionCleared(hosted: true),
            SetupModeText.wipeSignedOutAndCleared(hosted: true), TerminalSession.noTelegramLine(hosted: true),
            SecurityStatus.summaryLine(components: [], host: nil, now: Date(), hosted: true),
        ]
        let naming = hosted.filter { $0.contains("briglia menu") || $0.contains("briglia setup") || $0.contains("briglia doctor") }
        let pointing = hosted.prefix(9).allSatisfy { $0.contains("Briglia app") && ($0.contains("app Briglia") || !$0.contains("\n\n")) }
        log.check("HU30b under the app none of them names a command typed in a terminal, and the setup and provider texts point to the Briglia app (English and Italian)",
                  naming.isEmpty && pointing, "naming: \(naming)")
        // The page's notices about the AI lanes, read from the page's script.
        let script = QuickSetupPreflight.pageDirectory().flatMap { try? String(contentsOf: $0.appendingPathComponent("menu.js"), encoding: .utf8) } ?? ""
        let underApp = [
            "Fix it or remove it, then add your servers again.", "Correggilo o rimuovilo, poi aggiungi di nuovo i tuoi server.",
            "(set up outside this page).", "(configurato fuori da questa pagina).",
        ]
        let asBefore = [
            "(provider_servers in secrets.json is damaged). Run briglia doctor.", "(provider_servers in secrets.json è danneggiato). Esegui briglia doctor.",
            "(set up with briglia setup).", "(configurato con briglia setup).",
        ]
        let lanes = script.range(of: "function lanesSection()").map { String(script[$0.lowerBound...].prefix(2400)) } ?? ""
        log.check("HU34 the AI lanes' notices under the app (a damaged server list, a provider set up elsewhere) name no terminal command, in English and Italian; without the app they are what they were",
                  !lanes.isEmpty && underApp.allSatisfy { lanes.contains($0) } && asBefore.allSatisfy { lanes.contains($0) }
                  && lanes.contains("a.servers_damaged ? h('div', { class: 'notice bad' }, [hostedApp()")
                  && lanes.contains("a.other ? h('div', { class: 'notice info' }, [hostedApp()"),
                  lanes.isEmpty ? "menu.js not found next to the binary" : "")
    }

    // MARK: The supervisor's lock

    /// A supervisor writes nothing into its lock file and takes it as the
    /// released version does; a status read never looks at it.
    static func supervisorLock(_ log: HostCheckLog) {
        let fm = FileManager.default
        let root = StoragePaths.dataRoot.deletingLastPathComponent().appendingPathComponent("lock-lab-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? PrivateStorage.ensureDirectory(root, mode: 0o700)
        defer { try? fm.removeItem(at: root) }
        let paths = AssistantRegistry.Paths(root: root)
        let lockURL = root.appendingPathComponent("supervisor.lock")
        var settings = Supervisor.Settings()
        settings.registryPaths = paths

        // A lock file that is a link to a user's file.
        let userFile = root.deletingLastPathComponent().appendingPathComponent("users-file-\(UUID().uuidString.prefix(6))").path
        try? Data("keep".utf8).write(to: URL(fileURLWithPath: userFile))
        defer { unlink(userFile) }
        symlink(userFile, lockURL.path)
        var linked: Supervisor.Start = .refused("not run")
        do { linked = Supervisor(settings: settings).acquire() }
        log.check("SV6 a supervisor writes nothing into its lock file, also when that file is a link to another file (that file keeps its contents)",
                  linked == .ok && contents(userFile) == "keep", "\(linked) \(String(describing: contents(userFile)))")
        unlink(lockURL.path)

        // A supervisor that runs: the second one is refused at once with the
        // same words as ever (as in the released version, no wait). Both are
        // in this process, which the look at other processes leaves out.
        settings.otherWindow = { _ in true }
        let running = Supervisor(settings: settings)
        withExtendedLifetime(running) {
            let first = running.acquire()
            let started = ProcessInfo.processInfo.systemUptime
            let second = Supervisor(settings: settings).acquire()
            let took = ProcessInfo.processInfo.systemUptime - started
            log.check("SW3 while a supervisor runs another is refused at once with the same words as before",
                      first == .ok && second == .refused("Another `briglia daemon --all` is already running on this computer.") && took < 0.5,
                      "\(first) \(second) \(took)")
        }

        let live = AssistantRegistry.Paths.live.root
        try? PrivateStorage.ensureDirectory(live, mode: 0o700)
        let liveLock = live.appendingPathComponent("supervisor.lock")
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var stop = false
            var looks = 0
        }

        // `discover` and `host_status` read whether a supervisor runs over
        // and over, while the assistants page looks at the lock as its Start
        // does (an exclusive look, as in the released version).
        let status = Box()
        Thread.detachNewThread {
            while true {
                status.lock.lock(); let stop = status.stop; status.lock.unlock()
                if stop { break }
                _ = HostStoredState.supervisorRunning()
                status.lock.lock(); status.looks += 1; status.lock.unlock()
            }
        }
        var seenLive = 0, pageLooks = 0
        let statusUntil = Date().addingTimeInterval(1.2)
        while Date() < statusUntil {
            if ProfileFileLock.probe(liveLock) != .dead { seenLive += 1 }
            pageLooks += 1
        }
        status.lock.lock(); status.stop = true; let reads = status.looks; status.lock.unlock()
        log.check("SW4 a status read never looks at the supervisor's lock: the assistants page's look at a Start never finds it taken while none runs (\(pageLooks) looks while the status was read \(reads) times)",
                  seenLive == 0 && reads > 5 && pageLooks > 100, "live=\(seenLive) reads=\(reads) looks=\(pageLooks)")
    }

    // MARK: Socket and page (in this process)

    /// A cancel after the teardown sealed; a saved change whose request a
    /// hosted Stop (in another tab) voided; the phones in `host_status`
    /// when the running link is not there.
    @MainActor
    static func socket(_ log: HostCheckLog, manager: ConversationManager, instance: String) async {
        HostContractSocket.reset(manager)
        HostContractQuit.seed("running", counter: 6, id: "op")
        let accepted = await HostContractSocket.quit("z1", 9700, instance, condition: "confirmed")
        _ = await HostContractLab.waitUntilAsync(5) { HostQuit.shared.deliveriesOpenForTesting == 0 && HostQuit.shared.carryingForTesting == 0 }
        await HostQuit.shared.seal()
        let late = await Task.detached {
            HostContractLab.request(["type": "quit_cancel", "attempt": "z1", "seq": 9700], reply: "quit_cancel_result", timeout: 1.5)
        }.value
        log.check("QA22 after the teardown sealed, a cancel of the accepted attempt gets no answer on a connection that is still open (one sent now could not be owed: the exit may overtake it), and nothing is registered",
                  accepted?["decision"] as? String == "accepted" && late == nil && HostQuit.shared.deliveriesOpenForTesting == 0,
                  "\(String(describing: accepted)) late=\(String(describing: late))")
        manager.settingsWriterStorage?.gate.reopenAdmission()
        HostContractSocket.reset(manager)

        // A change forwarded on the socket that would set the pairing
        // receipt; one that removes it.
        let epoch = (try? ReplacementEpoch.read()) ?? 0
        func forwarded(_ change: PreparedChange) async -> [String: Any]? {
            let object = (try? change.encoded()).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
            nonisolated(unsafe) let payload = object
            return await Task.detached {
                HostContractLab.request(["type": "settings_commit", "change": payload], reply: "settings_result", timeout: 10)
            }.value
        }
        var setting = PreparedChange(origin: "lab", label: "lab", epoch: epoch)
        setting.writes[KeychainHelper.telegramPairOperationKey] = "op-lab"
        let set = await forwarded(setting)
        let afterSet = KeychainHelper.load(key: KeychainHelper.telegramPairOperationKey)
        try? KeychainHelper.save(key: KeychainHelper.telegramPairOperationKey, value: "op-old")
        var removing = PreparedChange(origin: "lab", label: "lab", epoch: epoch)
        removing.deletes = [KeychainHelper.telegramPairOperationKey]
        let removed = await forwarded(removing)
        let afterRemove = KeychainHelper.load(key: KeychainHelper.telegramPairOperationKey)
        try? KeychainHelper.delete(key: KeychainHelper.telegramPairOperationKey)
        log.check("QA25 a settings change forwarded on the socket that would set the Telegram pairing receipt is refused where every commit is decided (`not_allowed`, through the save's ordinary answer) and writes nothing; one that removes the receipt is admitted",
                  set?["state"] as? String == "refused" && set?["code"] as? String == "not_allowed" && afterSet == nil
                  && removed?["state"] as? String == "applied" && afterRemove == nil,
                  "\(String(describing: set)) \(String(describing: afterSet)) \(String(describing: removed)) \(String(describing: afterRemove))")
        HostContractSocket.reset(manager)

        // An edit of the settings file (the agent's file tools) that adds
        // the receipt; one that removes it.
        func storeText() -> String {
            let store = (try? KeychainHelper.strictSnapshot()) ?? [:]
            return String(decoding: (try? JSONSerialization.data(withJSONObject: store, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
        }
        let before = storeText()
        var withReceipt = (try? KeychainHelper.strictSnapshot()) ?? [:]
        withReceipt[KeychainHelper.telegramPairOperationKey] = "op-edit"
        let edited = String(decoding: (try? JSONSerialization.data(withJSONObject: withReceipt, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        let addOutcome = await SettingsAgentEdit.commit(originalText: before, updatedText: edited)
        let afterEdit = KeychainHelper.load(key: KeychainHelper.telegramPairOperationKey)
        try? KeychainHelper.save(key: KeychainHelper.telegramPairOperationKey, value: "op-old")
        let withOld = storeText()
        var withoutReceipt = (try? KeychainHelper.strictSnapshot()) ?? [:]
        withoutReceipt.removeValue(forKey: KeychainHelper.telegramPairOperationKey)
        let removedText = String(decoding: (try? JSONSerialization.data(withJSONObject: withoutReceipt, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        let removeOutcome = await SettingsAgentEdit.commit(originalText: withOld, updatedText: removedText)
        let afterRemoval = KeychainHelper.load(key: KeychainHelper.telegramPairOperationKey)
        try? KeychainHelper.delete(key: KeychainHelper.telegramPairOperationKey)
        var addRefused = false, removeApplied = false
        if case .refused = addOutcome { addRefused = true }
        if case .applied = removeOutcome { removeApplied = true }
        log.check("QA26 an edit of the settings file that adds the pairing receipt is refused and writes nothing; one that removes it is applied",
                  addRefused && afterEdit == nil && removeApplied && afterRemoval == nil,
                  "\(addOutcome) \(String(describing: afterEdit)) \(removeOutcome) \(String(describing: afterRemoval))")

        await savedThenStopped(log)

        // No running link (a phone key the link could not use, here), the
        // phone switch on: the stored state answers, read strictly. (The
        // link an earlier check started for a pairing code is ended first.)
        await manager.stopPhoneLink()
        let saved = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey)
        let savedSwitch = KeychainHelper.load(key: KeychainHelper.phoneAppEnabledKey)
        try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "true")
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: "not-a-key")
        let switchOn = PhoneExperiment.isEnabled()
        let reply = await HostContractSocket.ask(["type": "host_status"], reply: "host_status_result")
        if let saved { try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: saved) } else { try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey) }
        let channels = reply?["channels"] as? [String: Any] ?? [:]
        let after = await HostContractSocket.ask(["type": "host_status"], reply: "host_status_result")
        if let savedSwitch { try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: savedSwitch) }
        else { try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey) }
        let afterChannels = after?["channels"] as? [String: Any] ?? [:]
        log.check("DN1h `host_status` with the phone switch on and no running phone link reads the stored phones strictly: a phone key that cannot be used is not known (never zero); with no key, zero",
                  switchOn && manager.phoneLink == nil && channels["phones_paired"] as? String == HostStoredState.notKnown && afterChannels["phones_paired"] as? Int == 0,
                  "switch=\(switchOn) link=\(manager.phoneLink != nil) \(channels) \(afterChannels)")
    }

    /// Two tabs of one page: a name is being saved in one when Stop is
    /// pressed in the other.
    @MainActor
    private static func savedThenStopped(_ log: HostCheckLog) async {
        final class Gate: @unchecked Sendable { var go: CheckedContinuation<Void, Never>? }
        func run(hosted: Bool) async -> [String: Any]? {
            var env = MenuEnvironment()
            var live = MenuLive(mode: hosted ? "app" : "terminal", stop: {})
            if hosted { live.hostedStop = { MenuLive.HostedStop.stopping } }
            env.live = live
            let gate = Gate()
            // The save is on disk; its answer is on its way back.
            env.apply = { _, _ in
                await withCheckedContinuation { gate.go = $0 }
                return ["ok": true, "applied": ["identity"]]
            }
            let page = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
            let name = Task { @MainActor in await page.handle(["action": "name", "name": "Lab"]) }
            _ = await HostContractLab.waitUntilAsync(3) { gate.go != nil }
            _ = await page.handle(["action": "finish", "what": "stop"])
            gate.go?.resume()
            return await name.value
        }
        let hosted = await run(hosted: true)
        let plain = await run(hosted: false)
        log.check("QA24 under a host, a change saved in one tab while Stop is pressed in another keeps its answer (ok, not \"no answer\"); without the app that request gets no answer, as ever",
                  hosted?["ok"] as? Bool == true && plain == nil, "\(String(describing: hosted)) \(String(describing: plain))")
    }

    // MARK: Stored state

    /// A ChatGPT sign-in whose use depends on whether several assistants
    /// are set up, while that cannot be looked up.
    static func registryNotKnown(_ log: HostCheckLog) {
        guard getuid() != 0 else { return }
        func outcome(_ stored: HostStored<ProviderProfiles.Profile>) -> String {
            switch stored {
            case .value: return "configured"
            case .absent: return "absent"
            case .notKnown: return "not_known"
            }
        }
        let store = SubscriptionAuthStore(directory: StoragePaths.configRoot)
        try? PrivateStorage.ensureDirectory(StoragePaths.configRoot)
        let before = FileManager.default.contents(atPath: store.file.path)
        var state = SubscriptionAuthState(generation: UUID().uuidString)
        state.credential = SubscriptionCredential(access: "lab-access", refresh: "lab-refresh",
                                                  expires: Date().addingTimeInterval(3600), account: "lab-account")
        do { try store.write(state) } catch { return log.check("DN1g the lab writes a sign-in", false, "\(error)") }
        defer {
            if let before { try? before.write(to: store.file) } else { unlink(store.file.path) }
        }
        // Signed in, a model, and the generation of another sign-in.
        let settings = [ProviderProfiles.activeProfileKey: "chatgpt", ProviderProfiles.subscriptionModelKey: "gpt-lab",
                        ProviderProfiles.subscriptionGenerationKey: UUID().uuidString]
        let fm = FileManager.default
        let shared = AssistantRegistry.Paths.live.root
        try? PrivateStorage.ensureDirectory(shared, mode: 0o700)
        // (The group's seeded registry is put aside for the first look and
        // back afterwards.)
        let registry = AssistantRegistry.Paths.live.registry
        let aside = shared.appendingPathComponent("registry-aside-\(UUID().uuidString.prefix(6))")
        let hadRegistry = fm.fileExists(atPath: registry.path)
        if hadRegistry { try? fm.moveItem(at: registry, to: aside) }
        let single = outcome(HostStoredState.provider(settings))
        try? Data("{}".utf8).write(to: registry)
        let several = outcome(HostStoredState.provider(settings))
        chmod(shared.path, 0o000)
        let unknown = outcome(HostStoredState.provider(settings))
        let presence = HostStoredState.registryPresent()
        chmod(shared.path, 0o700)
        unlink(registry.path)
        if hadRegistry { try? fm.moveItem(at: aside, to: registry) }
        var presenceNotKnown = false
        if case .notKnown = presence { presenceNotKnown = true }
        log.check("DN1g a ChatGPT sign-in whose use depends on whether several assistants are set up: absent with one, configured with several, and not known while that cannot be looked up (the same reply reports the registry as not known)",
                  single == "absent" && several == "configured" && unknown == "not_known" && presenceNotKnown,
                  "\(single) \(several) \(unknown) \(presence)")
    }

    // MARK: Keep-awake values

    static func keepAwakeValues(_ log: HostCheckLog) async {
        func applied(_ json: String) async -> [String: Any] {
            let request = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
            return await SetupAPICore.apply(request)
        }
        func code(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["code"] as? String }
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
        let zero = await applied("{\"keep_awake\":{\"enabled\":0}}")
        let one = await applied("{\"keep_awake\":{\"enabled\":1}}")
        let untouched = KeychainHelper.load(key: KeychainHelper.keepAwakeEnabledKey) == nil
        let off = await applied("{\"keep_awake\":{\"enabled\":false}}")
        let savedOff = KeychainHelper.load(key: KeychainHelper.keepAwakeEnabledKey) == "false"
        let back = await applied("{\"keep_awake\":{\"enabled\":\"default\"}}")
        let cleared = KeychainHelper.load(key: KeychainHelper.keepAwakeEnabledKey) == nil
        log.check("KA12 keep_awake.enabled takes a JSON true or false (or \"default\") only: the numbers 0 and 1 are refused and change nothing",
                  code(zero) == "invalid_value" && code(one) == "invalid_value" && untouched
                  && off["ok"] as? Bool == true && savedOff && back["ok"] as? Bool == true && cleared,
                  "\(zero) \(one) \(off) \(back)")
    }
}
