import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// Stage S7 (lifecycle, plan §11.5), second session: the places in the
// source that replace a process (XL12, group `manager-life`), and a wipe
// whose process is really killed at its commit point (KX1, the two
// processes of `--only manager-kill`).

extension PhoneManagerLab {
    // MARK: XL12

    /// One exec-family call, or one call of a function that leads to one,
    /// found in a product source file: the file (below `TelegramConcierge`)
    /// and the name.
    private struct ExecSite: Hashable {
        let file: String
        let name: String
    }

    /// The code of a line: what stands before a `//`. (A `//` inside a
    /// string cuts the line short there; a call after it on the same line
    /// would not be seen. No product line is written that way.)
    private static func code(_ line: String) -> Substring {
        guard let range = line.range(of: "//") else { return Substring(line) }
        return line[..<range.lowerBound]
    }

    /// The names of `names` that are called on this line (`name(`), not
    /// declared on it and not part of a longer identifier.
    private static func calls(_ line: Substring, _ names: [String]) -> [String] {
        var found: [String] = []
        for name in names {
            var rest = line[...]
            while let range = rest.range(of: name) {
                let before = range.lowerBound > line.startIndex ? line[line.index(before: range.lowerBound)] : " "
                let after = rest[range.upperBound...].drop { $0 == " " }.first
                let declared = line[..<range.lowerBound].hasSuffix("func ")
                if !(before.isLetter || before.isNumber || before == "_"), after == "(", !declared { found.append(name) }
                rest = rest[range.upperBound...]
            }
        }
        return found
    }

