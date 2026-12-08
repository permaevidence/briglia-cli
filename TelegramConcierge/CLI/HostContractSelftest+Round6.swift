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
        sweepRules(log)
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
        try? fm.removeItem(at: HostFiles.directory)
    }

    /// Which trees the restart clean-up leaves alone, from what each process
    /// was started with; which process groups it signals; whether a
    /// supervisor runs, without its lock.
    private static func sweepRules(_ log: HostCheckLog) {
        let trees: [(child: Int32, descendants: [Int32], groups: [Int32])] = [
            (10, [11, 12], []), (20, [21], []), (30, [], []), (40, [41], []), (50, [], []), (60, [61, 62], []), (70, [71], []),
        ]
        let arguments: [Int32: [String]] = [
            // The trampoline stayed above the supervisor; its assistant below.
            10: ["/x/briglia", "__setsid-exec", "--", "/x/briglia", "daemon", "--all", "--extras-only"],
            11: ["/x/briglia", "daemon", "--all", "--extras-only"],
            12: ["/x/briglia", "--profile", "work", "daemon"],
            20: ["/usr/local/bin/node", "server.js"], 21: ["/bin/sh", "-c", "sleep 100"],
            40: ["/x/briglia", "--profile", "work", "daemon"], 41: ["/bin/zsh"],
            // A supervisor started by itself, deep in a leftover's tree.
            60: ["/bin/sh", "-c", "briglia daemon --all"], 61: ["/x/briglia", "daemon", "--all"], 62: ["/x/briglia", "--profile", "home", "daemon"],
            // A history search across all refs for a path named `daemon`.
            70: ["/usr/bin/git", "log", "--all", "--", "daemon"], 71: ["/usr/bin/less"],
            // 30 and 50: their arguments cannot be read.
        ]
        let names: [Int32: String] = [10: "briglia", 11: "briglia", 12: "briglia", 30: "briglia", 40: "briglia", 50: "node",
                                      61: "briglia", 62: "briglia", 70: "git"]
        let spared = LeftoverChildSweep.sparedChildren(trees, arguments: { arguments[$0] }, programName: { names[$0] }, ownName: "briglia")
        log.check("HU31 the restart clean-up leaves alone every tree in which this program was started as the supervisor (below the trampoline, or deeper), and a tree with a program of this program's name whose arguments cannot be read; an assistant's tree, a server, a history search over all refs of a path named `daemon` and an unreadable program of another name are cleaned up",
                  spared == [10, 30, 60], "\(spared.sorted())")
        let own: (String) -> Bool = { URL(fileURLWithPath: $0).lastPathComponent == "briglia" }
        func isSupervisor(_ words: [String]) -> Bool { LeftoverChildSweep.isSupervisorInvocation(words, isOwnProgram: own) }
        log.check("HU32 the supervisor's invocation: this program, then `daemon`, with `--all` among its options; through either trampoline too. Not an assistant (`--profile <name> daemon`), not a plain daemon, not `--all` before the subcommand",
                  isSupervisor(["/b/briglia", "daemon", "--all"]) && isSupervisor(["briglia", "daemon", "--extras-only", "--all"])
                  && isSupervisor(["/b/briglia", "__setsid-exec", "--", "/b/briglia", "daemon", "--all", "--extras-only"])
                  && isSupervisor(["/b/briglia", "__detach-spawn", "--", "/b/briglia", "daemon", "--all", "--extras-only"])
                  && !isSupervisor(["/b/briglia", "--profile", "work", "daemon"]) && !isSupervisor(["/b/briglia", "daemon"])
                  && !isSupervisor(["/b/briglia", "--all", "daemon"]) && !isSupervisor(["/b/briglia", "__setsid-exec", "/b/briglia", "daemon", "--all"]))
        log.check("HU35 another program is never the supervisor, whatever its arguments: a history search across all refs for a path named `daemon`, a program with the same subcommand, a trampoline around another program",
                  !isSupervisor(["/usr/bin/git", "log", "--all", "--", "daemon"]) && !isSupervisor(["/usr/local/bin/other", "daemon", "--all"])
                  && !isSupervisor(["/b/briglia", "__setsid-exec", "--", "/usr/local/bin/other", "daemon", "--all"])
                  && !isSupervisor(["git", "daemon", "--all"]))
        let ownArguments = LeftoverChildSweep.arguments(of: getpid())
        log.check("HU33 the arguments of a process are read without starting anything (this process's own, as it was started), and its program's name",
                  ownArguments == CommandLine.arguments && LeftoverChildSweep.programName(of: getpid()) != nil,
                  "\(String(describing: ownArguments)) vs \(CommandLine.arguments)")

        // Process groups: one shared by a spared tree and an ended tree is
        // not signalled; the ended tree's own group is.
        typealias E = LeftoverChildSweep.Entry
        let table = [E(pid: 10, ppid: 1, pgid: 100, zombie: false), E(pid: 11, ppid: 10, pgid: 500, zombie: false),
                     E(pid: 20, ppid: 1, pgid: 200, zombie: false), E(pid: 21, ppid: 20, pgid: 500, zombie: false),
                     E(pid: 22, ppid: 20, pgid: 600, zombie: false)]
        let ended: [(child: Int32, descendants: [Int32], groups: [Int32])] = [(20, [21, 22], [200, 500, 600])]
        let groups = LeftoverChildSweep.groupsToSignal(ended, spared: [10], table: table)
        let nothingSpared = LeftoverChildSweep.groupsToSignal(ended, spared: [], table: table)
        log.check("HU36 a process group in which a process of a spared tree is (two inherited branches sharing one) is not signalled; the ended tree's other groups are, and with nothing spared every group is, as before",
                  groups == [200, 600] && nothingSpared == [200, 500, 600], "\(groups.sorted()) \(nothingSpared.sorted())")

        // Whether a supervisor runs, from the process table.
        let words: [Int32: [String]] = [5: ["/x/briglia", "daemon", "--all", "--extras-only"], 6: ["/x/briglia", "--profile", "work", "daemon"],
                                        7: ["/usr/bin/git", "log", "--all", "--", "daemon"]]
        let programs: [Int32: String] = [5: "briglia", 6: "briglia", 7: "git", 8: "briglia"]
        let running = LeftoverChildSweep.supervisorRuns(processes: { [5, 6, 7] }, arguments: { words[$0] }, programName: { programs[$0] }, ownName: "briglia", me: 1)
        let none = LeftoverChildSweep.supervisorRuns(processes: { [6, 7] }, arguments: { words[$0] }, programName: { programs[$0] }, ownName: "briglia", me: 1)
        let unreadable = LeftoverChildSweep.supervisorRuns(processes: { [6, 8] }, arguments: { words[$0] }, programName: { programs[$0] }, ownName: "briglia", me: 1)
        let noTable = LeftoverChildSweep.supervisorRuns(processes: { nil }, arguments: { words[$0] }, programName: { programs[$0] }, ownName: "briglia", me: 1)
        log.check("HU37 whether a supervisor runs comes from the process table: yes with one started as the supervisor; no with only an assistant and another program; not known when a process of this program cannot be read, or the table cannot be",
                  running == true && none == false && unreadable == nil && noTable == nil,
                  "\(String(describing: running)) \(String(describing: none)) \(String(describing: unreadable)) \(String(describing: noTable))")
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

    /// A supervisor writes nothing into its lock file; the restart clean-up
    /// never takes that lock; a supervisor that starts while someone looks
    /// at its lock waits for the look.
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

        // A brief look at the lock (as the assistants page, discover or
        // `host_status` take one) while a supervisor starts.
        if case .acquired(let look) = ProfileFileLock.take(lockURL, shared: true) {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { look.release() }
            let started = Date()
            let outcome = Supervisor(settings: settings).acquire()
            let took = Date().timeIntervalSince(started)
            log.check("SW2 a supervisor that starts while someone briefly looks at its lock waits for the look and starts (no false \"already running\")",
                      outcome == .ok && took >= 0.25 && took < Supervisor.lockWaitSeconds, "\(outcome) \(took)")
        } else {
            log.check("SW2 the lab looks at the lock", false)
        }
        // A supervisor that runs: the second one is refused with the same
        // words as ever, after the wait.
        let running = Supervisor(settings: settings)
        withExtendedLifetime(running) {
            let first = running.acquire()
            let started = Date()
            let second = Supervisor(settings: settings).acquire()
            let took = Date().timeIntervalSince(started)
            log.check("SW3 while a supervisor runs another is refused with the same words as before (after the short wait)",
                      first == .ok && second == .refused("Another `briglia daemon --all` is already running on this computer.")
                      && took >= Supervisor.lockWaitSeconds - 0.2 && took < Supervisor.lockWaitSeconds + 1.5, "\(first) \(second) \(took)")
        }

        // The restart clean-up's decision, over and over, while a supervisor
        // tries to take its lock with no wait at all.
        let live = AssistantRegistry.Paths.live.root
        try? PrivateStorage.ensureDirectory(live, mode: 0o700)
        let liveLock = live.appendingPathComponent("supervisor.lock")
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var stop = false
            var looks = 0
        }
        let box = Box()
        let me = getpid()
        Thread.detachNewThread {
            while true {
                box.lock.lock(); let stop = box.stop; box.lock.unlock()
                if stop { break }
                _ = LeftoverChildSweep.sparedChildren([(child: me, descendants: [], groups: [])])
                box.lock.lock(); box.looks += 1; box.lock.unlock()
            }
        }
        var busy = 0, tries = 0
        let until = Date().addingTimeInterval(1.2)
        while Date() < until {
            switch ProfileFileLock.take(liveLock, waitSeconds: 0) {
            case .acquired(let l): l.release()
            case .busy: busy += 1
            case .failed: busy += 1000
            }
            tries += 1
        }
        box.lock.lock(); box.stop = true; let looks = box.looks; box.lock.unlock()
        log.check("SW1 the restart clean-up's decision never takes the supervisor's lock: a supervisor taking it with no wait gets it every time (\(tries) tries while the decision ran \(looks) times)",
                  busy == 0 && looks > 20 && tries > 100, "busy=\(busy) looks=\(looks) tries=\(tries)")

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
        log.check("QA25 a settings change forwarded on the socket that would set the Telegram pairing receipt is refused (`not_allowed`) and writes nothing; one that removes the receipt is admitted",
                  set?["state"] as? String == "refused" && set?["code"] as? String == "not_allowed" && afterSet == nil
                  && removed?["state"] as? String == "applied" && afterRemove == nil,
                  "\(String(describing: set)) \(String(describing: afterSet)) \(String(describing: removed)) \(String(describing: afterRemove))")
        HostContractSocket.reset(manager)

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
