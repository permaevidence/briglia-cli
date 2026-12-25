import ArgumentParser
import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension ProfilesCommand {
    /// `briglia profiles remove <name>` (MULTI_ASSISTANT_PLAN §5.7): the typed
    /// confirmation and the Mind-export offer come first, outside every lock;
    /// then `AssistantControl.delete` stops the assistant, exports if asked
    /// and removes it ("publish, then look"; any user → refused and
    /// restored). User folders (home, worktrees) are never deleted.
    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "remove", abstract: "Delete an assistant (asks first; offers to save its memory).")

        @Argument(help: "The assistant's profile id.") var name: String
        @Flag(name: .customLong("yes"), help: "Skip the typed confirmation.") var yes = false
        @Flag(name: .customLong("no-export"), help: "Do not offer a memory export first.") var noExport = false
        @Option(name: .customLong("export-to"), help: "Export the assistant's memory to this folder first (no question asked).") var exportTo: String?

        func run() async throws {
            try ProfilesCommand.requireDefault()
            let language = MenuEnvironment.defaultLanguage()
            func say(_ en: String, _ it: String) -> String { language == "it" ? it : en }
            guard name != AssistantProfile.defaultName else {
                print("✖ " + AssistantControl.DeleteRefusal.first.text(language))
                throw ExitCode(2)
            }
            guard let record = (try? AssistantRegistry.read(.live))??.record(name) else {
                print("✖ " + AssistantControl.missing(name, language))
                throw ExitCode(2)
            }
            let display = record.displayName
            if !yes {
                // The same words as the menu page and the Mac app.
                print(say("Delete \(display)?", "Eliminare \(display)?"))
                print(say("Deleting this assistant stops its current task and permanently deletes its private memory, reminders, automations and settings from this computer. You can’t undo this.",
                          "L’eliminazione interrompe il lavoro in corso e cancella definitivamente da questo computer la memoria privata, i promemoria, le automazioni e le impostazioni dell’assistente. Non puoi annullare questa operazione."))
                print(say("What it wrote to your other assistants stays, and so do your files, accounts and the chats on your phones.",
                          "Quello che ha scritto agli altri assistenti resta, e restano anche i tuoi file, gli account e le chat sui tuoi telefoni."))
                print(say("Type its short name (\(name)) to confirm: ", "Scrivi il suo nome breve (\(name)) per confermare: "), terminator: "")
                fflush(stdout)
                guard (readLine() ?? "").trimmingCharacters(in: .whitespaces) == name else {
                    print(say("Cancelled. Nothing was deleted.", "Annullato. Non è stato eliminato nulla."))
                    return
                }
            }
            var exportDir = exportTo
            if exportDir == nil, !noExport, !yes {
                print(say("Save a copy of its memory on your Desktop first? If it has exchanged messages with your other assistants, a new assistant can’t load the copy. [Y/n] ",
                          "Salvare prima una copia della sua memoria sulla Scrivania? Se ha scambiato messaggi con gli altri assistenti, un nuovo assistente non può caricarla. [S/n] "),
                      terminator: "")
                fflush(stdout)
                let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                if ["", "y", "yes", "s", "si", "sì"].contains(answer) {
                    exportDir = ConversationManager.mindExportDestinationDirectory().path
                }
            }
            do {
                let kept = try AssistantControl.delete(name, generation: record.generation) {
                    guard let exportDir else { return }
                    let path: String
                    do {
                        path = try ProfileLifecycle.exportMind(profile: name, directory: URL(fileURLWithPath: exportDir),
                                                               generation: record.generation)
                    } catch {
                        throw AssistantControl.ControlError(say("the copy of its memory failed: \(error); --no-export deletes without it",
                                                                "la copia della memoria non è riuscita: \(error); --no-export elimina senza copia"))
                    }
                    print("✔ " + say("Memory saved: \(path)", "Memoria salvata: \(path)"))
                }
                print("✔ " + say("Assistant deleted.", "Assistente eliminato."))
                for path in kept { print("  " + say("Its files stay in: \(path)", "I suoi file restano in: \(path)")) }
            } catch let refusal as AssistantControl.DeleteRefusal {
                print("✖ " + AssistantControl.inTerminal(refusal.text(language), name))
                throw ExitCode(1)
            } catch {
                print("✖ \(error)")
                throw ExitCode(1)
            }
        }
    }

    /// `briglia profiles start <name>`: what Turn on in the menu does.
    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "start", abstract: "Turn an assistant on.")

        @Argument(help: "The assistant's profile id.") var name: String

        func run() throws {
            try ProfilesCommand.requireDefault()
            try IdentityMigration.gateMutatingEntry()
            let language = MenuEnvironment.defaultLanguage()
            let record = (try? AssistantRegistry.read(.live))??.record(name)
            let running = record.map(AssistantControl.isRunning) ?? false, shown = record?.displayName ?? name
            do {
                let said = try AssistantControl.start(name, language: language)
                print("✔ " + (!running ? said : AssistantControl.inTerminal(
                    language == "it" ? "‘\(shown)’ è già acceso." : "‘\(shown)’ is already on.", name)))
            } catch {
                print("✖ " + AssistantControl.inTerminal("\(error)", name))
                throw ExitCode(1)
            }
        }
    }

    /// `briglia profiles rename <name>`: the same change as in the menu,
    /// saved by the assistant itself if it runs.
    struct Rename: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rename", abstract: "Change an assistant's name or character.")

        @Argument(help: "The assistant's profile id (default for the first assistant).") var profile: String
        @Option(name: .customLong("name"), help: "Its new name.") var newName: String?
        @Option(name: .customLong("character"), help: "Its new character: \(AssistantCharacter.allCases.map(\.rawValue).joined(separator: ", ")).")
        var character: String?

        func run() throws {
            try ProfilesCommand.requireDefault()
            try IdentityMigration.gateMutatingEntry()
            let language = MenuEnvironment.defaultLanguage()
            func say(_ en: String, _ it: String) -> String { language == "it" ? it : en }
            guard newName != nil || character != nil else {
                print("✖ " + say("Say what to change: --name, --character, or both.", "Indica che cosa cambiare: --name, --character o entrambi."))
                throw ExitCode(2)
            }
            let chosen = try ProfilesCommand.known(character)
            let record = (try? AssistantRegistry.read(.live))??.record(profile)
            guard record != nil || profile == AssistantProfile.defaultName else {
                print("✖ " + AssistantControl.missing(profile, language))
                throw ExitCode(2)
            }
            let name = newName ?? record?.displayName ?? AssistantName.current()
            guard case .valid(let clean) = AssistantName.validate(name) else {
                print("✖ " + AssistantName.invalidMessage(AssistantName.validate(name)))
                throw ExitCode(2)
            }
            let answer = MenuAssistantsEnvironment().renameOther(profile, clean, chosen)
            guard answer["ok"] as? Bool == true else {
                let failure = answer["error"] as? [String: Any]
                print("✖ " + (failure?["code"] as? String == "agent_busy" ? MenuHost.busyText(language)
                    : failure?["message"] as? String ?? say("It wasn’t saved. Try again.", "Non è stato salvato. Riprova.")))
                throw ExitCode(1)
            }
            print("✔ " + (chosen == nil ? say("Renamed to ‘\(clean)’.", "Rinominato in ‘\(clean)’.")
                : newName == nil ? say("Character saved.", "Personaggio salvato.") : say("Name and character saved.", "Nome e personaggio salvati.")))
        }
    }

    /// `briglia profiles stop <name>`: SIGTERM to the assistant processes of
    /// that profile, each validated against its lease (pid + start time +
    /// executable, lease still held) — never a guess from a pid alone. Like
    /// Turn off in the menu, it keeps another assistant off.
    struct Stop: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "stop", abstract: "Turn an assistant off.")

        @Argument(help: "The assistant's profile id.") var name: String

        func run() throws {
            try ProfilesCommand.requireDefault()
            var wait: TimeInterval = 30
            if adaCLIVersion.hasSuffix("-dev"), let v = Double(ProcessInfo.processInfo.environment["BRIGLIA_TEST_STOP_WAIT"] ?? "") { wait = v }
            do { print("✔ " + (try AssistantControl.stop(name, language: MenuEnvironment.defaultLanguage(), wait: wait))) } catch {
                print("✖ " + AssistantControl.inTerminal("\(error)", name))
                throw ExitCode(1)
            }
        }
    }
}