    /// Every place in the product's sources that replaces a process image
    /// or spawns one with the exec family, and every caller of the two
    /// functions that replace an assistant's process. (XL11 reads one
    /// folder for one spelling: it shows that the five known callers carry
    /// the hook, not that there is no sixth.)
    func execSites() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var sources: [(file: String, lines: [String])] = []
        if let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in walker where url.pathExtension == "swift" && !url.lastPathComponent.contains("Selftest") {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                sources.append((String(url.path.dropFirst(root.path.count + 1)), text.components(separatedBy: "\n")))
            }
        }
        guard sources.count > 100 else {
            print("· XL12 not run: the source tree is not at \(root.path)")
            return
        }
        // The exec family, longest names first so that a name is not also
        // counted as its own prefix (`calls` wants `(` right after it).
        let family = ["posix_spawnp", "posix_spawn", "fexecve", "execvpe", "execvP", "execvp", "execve", "execv", "execlp", "execle", "execl"]
        let leading = ["restartNow", "reexecIfOlder", "parkAtStartupIfNeeded", "promoteToAssistant"]
        var found: [ExecSite: Int] = [:]
        var unhooked: [String] = []
        for source in sources {
            for (index, line) in source.lines.enumerated() {
                let code = Self.code(line)
                for name in Self.calls(code, family) + Self.calls(code, leading) {
                    found[ExecSite(file: source.file, name: name), default: 0] += 1
                    guard name == "restartNow" else { continue }
                    let previous = index > 0 ? source.lines[index - 1] : ""
                    if !previous.contains("await settlePhoneLinkBeforeExec()") && !previous.contains("await self.settlePhoneLinkBeforeExec()") {
                        unhooked.append("\(source.file):\(index + 1)")
                    }
                }
            }
        }
        // What each is, declared: a place that is not here, or is here and
        // not in the source, fails the check and has to be looked at.
        let declared: [ExecSite: Int] = [
            // Replaces an assistant that runs: `restartNow`. Its callers
            // are the five exits, each with the phone link's hook.
            ExecSite(file: "CLI/UpgradeService.swift", name: "execv"): 1,
            ExecSite(file: "Services/ConversationManager+ControlCommands.swift", name: "restartNow"): 3,
            ExecSite(file: "Services/ConversationManager+UpgradeBarrier.swift", name: "restartNow"): 1,
            ExecSite(file: "Services/ConversationManager+UpgradeExecution.swift", name: "restartNow"): 1,
            ExecSite(file: "Services/UpgradeRecovery.swift", name: "reexecIfOlder"): 1,
            // Replaces a process that is starting, before it has made a
            // manager (and so before a phone link can exist):
            // `reexecIfOlder`, called at the process's entry and from the
            // wait at a barrier, which the entry and the promotion of a
            // menu or a quick setup to the chat reach. Both promote before
            // they make their session.
            ExecSite(file: "CLI/UpgradeBarrier.swift", name: "execv"): 1,
            ExecSite(file: "CLI/MemberEntry.swift", name: "reexecIfOlder"): 3,
            ExecSite(file: "CLI/MemberEntry.swift", name: "parkAtStartupIfNeeded"): 2,
            ExecSite(file: "CLI/Menu/MenuCommand.swift", name: "promoteToAssistant"): 1,
            ExecSite(file: "CLI/QuickSetup/QuickSetupTerminal.swift", name: "promoteToAssistant"): 2,
            // The runner of the other assistants follows an update in place.
            // It is no assistant: no manager and no phone link in it, and
            // its workers are processes of their own that go on.
            ExecSite(file: "CLI/Supervisor.swift", name: "reexecIfOlder"): 1,
            // Commands that are a child or run once and become another
            // program (`__setsid-exec` and its fallback spawn, `__gate-exec`,
            // the AgentMail CLI, Briglia's Python): never an assistant.
            ExecSite(file: "CLI/AdaMain.swift", name: "execv"): 2,
            ExecSite(file: "CLI/AdaMain.swift", name: "execve"): 1,
            ExecSite(file: "CLI/AdaMain.swift", name: "posix_spawn"): 1,
            ExecSite(file: "CLI/RuntimeCommands.swift", name: "execv"): 1,
            // Children that are spawned; the process itself goes on.
            ExecSite(file: "CLI/MigrationEngine.swift", name: "posix_spawn"): 1,
            ExecSite(file: "Services/SetupJobRunner.swift", name: "posix_spawn"): 1,
            // The independent start of the supervisor (`__detach-spawn`): a
            // child in a session of its own, never POSIX_SPAWN_SETEXEC; the
            // short-lived caller goes on and exits. No assistant is replaced.
            ExecSite(file: "CLI/DetachSpawn.swift", name: "posix_spawn"): 1,
            // Private toolchain (traced for M6a): spawned children in a new
            // process group, never POSIX_SPAWN_SETEXEC, the caller goes on —
            // the macOS apps' and installers' group child, LibreOffice and
            // its `__pack-gate` trampoline, an installer worker.
            ExecSite(file: "Services/ToolPacks/MacApps/GroupProcess.swift", name: "posix_spawn"): 1,
            ExecSite(file: "Services/ToolPacks/Office/OfficeProcess.swift", name: "posix_spawn"): 2,
            ExecSite(file: "Services/ToolPacks/PackWorkers.swift", name: "posix_spawn"): 1,
            // Private toolchain: processes that run once and become another
            // program, never an assistant. `PackRun.main` (the activated
            // venv, the legacy bridge, the system fallback, the pack member)
            // is reached only from `__pack-run`, dispatched first in main
            // before any profile or assistant start-up, and from the
            // `__python-exec` command of the launcher scripts; `PackGate.main`
            // only from `__pack-gate`, the trampoline an installer spawns.
            ExecSite(file: "Services/ToolPacks/PackRun.swift", name: "execv"): 4,
            ExecSite(file: "Services/ToolPacks/PackWorkers.swift", name: "execv"): 1,
        ]
        let extra = found.filter { declared[$0.key] != $0.value }.map { "\($0.key.file) \($0.key.name) ×\($0.value)" }.sorted()
        let missing = declared.filter { found[$0.key] == nil }.map { "\($0.key.file) \($0.key.name)" }.sorted()
        log.check("XL12 (read from the source, every product file) the places that replace a process image or spawn one with the exec family are exactly the declared ones, each with what it replaces. Only restartNow replaces an assistant that runs: it is called at the five exits and nowhere else, each time with the phone link's hook on the line before. reexecIfOlder replaces a process that is starting, or the runner of the other assistants, which is no assistant: it is called from the entry code and by that runner only, and the promotion that can lead to it is called where the menu and the quick setup call it, before they make their session. Every other exec is a helper command or a child",
                  extra.isEmpty && missing.isEmpty && unhooked.isEmpty,
                  "not as declared \(extra) declared and not found \(missing) restartNow without the hook \(unhooked)")
    }

    // MARK: manager-kill

    /// The first process of `--only manager-kill`: a paired phone, an
    /// exchange in history, a text in the outgoing log that the phone has
    /// not taken; then `/deleteuserdata`, and the process kills itself
    /// (SIGKILL) right after the phone link's commit, before the first
    /// deletion. It makes no check: a process that was killed says nothing.
    func s7Kill() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        guard let (manager, phone, service) = await pairedWithHistory("KX0") else { exit(3) }
        await phone.simulator.stop()
        _ = service.post("KX0 in the outgoing log when the process was killed")
        guard fileText(Self.outboxFile).contains("KX0 in the outgoing log"), generationOnDisk() == 0, savedHistory().count >= 2 else { exit(3) }
        ConversationManager.wipeAfterPhoneCommitForTesting = { @MainActor in
            kill(getpid(), SIGKILL)
            while true { sleep(10) }
        }
        _ = await manager.deleteAllMemory()
        // Only reached when the wipe did not get to its commit point.
        exit(4)
    }

    /// The second process: the assistant that starts over the files the
    /// killed one left.
    func s7AfterKill() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        // What the killed process left, read from the files before
        // anything of this process touches them.
        let generation = generationOnDisk()
        let left = savedHistory()
        let whole = left.contains { $0.content == "KX0 typed on the phone" } && left.contains { $0.content == "KX0 answered" }
        let key = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey)
        let made = ConversationManager(deferStartup: true)
        await made.startAfterRoomRecovery()
        await made._testPrepareScriptedProvider(apiKey: h.apiKey)
        manager = made
        let loaded = made._testMessages.isEmpty && savedHistory().isEmpty
        guard let service = made.phoneLink else {
            log.check("KX1 the phone link of the process that starts after the kill", false, "generation on disk \(generation as Any) history \(left.count)")
            return
        }
        let recovered = await transportEventually { service.snapshot().pause == nil }
        let snapshot = service.snapshot()
        let cleared = !fileText(Self.outboxFile).contains("KX0 in the outgoing log")
        let results = await made.deleteAllMemory()
        log.check("KX1 a process that is really killed (SIGKILL) at the wipe's commit point, right after the phone link's generation was raised and before the first deletion: the files it leaves hold the raised generation and the whole conversation. The assistant that starts afterwards finishes deleting that conversation before loading history, its phone link recovers at the raised generation with the pairing and the key as they were and with nothing of before left in the outgoing log (the phones are told to erase at their next session), and /deleteuserdata, asked again, keeps the conversation empty and raises the generation once more",
                  generation == 1 && whole && key != nil && loaded && recovered && snapshot.wipeGeneration == 1 && snapshot.devices.count == 1 && cleared
                    && !aborted(results) && savedHistory().isEmpty && made._testMessages.isEmpty && generationOnDisk() == 2
                    && KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) == key,
                  "generation left \(generation as Any) whole \(whole) loaded \(loaded) recovered \(recovered) at \(snapshot.wipeGeneration) devices \(snapshot.devices.count) log cleared \(cleared) results \(results) generation now \(generationOnDisk() as Any)")
    }
}
