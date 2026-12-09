import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The landing folder (~/Documents/Briglia) and the other folders macOS
/// guards with a privacy prompt. macOS holds a first touch of such a folder
/// until the user answers its prompt; nothing on the main thread, the
/// startup path or a request path may wait on that. Here a FIFO stands in
/// for the prompt: every touch of a "protected" lab folder waits until the
/// test answers by opening the FIFO for writing. The real folders are never
/// touched: the landing folder, the home folder of /exportmind and the
/// protected folders are all under this group's temporary root.
enum HostContractLanding {
    static func run(_ log: HostCheckLog) async {
        // The group's own fresh root (its HOME; on macOS NSTemporaryDirectory()
        // ignores TMPDIR and would be shared between runs).
        guard let root = ProcessInfo.processInfo.environment["HOME"], root.hasPrefix("/tmp/bhc-") || root.hasPrefix("/private/tmp/bhc-") else {
            return log.check("SETUP-LD the group runs in its own temporary root", false, ProcessInfo.processInfo.environment["HOME"] ?? "no HOME")
        }
        let base = root + "/ld"
        guard (try? FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: false)) != nil else {
            return log.check("SETUP-LD a fresh lab folder", false, base)
        }
        // Before anything reads LandingZone.root in this process.
        setenv(LandingZone.testRootKey, base + "/landing", 1)
        await units(log, base: base)
        await lab(log, base: base)
    }

    // MARK: - In this process

    static func units(_ log: HostCheckLog, base: String) async {
        let access = LandingAccess.shared
        let landing = LandingZone.scratchReposRoot
        let fallback = LandingAccess.fallbackScratchReposRoot
        log.check("LU1 the landing folder here is the lab's, never the real Documents",
                  LandingZone.root.path == base + "/landing/default" && fallback.path == StoragePaths.dataRoot.path + "/scratch/repos",
                  "\(LandingZone.root.path) \(fallback.path)")

        // The private fallback, made (in this group's own data root).
        let prepared = LandingAccess.preparedFallback()
        let states: [(LandingAccess.State, String, URL, URL?)] = [
            (.checking, "not_known", landing, nil), (.available, "available", landing, landing),
            (.waiting, "waiting", fallback, fallback), (.notAllowed, "not_allowed", fallback, fallback),
            (.failed("Permission denied"), "not_known", fallback, fallback),
        ]
        var mapping = true
        for (state, value, scratch, walk) in states {
            access.setForTesting(state)
            mapping = mapping && access.hostValue == value && access.scratchReposRoot == scratch && access.measurableScratchRoot == walk
        }
        log.check("LU2 each state's host_status value, scratch folder named to the agent, and folder the disk check may walk",
                  prepared == fallback && mapping)
        access.setForTesting(.failed("Permission denied"))
        let reason = access.failureReason
        let failedReply = access.hostReply
        access.setForTesting(.waiting)
        log.check("LU3 landing_reason only for another failure, read with the value in one reading",
                  reason == "Permission denied" && failedReply == ("not_known", "Permission denied") && access.failureReason == nil
                  && access.hostReply == ("waiting", nil))

        // A leftover link where the fallback goes (to a folder of real work):
        // never made into the fallback, never named, never walked.
        let work = base + "/work"
        try? FileManager.default.createDirectory(atPath: work + "/checkout", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: work + "/checkout/keep", contents: Data("work".utf8))
        let scratchDir = StoragePaths.dataRoot.appendingPathComponent("scratch").path
        var linkCases: [String] = []
        for (label, linkAt) in [("scratch", scratchDir), ("repos", scratchDir + "/repos")] {
            try? FileManager.default.removeItem(atPath: scratchDir)
            if label == "repos" { try? FileManager.default.createDirectory(atPath: scratchDir, withIntermediateDirectories: true) }
            symlink(work, linkAt)
            access.setForTesting(.waiting, fallbackReady: true)
            if LandingAccess.preparedFallback() != nil || LandingAccess.isPrivateFallback() || access.measurableScratchRoot != nil
                || access.scratchReposRoot != landing || !FileManager.default.fileExists(atPath: work + "/checkout/keep")
                || FileManager.default.fileExists(atPath: work + "/repos") {
                linkCases.append(label)
            }
            unlink(linkAt)
        }
        // A link to a private tree (folders of this user at 0700, as a folder
        // of checkouts may well be): it passes every other test, and is still
        // a link, so it is never the fallback either.
        let priv = base + "/private-work"
        try? FileManager.default.createDirectory(atPath: priv + "/repos", withIntermediateDirectories: true)
        chmod(priv, 0o700)
        chmod(priv + "/repos", 0o700)
        var privInfo = stat(), privReposInfo = stat()
        let privateTree = lstat(priv, &privInfo) == 0 && lstat(priv + "/repos", &privReposInfo) == 0
            && privInfo.st_mode & S_IFMT == S_IFDIR && privReposInfo.st_mode & S_IFMT == S_IFDIR
            && privInfo.st_mode & 0o777 == 0o700 && privReposInfo.st_mode & 0o777 == 0o700
            && privInfo.st_uid == getuid() && privReposInfo.st_uid == getuid()
        if !privateTree { log.check("SETUP-LU12 a private folder (0700) to link to", false, priv) }
        var privateLinkCases: [String] = []
        for (label, linkAt, target) in [("scratch", scratchDir, priv), ("repos", scratchDir + "/repos", priv + "/repos")] {
            try? FileManager.default.removeItem(atPath: scratchDir)
            if label == "repos" {
                try? FileManager.default.createDirectory(atPath: scratchDir, withIntermediateDirectories: true)
                chmod(scratchDir, 0o700)
            }
            symlink(target, linkAt)
            access.setForTesting(.waiting, fallbackReady: true)
            if LandingAccess.preparedFallback() != nil || LandingAccess.isPrivateFallback() || access.measurableScratchRoot != nil
                || access.scratchReposRoot != landing {
                privateLinkCases.append(label)
            }
            unlink(linkAt)
        }
        try? FileManager.default.removeItem(atPath: scratchDir)
        try? FileManager.default.createDirectory(atPath: scratchDir, withIntermediateDirectories: true)
        chmod(scratchDir, 0o755)
        let remade = LandingAccess.preparedFallback()
        var scratchInfo = stat(), reposInfo = stat()
        let modes = lstat(scratchDir, &scratchInfo) == 0 && lstat(fallback.path, &reposInfo) == 0
            && scratchInfo.st_mode & 0o777 == 0o700 && reposInfo.st_mode & 0o777 == 0o700
        var stuck = true
        #if os(macOS)
        // A wide component whose mode cannot be changed (an immutable folder):
        // never reported private.
        chmod(scratchDir, 0o755)
        chflags(scratchDir, UInt32(UF_IMMUTABLE))
        stuck = LandingAccess.preparedFallback() == nil && !LandingAccess.isPrivateFallback()
        chflags(scratchDir, 0)
        stuck = stuck && LandingAccess.preparedFallback() == fallback && LandingAccess.isPrivateFallback()
        #endif
        log.check("LU12 a leftover link at scratch or scratch/repos (to real work, also to a private 0700 folder) is not the fallback: nothing named or walked there, nothing made in it; a real folder is made or tightened to 0700, and one that cannot be tightened is not private",
                  linkCases.isEmpty && privateLinkCases.isEmpty && remade == fallback && modes && stuck,
                  "\(linkCases) private \(privateLinkCases) \(String(describing: remade)) modes \(modes) stuck \(stuck)")

        // `scratch` is left out of the sweep under the data root only.
        let cfg = base + "/sweep-config", dat = base + "/sweep-data"
        for dir in [cfg + "/scratch", dat + "/scratch", dat + "/kept"] { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        for file in [cfg + "/scratch/wide", dat + "/scratch/wide", dat + "/kept/wide"] {
            FileManager.default.createFile(atPath: file, contents: Data("x".utf8))
            chmod(file, 0o644)
        }
        let cfgURL = URL(fileURLWithPath: cfg), datURL = URL(fileURLWithPath: dat)
        let swept = PrivateStorage.sweep(configRoot: cfgURL, dataRoot: datURL, apply: false)
        let named = swept.samples.joined(separator: " ")
        log.check("LU13 under the configuration root `scratch` is swept and classified as before; under the data root it is skipped",
                  named.contains(cfg + "/scratch/wide") && !named.contains(dat + "/scratch/wide") && named.contains(dat + "/kept/wide")
                  && PrivateStorage.classify(cfg + "/scratch/wide", configRoot: cfgURL, dataRoot: datURL) != .outside
                  && PrivateStorage.classify(dat + "/scratch/wide", configRoot: cfgURL, dataRoot: datURL) == .outside, named)
        access.setForTesting(.waiting)
        await stagedExport(log, base: base)

        let cocoa = NSError(domain: NSCocoaErrorDomain, code: 513,
                            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])
        log.check("LU4 EPERM (also wrapped by Foundation) is not_allowed; EACCES and the rest are failures in words",
                  LandingAccess.classify(code: EPERM) == .notAllowed && LandingAccess.classify(cocoa) == .notAllowed
                  && LandingAccess.classify(POSIXError(.EPERM)) == .notAllowed
                  && LandingAccess.classify(code: EACCES) == .failed(String(cString: strerror(EACCES)))
                  && LandingAccess.classify(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))) == .failed(String(cString: strerror(ENOSPC))))

        var lines: [String: [String]] = [:]
        for (name, state) in [("checking", LandingAccess.State.checking), ("available", .available), ("waiting", .waiting),
                              ("not_allowed", .notAllowed), ("failed", .failed("Not a directory"))] {
            access.setForTesting(state)
            lines[name] = access.statusLines()
        }
        log.check("LU5 /status says nothing while the folder is usable, and names the folder in use otherwise",
                  lines["checking"] == [] && lines["available"] == []
                  && lines["waiting"]?.first?.contains("macOS is still asking whether Briglia may use it") == true
                  && lines["waiting"]?.first?.contains(fallback.path) == true
                  && lines["not_allowed"]?.first?.contains("System Settings › Privacy & Security › Files and Folders") == true
                  && lines["failed"]?.first?.contains("can't be used (Not a directory)") == true, "\(lines)")
        log.check("LU6 doctor's line from the owner's reply: only when the folder is not available",
                  LandingAccess.doctorLine(hostStatus: ["landing": "waiting"])?.contains("macOS is still asking") == true
                  && LandingAccess.doctorLine(hostStatus: ["landing": "not_allowed"])?.contains("Files and Folders") == true
                  && LandingAccess.doctorLine(hostStatus: ["landing": "not_known", "landing_reason": "Permission denied"])?.contains("can't be used (Permission denied)") == true
                  && LandingAccess.doctorLine(hostStatus: ["landing": "not_known", "landing_reason": NSNull()]) == nil
                  && LandingAccess.doctorLine(hostStatus: ["landing": "available"]) == nil
                  && LandingAccess.doctorLine(hostStatus: [:]) == nil)

        // The system prompt names the scratch folder in use.
        let service = OpenRouterService()
        let folder = URL(fileURLWithPath: base + "/prompt")
        func prompt(_ state: LandingAccess.State) async -> String {
            access.setForTesting(state)
            return await service.prepareConversation(messages: [Message(role: .user, content: "hi")], imagesDirectory: folder, documentsDirectory: folder,
                tools: AvailableTools.all(includeWebSearch: true), toolResultMessages: nil, calendarContext: nil, emailContext: nil,
                chunkSummaries: nil, totalChunkCount: 0, turnStartDate: Date(timeIntervalSince1970: 1_800_000_000), finalResponseInstruction: nil,
                tailSystemMessage: nil, tailUserMessage: nil, deferredMCPSummaries: nil, persona: nil).systemPrompt
        }
        let checking = await prompt(.checking), available = await prompt(.available)
        let waiting = await prompt(.waiting), refused = await prompt(.notAllowed)
        log.check("LU7 the system prompt names the landing scratch folder while it is usable or not yet checked (the same bytes), the private one otherwise",
                  checking == available && checking.contains("--depth 1 in \(landing.path)/.")
                  && waiting.contains("--depth 1 in \(fallback.path)/.") && !waiting.contains(landing.path)
                  && refused.contains("--depth 1 in \(fallback.path)/."))
        access.setForTesting(.checking)

        // A touch on a thread of its own, waited for within the bound.
        let started = Date()
        let slow = await ProtectedFolders.touch(bound: 0.2, { () -> Int in usleep(800_000); return 7 }, late: { value in
            Box.shared.set(value)
        })
        let waited = Date().timeIntervalSince(started)
        let fast = await ProtectedFolders.touch(bound: 2, { () -> Int in 5 })
        _ = HostContractLab.waitUntil(3) { Box.shared.value == 7 }
        log.check("LU8 a touch not back within the bound is `waiting` at the bound, its late result goes to `late`; a quick one is done",
                  slow == .waiting && waited < 0.7 && fast == .done(5) && Box.shared.value == 7, "\(slow) \(waited) \(fast) \(String(describing: Box.shared.value))")

        // The FIFO stand-in for macOS's prompt, in this process.
        let fifo = base + "/unit.fifo", held = base + "/held", free = base + "/free"
        for dir in [held, free, held + "/scratch"] { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: held + "/file", contents: Data("x".utf8))
        FileManager.default.createFile(atPath: free + "/file", contents: Data("x".utf8))
        FileManager.default.createFile(atPath: held + "/scratch/clone", contents: Data(repeating: 1, count: 1000))
        mkfifo(fifo, 0o600)
        setenv("BRIGLIA_TEST_FOLDER_HOLD", fifo, 1)
        setenv("BRIGLIA_TEST_PROTECTED_ROOTS", held, 1)
        let heldOpen = await ProtectedFolders.openForReading(held + "/file", bound: 0.3)
        let freeOpen = await ProtectedFolders.openForReading(free + "/file", bound: 2)
        if case .opened(let fd) = freeOpen { close(fd) }
        let heldFolder = await ProtectedFolders.checkFolder(held, bound: 0.3)
        let walk1 = await ScratchDiskMonitor.measureAway(root: URL(fileURLWithPath: held + "/scratch"), bound: 0.3)
        let walk2Start = Date()
        let walk2 = await ScratchDiskMonitor.measureAway(root: URL(fileURLWithPath: held + "/scratch"), bound: 0.3)
        let walk2Took = Date().timeIntervalSince(walk2Start)
        log.check("LU9 a held folder is `waiting` (open, folder check, disk walk); a second walk while one is held starts nothing; an unheld folder opens",
                  heldOpen == .waiting && heldFolder == .waiting && walk1 == nil && walk2 == nil && walk2Took < 0.2
                  && { if case .opened = freeOpen { return true }; return false }(), "\(heldOpen) \(freeOpen) \(heldFolder) \(walk2Took)")
        // The answer: a writer that stays.
        let keeper = open(fifo, O_RDWR)
        // The held walk now finishes and waits for the next call; the folder
        // grows after that walk, so a fresh walk would see more.
        let lateStored = HostContractLab.waitUntil(10) { ScratchDiskMonitor.lateWalkWaitingForTesting }
        FileManager.default.createFile(atPath: held + "/scratch/clone2", contents: Data(repeating: 2, count: 500))
        let late = await untilValue(5) {
            await ScratchDiskMonitor.measureAway(root: URL(fileURLWithPath: held + "/scratch"), bound: 1)
        }
        let fresh = await untilValue(5) {
            await ScratchDiskMonitor.measureAway(root: URL(fileURLWithPath: held + "/scratch"), bound: 1)
        }
        let afterOpen = await ProtectedFolders.openForReading(held + "/file", bound: 2)
        if case .opened(let fd) = afterOpen { close(fd) }
        let afterFolder = await ProtectedFolders.checkFolder(held, bound: 2)
        log.check("LU10 once answered, the walk that was held comes back to the next call (then a fresh walk), and the folder opens",
                  lateStored && late?.totalBytes == 1000 && late?.root.path == held + "/scratch" && fresh?.totalBytes == 1500 && afterFolder == .opens
                  && { if case .opened = afterOpen { return true }; return false }(),
                  "\(String(describing: late?.totalBytes)) \(String(describing: fresh?.totalBytes)) \(afterFolder)")
        let sample = ScratchDiskMonitor.Measurement(totalBytes: 20 * 1_073_741_824, entries: [], root: fallback)
        log.check("LU11 the cleanup prompt names the folder that was walked",
                  ScratchDiskMonitor.formatCleanupPrompt(from: sample).contains("The scratch dir at \(fallback.path) is now"))
        close(keeper)
        unsetenv("BRIGLIA_TEST_FOLDER_HOLD")
        unsetenv("BRIGLIA_TEST_PROTECTED_ROOTS")
    }

    static func untilValue<T>(_ seconds: Double, _ body: () async -> T?) async -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let value = await body() { return value }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return await body()
    }

    /// LU14: an export into a folder that passes access entries on (macOS)
    /// makes the file in a private folder of its own, before any byte.
    static func stagedExport(_ log: HostCheckLog, base: String) async {
        let shared = base + "/shared-export"
        try? FileManager.default.createDirectory(atPath: shared, withIntermediateDirectories: true)
        var inherits = true
        #if os(macOS)
        let set = HostContractLab.run(["/bin/chmod", "+a", "group:everyone allow read,search,file_inherit,directory_inherit", shared],
                                      environment: [:], timeout: 20)
        let control = shared + "/control"
        FileManager.default.createFile(atPath: control, contents: Data("c".utf8))
        inherits = set.status == 0 && aclEntries(control) >= 1
        unlink(control)
        #endif
        guard inherits else { return log.check("SETUP-LU14 the lab folder passes an access entry on to new files", false) }
        final class Seen: @unchecked Sendable { var facts: [String] = [] }
        let seen = Seen()
        MindExportService.afterStagingForTesting = { staging, file in
            var info = stat()
            let folderMode = lstat(staging.path, &info) == 0 ? info.st_mode & 0o777 : 0
            seen.facts = [
                staging.deletingLastPathComponent().standardizedFileURL.path == URL(fileURLWithPath: shared).standardizedFileURL.path ? "beside" : "elsewhere",
                file.deletingLastPathComponent().standardizedFileURL.path == staging.standardizedFileURL.path ? "inside" : "outside",
                folderMode == 0o700 ? "folder-0700" : "folder-\(String(folderMode, radix: 8))",
                aclEntries(staging.path) == 0 ? "folder-clean" : "folder-acl",
                mode(file.path) == 0o600 ? "file-0600" : "file-\(String(mode(file.path), radix: 8))",
                aclEntries(file.path) == 0 ? "file-clean" : "file-acl",
            ]
        }
        defer { MindExportService.afterStagingForTesting = nil }
        let destination = URL(fileURLWithPath: shared + "/staged.mind")
        var failure = ""
        do { try await MindExportService.shared.exportMind(to: destination, scope: .lite) } catch { failure = "\(error)" }
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: shared)) ?? []).filter { $0 != "staged.mind" }
        log.check("LU14 the backup file is made in a private folder of its own beside the destination (0700, no access entry), owner-only before any byte; renamed into place, the folder removed",
                  failure.isEmpty && seen.facts == ["beside", "inside", "folder-0700", "folder-clean", "file-0600", "file-clean"]
                  && mode(destination.path) == 0o600 && aclEntries(destination.path) == 0 && left.isEmpty,
                  "\(failure) \(seen.facts) left \(left)")

        // A destination as deep as the release could still write: its
        // temporary file beside the destination was 14 bytes longer than the
        // destination's own path (here PATH_MAX - 2, which fits). No path of
        // the export may be longer; repeating the backup's name inside the
        // private folder would reach PATH_MAX + 2.
        let maxPath = Int(PATH_MAX)
        let name = "briglia-mind-lite-deep.mind"
        let target = maxPath - 16
        var deep = base + "/deep"
        while target - (deep.utf8.count + 1 + name.utf8.count) > 200 { deep += "/" + String(repeating: "d", count: 199) }
        let rest = target - (deep.utf8.count + 1 + name.utf8.count) - 1
        if rest > 0 { deep += "/" + String(repeating: "e", count: rest) }
        try? FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        let deepDestination = URL(fileURLWithPath: deep + "/" + name)
        var deepFailure = ""
        do { try await MindExportService.shared.exportMind(to: deepDestination, scope: .lite) } catch { deepFailure = "\(error)" }
        log.check("LU15 a destination whose path is \(target) bytes (PATH_MAX \(maxPath)) is still written: no path of the export is longer than the release's temporary file",
                  deepDestination.path.utf8.count == target && deepFailure.isEmpty && mode(deepDestination.path) == 0o600
                  && ((try? FileManager.default.contentsOfDirectory(atPath: deep)) ?? []) == [name],
                  "\(deepDestination.path.utf8.count) \(deepFailure)")

        // A private-folder name already taken: never used, its contents kept.
        let taken = shared + "/.briglia-taken"
        try? FileManager.default.createDirectory(atPath: taken, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: taken + "/keep", contents: Data("someone else's".utf8))
        final class Names: @unchecked Sendable { var list = [".briglia-taken", ".briglia-fresh01"] }
        let names = Names()
        MindExportService.stagingNameForTesting = { names.list.isEmpty ? ".briglia-\(UUID().uuidString.prefix(8))" : names.list.removeFirst() }
        defer { MindExportService.stagingNameForTesting = nil }
        let collided = URL(fileURLWithPath: shared + "/collided.mind")
        var collideFailure = ""
        do { try await MindExportService.shared.exportMind(to: collided, scope: .lite) } catch { collideFailure = "\(error)" }
        log.check("LU16 a private-folder name that is already taken is passed over, and what is in it is left alone",
                  collideFailure.isEmpty && FileManager.default.fileExists(atPath: taken + "/keep")
                  && !FileManager.default.fileExists(atPath: shared + "/.briglia-fresh01") && mode(collided.path) == 0o600,
                  "\(collideFailure) keep \(FileManager.default.fileExists(atPath: taken + "/keep"))")
    }

    final class Box: @unchecked Sendable {
        static let shared = Box()
        private let lock = NSLock()
        private var stored: Int?
        var value: Int? { lock.lock(); defer { lock.unlock() }; return stored }
        func set(_ v: Int) { lock.lock(); stored = v; lock.unlock() }
    }

    // MARK: - Real daemons

    static func command(_ line: String, timeout: Double = 15) -> [String]? {
        HostContractLab.request(["type": "command", "line": line], reply: "command_result", timeout: timeout)?["lines"] as? [String]
    }

    static func landing() -> String? { HostContractDaemon.status(3)?["landing"] as? String }

    /// The extended access entries left on a file (macOS ACL); -1 unreadable.
    static func aclEntries(_ path: String) -> Int {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        defer { close(fd) }
        return PrivateStorage.extendedACLEntries(fd: fd)
    }

    /// The permission bits of a file (lstat), or 0.
    static func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    /// `/exportmind lite`, again while maintenance is in flight right after a start.
    static func export() -> String? {
        var reply: String?
        for _ in 0..<5 {
            reply = command("/exportmind lite", timeout: 30)?.joined(separator: "\n")
            if reply?.contains("in flight") != true { break }
            sleep(2)
        }
        return reply
    }

    static func lab(_ log: HostCheckLog, base: String) async {
        let fifo = base + "/hold.fifo", home = base + "/home", landingSeam = base + "/landing"
        for dir in [home + "/Desktop", home + "/Downloads"] { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        let backup = home + "/Downloads/backup.mind"
        FileManager.default.createFile(atPath: backup, contents: Data("not a backup".utf8))
        mkfifo(fifo, 0o600)
        let server = LoopbackHTTP.start { request in
            (200, request.contains("/getUpdates") ? "{\"ok\":true,\"result\":[]}" : "{\"ok\":true,\"result\":true}")
        }
        guard let server else { return log.check("LD0 the lab's loopback server starts", false) }
        defer { server.stop() }
        let stand = "http://127.0.0.1:\(server.port)"
        try? KeychainHelper.saveBatch([
            KeychainHelper.llmProviderKey: "openai_compatible",
            KeychainHelper.openAICompatibleBaseURLKey: stand + "/v1",
            KeychainHelper.openAICompatibleModelKey: "lab-model",
            KeychainHelper.openAICompatibleApiKeyKey: "lab-key-SYNTHETIC",
            KeychainHelper.assistantNameKey: "Nora",
            KeychainHelper.telegramBotTokenKey: HostContractPairing.token, KeychainHelper.telegramChatIdKey: "4242",
        ])
        var environment: [String: String] = [
            "BRIGLIA_TELEGRAM_API_BASE": stand + "/bot",
            LandingZone.testRootKey: landingSeam,
            // As on a Mac: Documents (the landing folder), Desktop and
            // Downloads are guarded; the home folder itself is not.
            "BRIGLIA_TEST_PROTECTED_ROOTS": [landingSeam, home + "/Desktop", home + "/Downloads"].joined(separator: ":"),
            "BRIGLIA_TEST_FOLDER_HOLD": fifo,
            "BRIGLIA_TEST_EXPORT_HOME": home,
            "BRIGLIA_TEST_LANDING_RETRY_MS": "300",
        ]
        let fallback = LandingAccess.fallbackScratchReposRoot.path

        #if os(macOS)
        // Both destinations pass a read entry for everyone on to new files
        // and folders; a control file shows that they do.
        for dir in [home, home + "/Desktop"] {
            let set = HostContractLab.run(["/bin/chmod", "+a", "group:everyone allow read,file_inherit,directory_inherit", dir],
                                          environment: [:], timeout: 20)
            let control = dir + "/control-\(UUID().uuidString.prefix(6))"
            FileManager.default.createFile(atPath: control, contents: Data("c".utf8))
            let inherited = aclEntries(control)
            unlink(control)
            guard set.status == 0, inherited >= 1 else {
                return log.check("SETUP-LD7 the lab folder \(dir) passes an access entry on to new files", false,
                                 "chmod +a \(set.status) \(set.output.prefix(200)); control file entries \(inherited)")
            }
        }
        #endif

        // A plain start, as a LaunchAgent makes it: no host, no terminal.
        let startedAt = Date()
        let plain = HostContractDaemon.start(environment, hosted: nil)
        defer { plain.kill9() }
        guard let first = HostContractDaemon.ready(plain, 40) else {
            return log.check("LD1 a plain daemon (as a LaunchAgent starts it) answers host_status while its landing folder is held", false, plain.text.suffix(800).description)
        }
        let answeredAfter = Date().timeIntervalSince(startedAt)
        // And keeps answering while its polling and disk check run.
        var answers = 0
        for _ in 0..<8 {
            if HostContractDaemon.status(5)?["pid"] as? Int == Int(plain.pid) { answers += 1 }
            usleep(500_000)
        }
        log.check("LD1 a plain daemon (as a LaunchAgent starts it) answers host_status while its landing folder is held, and keeps answering",
                  ["not_known", "waiting"].contains(first["landing"] as? String ?? "") && first["landing_reason"] is NSNull && answers == 8,
                  "after \(String(format: "%.1f", answeredAfter)) s: \(first["landing"] ?? "missing"), then \(answers)/8 answers")
        let wentWaiting = HostContractLab.waitUntil(12) { landing() == "waiting" }
        log.check("LD2 the landing folder reads `waiting` once its check is not back within the bound", wentWaiting, "\(String(describing: landing()))")
        let status = command("/status")?.joined(separator: "\n") ?? ""
        var info = stat()
        let fallbackMode = stat(fallback, &info) == 0 ? info.st_mode & 0o777 : 0
        log.check("LD4 /status says macOS is still asking and names the private scratch folder, which exists owner-only",
                  status.contains("macOS is still asking whether Briglia may use it") && status.contains(fallback) && fallbackMode == 0o700,
                  "\(String(format: "%o", fallbackMode)) \(status.suffix(600))")
        let doctor = HostContractLab.run([HostContractLab.selfPath, "doctor"], environment: HostContractLab.childEnvironment(environment), timeout: 150)
        log.check("LD5 doctor reports it from the running owner's answer as a problem (✖, exit 1), and never touches the folder: it finished while the folder is held",
                  doctor.status == 1 && doctor.output.contains("✖ \(LandingAccess.display(landingSeam + "/default")): macOS is still asking whether Briglia may use it"),
                  "\(doctor.status) \(doctor.output.suffix(700))")
        let importStarted = Date()
        let imported = command("/importmind \(backup)", timeout: 15)?.joined(separator: "\n")
        log.check("LD6 /importmind of a file in a held folder answers within the bound: macOS is asking, nothing changed",
                  imported?.contains("macOS is asking whether Briglia may open \(backup)") == true && Date().timeIntervalSince(importStarted) < 12
                  && HostContractDaemon.status(5)?["pid"] as? Int == Int(plain.pid), "\(String(describing: imported))")
        let exported = export()
        let homeBackups = (try? FileManager.default.contentsOfDirectory(atPath: home))?.filter { $0.hasSuffix(".mind") } ?? []
        log.check("LD7 /exportmind with the Desktop held: the backup goes to the home folder, owner-only (0600, and no access entry the folder passes on), and the reply says why",
                  exported?.contains("Memory backup saved") == true && exported?.contains("\(home)/briglia-mind-lite-") == true
                  && exported?.contains("macOS is still asking whether Briglia may use your Desktop") == true && homeBackups.count == 1
                  && homeBackups.allSatisfy { mode(home + "/" + $0) == 0o600 && aclEntries(home + "/" + $0) == 0 }
                  && !((try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []).contains { $0.contains(".staging-") },
                  "\(String(describing: exported)) \(homeBackups) \(homeBackups.map { String(mode(home + "/" + $0), radix: 8) })")

        // The user answers.
        let keeper = open(fifo, O_RDWR)
        let pickedUp = HostContractLab.waitUntil(12) { landing() == "available" }
        let afterStatus = command("/status")?.joined(separator: "\n") ?? ""
        let made = ["telegram", "email", "downloads", "generated", "scratch/repos"].allSatisfy {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: landingSeam + "/default/" + $0, isDirectory: &isDir) && isDir.boolValue
        }
        log.check("LD8 once answered the folder is picked up without a restart: available, its subfolders made, /status quiet about it",
                  pickedUp && made && !afterStatus.contains("📁"), "\(String(describing: landing())) made \(made)")
        let reimport = command("/importmind \(backup)", timeout: 30)?.joined(separator: "\n") ?? ""
        log.check("LD9 then /importmind reads the file (this one is no backup: refused for its contents, not for macOS)",
                  (reimport.contains("Failed to extract archive") || reimport.contains("is not an Briglia memory backup"))
                  && !reimport.contains("macOS is asking"), reimport)
        let desktopExport = export() ?? ""
        let desktopBackups = (try? FileManager.default.contentsOfDirectory(atPath: home + "/Desktop"))?.filter { $0.hasSuffix(".mind") } ?? []
        log.check("LD10 and /exportmind writes to the Desktop again, owner-only (0600, no inherited access entry), with no note",
                  desktopExport.contains("\(home)/Desktop/briglia-mind-lite-") && !desktopExport.contains("macOS") && desktopBackups.count == 1
                  && desktopBackups.allSatisfy { mode(home + "/Desktop/" + $0) == 0o600 && aclEntries(home + "/Desktop/" + $0) == 0 }
                  && !((try? FileManager.default.contentsOfDirectory(atPath: home + "/Desktop")) ?? []).contains { $0.contains(".staging-") },
                  desktopExport)
        kill(plain.pid, SIGTERM)
        let plainCode = plain.wait(40)
        log.check("LD11 SIGTERM ends it gracefully (exit 0)", plainCode == 0 && plain.text.contains("Shutting down"), "\(String(describing: plainCode))")
        close(keeper)

        // Held again: a start under the Mac app, a /restart and SIGTERM.
        let hosted = HostContractDaemon.start(environment, hosted: "lab-nonce-ld")
        defer { hosted.kill9() }
        guard HostContractDaemon.ready(hosted, 40) != nil else {
            return log.check("LD12 a daemon started by the Mac app answers while its folder is held", false, hosted.text.suffix(800).description)
        }
        log.check("LD12 a daemon started by the Mac app answers while its folder is held, and reads `waiting`",
                  HostContractLab.waitUntil(12) { landing() == "waiting" })
        _ = command("/restart", timeout: 15)
        var second: [String: Any]?
        let restarted = HostContractLab.waitUntil(90) {
            second = HostContractDaemon.status(2)
            return second?["image"] as? Int == 2
        }
        log.check("LD13 /restart while the check is held: the next image comes up, answers, and checks again",
                  restarted && second?["pid"] as? Int == Int(hosted.pid) && HostContractLab.waitUntil(12) { landing() == "waiting" },
                  "\(String(describing: second?["image"])) \(hosted.text.suffix(500))")
        kill(hosted.pid, SIGTERM)
        let hostedCode = hosted.wait(40)
        log.check("LD14 SIGTERM while the check is still held ends it gracefully (exit 0)", hostedCode == 0, "\(String(describing: hostedCode)) \(hosted.text.suffix(400))")

        // What `launchctl bootout` does to a LaunchAgent's Briglia while
        // macOS is still asking: SIGTERM, then (after its exit timeout) SIGKILL.
        let agent = HostContractDaemon.start(environment, hosted: nil)
        defer { agent.kill9() }
        if HostContractDaemon.ready(agent, 40) != nil, HostContractLab.waitUntil(12, { landing() == "waiting" }) {
            kill(agent.pid, SIGTERM)
            let agentCode = agent.wait(15)
            log.check("LD19 a plain daemon whose check is held ends on SIGTERM alone, gracefully (exit 0, well before a LaunchAgent's exit timeout)",
                      agentCode == 0 && agent.text.contains("Shutting down"), "\(String(describing: agentCode)) \(agent.text.suffix(400))")
        } else {
            log.check("LD19 a plain daemon whose check is held answers and reads `waiting`", false, agent.text.suffix(600).description)
        }

        // A folder this user may not enter (EACCES): a failure in words,
        // checked again until it can be used.
        let closed = base + "/landing-closed"
        try? FileManager.default.createDirectory(atPath: closed, withIntermediateDirectories: true)
        chmod(closed, 0)
        // And the fallback cannot be established at first: a leftover link.
        let decoy = base + "/decoy"
        try? FileManager.default.createDirectory(atPath: decoy, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: decoy + "/keep", contents: Data("work".utf8))
        let dataScratch = StoragePaths.dataRoot.appendingPathComponent("scratch").path
        try? FileManager.default.removeItem(atPath: dataScratch)
        symlink(decoy, dataScratch)
        environment[LandingZone.testRootKey] = closed
        environment["BRIGLIA_TEST_PROTECTED_ROOTS"] = home + "/Desktop:" + home + "/Downloads"
        let denied = HostContractDaemon.start(environment, hosted: nil)
        defer { denied.kill9(); chmod(closed, 0o700) }
        if HostContractDaemon.ready(denied, 40) != nil {
            var reply: [String: Any]?
            let failed = HostContractLab.waitUntil(10) {
                reply = HostContractDaemon.status(3)
                return reply?["landing"] as? String == "not_known" && reply?["landing_reason"] is String
            }
            let line = command("/status")?.joined(separator: "\n") ?? ""
            let reason = reply?["landing_reason"] as? String ?? ""
            #if os(macOS)
            let reasonOK = reason == String(cString: strerror(EACCES))
            #else
            // Linux Foundation reports the failed folder creation in its own words, with no POSIX code underneath.
            let reasonOK = !reason.isEmpty
            #endif
            log.check("LD15 a folder that can't be entered: not_known with the reason, and /status says so",
                      failed && reasonOK && line.contains("can't be used (\(reason))"),
                      "\(String(describing: reply?["landing"])) reason \(reason) | " + (line.components(separatedBy: "\n").first { $0.contains("can't be used") } ?? String(line.suffix(300))))
            let noScratch = line.contains("No scratch folder of Briglia's is usable")
            unlink(dataScratch)
            var repaired = ""
            let tookIt = HostContractLab.waitUntil(10) {
                repaired = command("/status")?.joined(separator: "\n") ?? ""
                return repaired.contains("Scratch work goes to \(fallback)")
            }
            log.check("LD20 a fallback that could not be established (a leftover link) is taken once repaired, while the landing state stays; the linked folder is left alone",
                      noScratch && tookIt && landing() == "not_known" && !FileManager.default.fileExists(atPath: decoy + "/repos")
                      && FileManager.default.fileExists(atPath: decoy + "/keep"), "\(line.suffix(300)) / \(repaired.suffix(300))")
            chmod(closed, 0o700)
            log.check("LD16 made usable, it is picked up by the next check without a restart", HostContractLab.waitUntil(10) { landing() == "available" },
                      "\(String(describing: landing()))")
            kill(denied.pid, SIGTERM)
            _ = denied.wait(40)
        } else {
            log.check("LD15 a daemon with an unusable landing folder starts", false, denied.text.suffix(600).description)
        }

        #if os(macOS)
        // EPERM, macOS's own refusal: a folder that takes no new entries.
        let locked = base + "/landing-locked"
        try? FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: true)
        chflags(locked, UInt32(UF_IMMUTABLE))
        environment[LandingZone.testRootKey] = locked
        let refused = HostContractDaemon.start(environment, hosted: nil)
        defer { refused.kill9(); chflags(locked, 0) }
        if HostContractDaemon.ready(refused, 40) != nil {
            let notAllowed = HostContractLab.waitUntil(10) { landing() == "not_allowed" }
            let line = command("/status")?.joined(separator: "\n") ?? ""
            log.check("LD17 EPERM is not_allowed, and /status points to Files and Folders",
                      notAllowed && line.contains("macOS did not allow Briglia to use"), "\(String(describing: landing())) \(line.suffix(300))")
            chflags(locked, 0)
            log.check("LD18 allowed later, it is picked up without a restart", HostContractLab.waitUntil(10) { landing() == "available" },
                      "\(String(describing: landing()))")
            kill(refused.pid, SIGTERM)
            _ = refused.wait(40)
        } else {
            log.check("LD17 a daemon with a refused landing folder starts", false, refused.text.suffix(600).description)
        }
        #endif
    }
}