/// Removal and stop, separated from the command so the selftest drives them
/// against scratch roots.
enum ProfileLifecycle {
    struct LifecycleError: Error, CustomStringConvertible { let description: String; init(_ d: String) { description = d } }

    private static func missing(_ name: String) -> String {
        "There is no assistant ‘\(name)’ on this computer. / Su questo computer non c'è nessun assistente ‘\(name)’."
    }
    private static let listChanged = "The list of assistants changed meanwhile; look at it before you try again. / "
        + "L'elenco degli assistenti è cambiato nel frattempo; guardalo prima di riprovare."
    private static func unsure(_ name: String) -> String {
        "Briglia can't tell for certain which program ‘\(name)’ is, so it stopped nothing; close it in its own window. / "
            + "Briglia non può stabilire con certezza quale programma è ‘\(name)’, quindi non ha fermato nulla; chiudilo nella sua finestra."
    }
    private static func suspended(_ name: String) -> String {
        "‘\(name)’ is suspended and doesn't react, so Briglia couldn't stop it. Let it go on in its own window, or restart the computer. / "
            + "‘\(name)’ è sospeso e non risponde, quindi Briglia non è riuscito a fermarlo. Fallo continuare nella sua finestra, oppure riavvia il computer."
    }

    // MARK: Mind export (offline)

    /// Run `briglia --profile <n> __mind-export --to <dir>` (the profile's own
    /// process writes the archive; it refuses while the assistant runs).
    static func exportMind(profile: String, directory: URL, generation: String? = nil,
                           executable: String = AgentMailService.brigliaPath()) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["--profile", profile, "__mind-export", "--to", directory.path]
        if let generation { p.arguments?.append(contentsOf: ["--generation", generation]) }
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: AssistantProfile.environmentKey)
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let last = text.split(separator: "\n").last.map(String.init) ?? ""
        guard p.terminationStatus == 0, last.hasPrefix("/") else {
            throw LifecycleError(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return last
    }

    // MARK: Remove (§5.7)

    struct Hooks {
        var paths: AssistantRegistry.Paths = .live
        var leaseDirectory: (String, String) -> URL = { MemberLeases.extraDirectory($0, generation: $1) }
        var configRoot: (String) -> URL = { AssistantProfile.extraConfigRoot($0) }
        var dataRoot: (String) -> URL = { AssistantProfile.extraDataRoot($0) }
        var barrierActive: () -> Bool = { UpgradeBarrier.current()?.isActive == true }
        var disableUnit: (String) -> Void = { AgentServiceSupport.disableExtraUnitIfPresent($0) }
        var removePreferences: (String) -> Void = { name in
            if let suite = Prefs.suiteName(profile: name) { Prefs.domains.removePersistentDomain(forName: suite) }
        }
        var homeFolder: (String) -> String? = { AssistantProfile.readMetadata($0)?.homeFolder }
        /// The ChatGPT sharing lock (§25.11, §25.14): held from before the
        /// first membership mutation until removal returns.
        var shareLock: () throws -> ProfileFileLock? = { try ChatGPTShare.takeLock() }
        /// Test seam: runs after `removing` was published, before the probe.
        var afterPublish: () -> Void = {}
    }

    /// Returns the user folders that were kept.
    @discardableResult
    static func remove(name: String, confirmedGeneration: String, hooks: Hooks = Hooks()) throws -> [String] {
        guard AssistantProfile.isUsableExtraName(name) else {
            throw LifecycleError("The first assistant can't be deleted. / Il primo assistente non può essere eliminato.")
        }
        let paths = hooks.paths
        try PrivateStorage.ensureDirectory(paths.txDir, mode: 0o700)
        let op = UUID().uuidString.lowercased()
        guard case .acquired(let remover) = ProfileFileLock.take(paths.txLease(op)) else {
            throw LifecycleError("The deletion couldn't begin; try again in a moment. / Impossibile iniziare l'eliminazione; riprova tra poco.")
        }
        MemberEntry.noteOwnTx(op)
        defer {
            remover.release()
            try? FileManager.default.removeItem(at: paths.txLease(op))
            MemberEntry.forgetOwnTx(op)
        }
        let share = try hooks.shareLock()
        defer { share?.release() }
        let home = hooks.homeFolder(name)
        // 1. Publish `removing` (or adopt a dead remover's operation).
        var prior: AssistantRegistry.Record?
        var shown = name // the name the user knows it by
        try AssistantRegistry.withLock(paths) { doc in
            guard var d = doc, let i = d.index(name) else { throw LifecycleError(missing(name)) }
            shown = d.records[i].displayName
            // Only the operation journal can distinguish a reversible stop
            // from an irrevocable, partially completed removal.
            if let witness = d.lifecycle, witness.phase != .applied {
                throw LifecycleError("Another change to the assistants is still finishing. Try again in a moment. / Un'altra modifica agli assistenti è ancora in corso. Riprova tra poco.")
            }
            if hooks.barrierActive() { throw LifecycleError(UpgradeBarrier.updatingMessage) }
            guard d.records[i].generation == confirmedGeneration else {
                throw LifecycleError("‘\(shown)’ was deleted and added again after you confirmed. / ‘\(shown)’ è stato eliminato e aggiunto di nuovo dopo la tua conferma.")
            }
            // Validate before touching any private state. Keep the same
            // assignment for every survivor, including on an old registry.
            var preview = d
            try MachineDirectory.assign(&preview)
            try preview.directory?.advance()
            if d.records[i].state == "removing", let other = d.records[i].removingOp,
               ProfileFileLock.probe(paths.txLease(other)) != .dead {
                throw LifecycleError("There is another removal of ‘\(shown)’ in progress. / È già in corso un'altra eliminazione di ‘\(shown)’.")
            }
            // A provisional add still running owns its record (Codex stage-2
            // F4); one whose `profiles add` died may be removed.
            if d.records[i].state == "adding", let adder = d.records[i].addingOp,
               ProfileFileLock.probe(paths.txLease(adder)) != .dead {
                throw LifecycleError("‘\(shown)’ is still being added; try again in a moment. / ‘\(shown)’ si sta ancora aggiungendo; riprova tra poco.")
            }
            prior = d.records[i]
            d.records[i].state = "removing"
            d.records[i].removingOp = op
            doc = d
        }
        hooks.afterPublish()
        // 2. Then look: every lease of this generation, every live writer.
        func restore(_ why: String) throws -> Never {
            try? AssistantRegistry.withLock(paths) { doc in
                guard let prior, var d = doc, let i = d.index(name), d.records[i].removingOp == op else { return }
                // Half deleted stays half deleted: its folders can be gone.
                d.records[i].state = prior.state
                d.records[i].addingOp = prior.addingOp
                d.records[i].removingOp = prior.removingOp
                doc = d
            }
            throw LifecycleError(why)
        }
        let leaseDir = hooks.leaseDirectory(name, confirmedGeneration)
        let users = MemberLeases.users(leaseDir)
        if let user = users.first {
            let pid = user.sidecar.map { " (pid \($0.pid))" } ?? ""
            try restore(user.sidecar?.role == "assistant"
                ? "‘\(shown)’ is still on\(pid); turn it off first. / ‘\(shown)’ è ancora acceso\(pid); prima spegnilo."
                : "‘\(shown)’ is still in use\(pid), for example by its settings page; close it first. / ‘\(shown)’ è ancora in uso\(pid), per esempio dalla sua pagina delle impostazioni; prima chiudila.")
        }
        // It gives back its lease a moment before it ends, and could still
        // write into its folder.
        let ending = Date().addingTimeInterval(5)
        while UnleasedInstances.probe(hooks.dataRoot(name)) == .held, Date() < ending { Thread.sleep(forTimeInterval: 0.05) }
        guard UnleasedInstances.probe(hooks.dataRoot(name)) == .free else {
            try restore("‘\(shown)’ is still in use; try again in a moment. / ‘\(shown)’ è ancora in uso; riprova tra poco.")
        }
        let doc = try AssistantRegistry.read(paths)
        guard let record = doc?.record(name), record.generation == confirmedGeneration,
              record.state == "removing", record.removingOp == op else {
            throw LifecycleError(listChanged)
        }
        for (_, active) in record.activeTx where ProfileFileLock.probe(paths.txLease(active.txId)) != .dead {
            try restore("A settings change of ‘\(shown)’ is still finishing; try again in a moment. / Una modifica alle impostazioni di ‘\(shown)’ è ancora in corso; riprova tra poco.")
        }
        // A main-account migration may have observed the earlier active
        // record. Drain it before deleting this generation's private roots.
        // Release before reacquiring registry.lock below.
        var accountsLock: ProfileFileLock?
        if paths.registry == AssistantRegistry.Paths.live.registry {
            guard ProviderAccounts.distinctFromMain(hooks.configRoot(name)),
                  ProviderAccounts.distinctFromMain(hooks.dataRoot(name)) else {
                try restore("This assistant shares a folder with the first assistant, so nothing was deleted. / Questo assistente ha una cartella in comune con il primo, quindi non è stato eliminato nulla.")
            }
            guard case .acquired(let held) = ProfileFileLock.take(
                MachinePaths.defaultConfigRoot().appendingPathComponent("secrets.lock"), waitSeconds: 10, shared: true
            ) else { try restore("The saved accounts are being updated; try again in a moment. / Gli account salvati si stanno aggiornando; riprova tra poco.") }
            accountsLock = held
        }
        // 4. Disable autostart, take its private folders out of the way.
        hooks.disableUnit(name)
        hooks.removePreferences(name)
        let folders = [hooks.configRoot(name), hooks.dataRoot(name)]
        for root in folders {
            do { try AssistantFolders.moveAside(root) } catch {
                throw LifecycleError("Its folder couldn't be deleted (\(error)). / La sua cartella non si è potuta eliminare (\(error)).")
            }
        }
        accountsLock?.release()
        // 5. Drop the record if this is still our operation, then the lease
        //    directory (a late, rejected starter's held lease keeps it).
        try AssistantRegistry.withLock(paths) { doc in
            guard var d = doc, let i = d.index(name), d.records[i].removingOp == op,
                  d.records[i].generation == confirmedGeneration, d.records[i].state == "removing" else {
                throw LifecycleError(listChanged)
            }
            try MachineDirectory.assign(&d)
            d.records.remove(at: i)
            try d.directory?.advance()
            doc = d
        }
        // Only a committed removal retires mail. A concurrent send either
        // sees the new registry or finishes under the lock before this sweep.
        // A crash or busy lock is retried on the next room access.
        do { try AssistantRoom.reconcile(registry: paths) }
        catch { print("⚠ Assistant removed. Room delivery notices are pending until the next successful room access.") }
        MemberLeases.sweep(leaseDir)
        // Stage 3: its board entry, file claims and notices (§11).
        AssistantBoard.removeFiles(profile: name, paths: MultiAssistant.Paths(shared: paths.root))
        // rmdir, never a recursive removal: a directory that still holds a
        // late starter's lease (or another generation) is kept.
        rmdir(leaseDir.path)
        rmdir(leaseDir.deletingLastPathComponent().path)
        // Last, what was in the folders. A file that can't be removed is
        // tried again at the next start.
        AssistantFolders.removeLeftovers(in: folders.map { $0.deletingLastPathComponent() })
        return [home].compactMap { $0 }
    }

    // MARK: After a crash

    /// Terminal, the menu and the chat commands keep no record of a change.
    /// If their process ended in the middle, an addition is taken back and a
    /// deletion is finished. Only when that process, and every process of
    /// the assistant, is known to be gone. False: look again later.
    static func finishInterrupted(hooks: Hooks = Hooks()) throws -> Bool {
        guard let doc = try AssistantRegistry.read(hooks.paths) else { return true }
        let open = doc.records.filter { $0.state != "active" }
        guard !open.isEmpty else { return true }
        // This one has its own record, and is settled from there.
        if let change = doc.lifecycle, change.phase != .applied { return false }
        var settled = true
        for row in open {
            guard let op = row.state == "adding" ? row.addingOp : row.removingOp,
                  ProfileFileLock.probe(hooks.paths.txLease(op)) == .dead,
                  (try? AssistantLifecycle.users(in: hooks.leaseDirectory(row.name, row.generation)))?.isEmpty == true,
                  UnleasedInstances.probe(hooks.dataRoot(row.name)) == .free,
                  (try? remove(name: row.name, confirmedGeneration: row.generation, hooks: hooks)) != nil
            else { settled = false; continue }
        }
        return settled
    }

    // MARK: Stop

    enum StopResult: Equatable { case notRunning, stopped([Int32]), failed(String) }

    static func stop(name: String, wait: TimeInterval = 30, signalNumber: Int32 = SIGTERM,
                     leaseDirectory: URL? = nil, confirm: ((MemberLeases.Entry) -> Bool)? = nil) -> StopResult {
        let dir: URL
        let record = (try? AssistantRegistry.read(.live))??.record(name)
        if let leaseDirectory { dir = leaseDirectory } else if name == AssistantProfile.defaultName {
            dir = MemberLeases.defaultDirectory()
        } else {
            guard let record else { return .failed(missing(name)) }
            dir = MemberLeases.extraDirectory(name, generation: record.generation)
        }
        let shown = record?.displayName ?? name
        let assistants = MemberLeases.users(dir, assistantsOnly: true)
        guard !assistants.isEmpty else { return .notRunning }
        var signalled: [Int32] = []
        for entry in assistants {
            guard let side = entry.sidecar, entry.probe == .live else {
                return .failed(unsure(shown))
            }
            guard confirm?(entry) != false, validated(side) else {
                return .failed(unsure(shown))
            }
            // No signal either: it would end much later, when it goes on.
            if isSuspended(entry) { return .failed(suspended(shown)) }
            if kill(side.pid, signalNumber) == 0 { signalled.append(side.pid) }
        }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if MemberLeases.users(dir, assistantsOnly: true).isEmpty { return .stopped(signalled) }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return .failed("‘\(shown)’ did not stop within \(Int(wait)) seconds; it may be finishing a reply. / ‘\(shown)’ non si è fermato entro \(Int(wait)) secondi; forse sta finendo una risposta.")
    }

    /// Exactly this process runs, but was suspended.
    static func isSuspended(_ user: MemberLeases.Entry) -> Bool {
        user.sidecar.map { validated($0) && ProcessIdentity.suspended($0.pid) } == true
    }

    static func suspendedAssistant(_ paths: AssistantRegistry.Paths) -> String? {
        guard paths.registry == AssistantRegistry.Paths.live.registry, let doc = try? AssistantRegistry.read(paths) else { return nil }
        return doc.records.first { row in
            guard let folder = MemberLeases.directory(profile: row.name, generation: row.generation) else { return false }
            return MemberLeases.users(folder, assistantsOnly: true).contains(where: isSuspended)
        }?.displayName
    }

    /// The recorded pid is the lease holder: same start time and executable.
    static func validated(_ side: MemberLease.Sidecar) -> Bool {
        guard side.pid > 1, let start = ProcessIdentity.startTime(side.pid), start == side.processStartTime else { return false }
        guard let exe = ProcessIdentity.executable(side.pid) else { return false }
        return URL(fileURLWithPath: exe).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: side.executable).resolvingSymlinksInPath().path
    }
}

/// Hidden: export the SELECTED profile's Mind while it is not running
/// (used by `profiles remove`). Prints the archive path as the last line.
struct MindExportOfflineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__mind-export",
        abstract: "Internal: export this assistant's memory while it is stopped.",
        shouldDisplay: false
    )

    @Option(name: .customLong("to")) var to: String
    @Flag(name: .customLong("lite")) var lite = false
    @Option(name: .customLong("generation")) var generation: String?

    func run() async throws {
        if let generation, generation != MemberEntry.generation {
            print("✖ This assistant changed since confirmation. No memory was exported.")
            throw ExitCode(1)
        }
        // A probe alone leaves a window for a restarting assistant to
        // replace the conversation or archive during the copy.
        try PrivateStorage.ensureDirectory(StoragePaths.dataRoot)
        // A look at the lease, or the assistant's own end, takes an instant.
        let lease: InstanceLease
        switch await InstanceLease.acquire(label: "mind-export", waitSeconds: 2, plainFileOnly: true) {
        case .success(let held): lease = held
        case .failure(let why):
            throw ProfileLifecycle.LifecycleError("\(why)" + (why.contended ? " Then try again." : ""))
        }
        defer { lease.release() }
        try MindRoomReplacement.recover()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let profileTag = AssistantProfile.isDefault ? "" : "-\(AssistantProfile.selectedName)"
        let destination = URL(fileURLWithPath: to, isDirectory: true)
            .appendingPathComponent("briglia-mind\(profileTag)\(lite ? "-lite" : "")-\(formatter.string(from: Date())).\(MindExportService.fileExtension)")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await MindExportService.shared.exportMind(to: destination, scope: lite ? .lite : .full)
        print(destination.path)
    }
}
