import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Creating, starting, stopping and listing assistants from the default
/// assistant (MULTI_ASSISTANT_PLAN §10.2, §28.3, §28.4): shared by
/// `briglia profiles add`, the menu's Assistants page and `/newassistant`.
/// Every write goes through the stage-1/2 machinery: `ProfileProvisioning.add`
/// (provisional record, unleased-instance check, identity lock), the profile's
/// own `__profile-init` child for its secrets, and the §5.6 reservation
/// transaction for its bot. Nothing here reads or writes another profile's
/// secret store directly.
enum AssistantControl {
    struct ControlError: Error, CustomStringConvertible, LocalizedError {
        let description: String
        init(_ d: String) { description = d }
        var errorDescription: String? { description }
    }

    struct CreateRequest {
        enum Inheritance: Equatable { case inherit, disabled }

        private enum AccountSetup: Equatable {
            case bindings(Inheritance)
            case bootstrap
        }

        var profile: String
        var displayName: String
        var homeFolder: URL?
        var botToken: String?
        var botUsername: String?
        private var accountSetup: AccountSetup
        var inheritance: Inheritance {
            switch accountSetup {
            case .bindings(let mode): return mode
            case .bootstrap: return .inherit
            }
        }
        /// Historical projection of whether model choices and accounts are inherited.
        var copyKeys: Bool { inheritance == .inherit }
        fileprivate var bootstrapCopy: Bool { accountSetup == .bootstrap }
        /// Pair the new bot with this chat (the owner's private chat).
        var chatId: String?
        var template: String?
        /// The new assistant says hello at its first start (§28.4).
        var greet: Bool
        var character: AssistantCharacter?
        let lifecycle: AssistantLifecycle.Creation?

        /// A lifecycle picker changes the AI choice within shared bindings.
        /// Only ordinary callers can opt out of inheritance.
        init(profile: String, displayName: String, homeFolder: URL? = nil, botToken: String? = nil,
             botUsername: String? = nil, inheritance: Inheritance = .inherit, chatId: String? = nil,
             template: String? = nil, greet: Bool = false, character: AssistantCharacter? = nil,
             lifecycle: AssistantLifecycle.Creation? = nil) {
            self.profile = profile
            self.displayName = displayName
            self.homeFolder = homeFolder
            self.botToken = botToken
            self.botUsername = botUsername
            accountSetup = .bindings(inheritance)
            self.chatId = chatId
            self.template = template
            self.greet = greet
            self.character = character
            self.lifecycle = lifecycle
        }

        /// Compatibility with explicit copy requests and `profiles add --copy-keys`.
        /// The bootstrap is nonauthoritative and removed on migration.
        init(profile: String, displayName: String, homeFolder: URL? = nil, botToken: String? = nil,
             botUsername: String? = nil, copyKeys: Bool, chatId: String? = nil,
             template: String? = nil, greet: Bool = false, character: AssistantCharacter? = nil) {
            self.init(profile: profile, displayName: displayName, homeFolder: homeFolder, botToken: botToken,
                      botUsername: botUsername, inheritance: .disabled, chatId: chatId, template: template,
                      greet: greet, character: character)
            if copyKeys { accountSetup = .bootstrap }
        }
    }

    /// Test seam: the briglia executable children run (default: this binary).
    nonisolated(unsafe) static var executableOverride: String?
    static var executable: String { executableOverride ?? AgentMailService.brigliaPath() }

    /// Create an extra assistant (§28.6 S4-P1). The record stays provisional
    /// (`adding`, never admitted, never started) through every step — the
    /// profile's own `__profile-init` child, the reservation of its bot
    /// before any use, the optional `validate` of the token (network, inside
    /// the reservation), the secret commit — and is activated last. Any
    /// failure before activation rolls back only this provisional record and
    /// its verified files. `autostart`: what the activated record asks for (the menu
    /// and /newassistant start it explicitly afterwards).
    @discardableResult
    @MainActor
    static func create(_ r: CreateRequest, autostart: Bool = false,
                       registryPaths: AssistantRegistry.Paths = .live,
                       validate: ((String) async throws -> String?)? = nil) async throws -> URL {
        if r.lifecycle != nil && (r.bootstrapCopy || r.inheritance != .inherit) {
            throw AssistantLifecycle.Refusal(.invalid)
        }
        if let token = r.botToken, AssistantRegistry.digest(.bot, token) == nil {
            throw ControlError("That doesn't look like a bot token (format 123456789:AA…, from @BotFather).")
        }
        // A lifecycle request already has its turn.
        guard r.lifecycle == nil else {
            return try await createInTurn(r, autostart: autostart, registryPaths: registryPaths, validate: validate)
        }
        return try await AssistantChanges.turn(until: .now() + 5, busy: EnrollmentWait.runtime) {
            try await createInTurn(r, autostart: autostart, registryPaths: registryPaths, validate: validate)
        }
    }

    @MainActor
    private static func createInTurn(_ r: CreateRequest, autostart: Bool, registryPaths: AssistantRegistry.Paths,
                                     validate: ((String) async throws -> String?)?) async throws -> URL {
        r.lifecycle?.at("joining")
        let transition = try await AssistantChanges.pause { try LiveEnrollment.prepare(registryPaths) }
        defer { transition?.finish() }
        try await AssistantChanges.pause { try transition?.verifyRuntime() }
        return try await provision(r, autostart: autostart, registryPaths: registryPaths,
                                   admission: transition?.admission, transition: transition, validate: validate)
    }

    // Keep child processes and the provisional setup off the manager's actor.
    private static func provision(_ r: CreateRequest, autostart: Bool, registryPaths: AssistantRegistry.Paths,
                                  admission: FirstAddAdmission?, transition: LiveEnrollment?,
                                  validate: ((String) async throws -> String?)?) async throws -> URL {
        let home = r.homeFolder ?? LandingZone.defaultExtraHome(r.profile)
        // LiveEnrollment owns the first transition. An already enrolled
        // primary still needs update and placement exclusion through commit.
        r.lifecycle?.at("installed program")
        let guardLock = r.lifecycle != nil && admission == nil ? try AssistantChanges.wait { try FirstAddAdmission() } : nil
        defer { withExtendedLifetime(guardLock) {} }
        try guardLock?.verifyImage()
        let creation = r.lifecycle?.admitted(by: admission ?? guardLock)
        let pending: ProfileProvisioning.PendingAdd
        do {
            try admission?.verifyImage()
            creation?.at("new entry")
            try creation?.check()
            pending = try ProfileProvisioning.beginAdd(name: r.profile, displayName: r.displayName, homeFolder: home,
                                                       botToken: r.botToken, template: r.template, registryPaths: registryPaths,
                                                       admission: admission, character: r.character, creation: creation)
        } catch let wait as EnrollmentWait {
            throw wait
        } catch {
            if creation != nil { throw error }
            throw ControlError("\(error)")
        }
        do {
            if let hook = afterProvisionalForTesting { try await hook(r.profile) }
            try creation?.check()
            try AssistantChanges.wait { try pending.verify() }
            let main = try KeychainHelper.strictSnapshot()
            let secrets = try initialSettings(r, main: main)
            var payload: [String: Any] = ["secrets": secrets, "account_basis": SettingsDigest.ofStore(main)]
            func initialize(_ values: [String: Any]) throws {
                creation?.at("private folders")
                try creation?.check()
                try pending.initialize(values, executable: creation == nil ? executable : UpgradeService.executableURL.path)
            }
            // A subsequent settings write migrates away a bootstrap. For an
            // explicit copy with a bot, initialize both in one reserved write.
            if !r.bootstrapCopy || r.botToken == nil {
                try initialize(payload)
            }
            if let token = r.botToken {
                let tx = try AssistantRegistry.begin(profile: r.profile, kind: .bot, rawValue: token, paths: registryPaths,
                                                     provisioningOp: pending.op)
                do {
                    var username = r.botUsername
                    if let validate { username = try await validate(token) ?? username }
                    var botSecrets: [String: String] = [KeychainHelper.telegramBotTokenKey: token]
                    if let chat = r.chatId { botSecrets[KeychainHelper.telegramChatIdKey] = chat }
                    if let u = username, !u.isEmpty { botSecrets[KeychainHelper.telegramBotUsernameKey] = u }
                    // Written by the child while the profile is still
                    // provisional (nobody can start it, a rollback removes it);
                    // the commit itself waits for no other process under
                    // registry.lock (Codex stage-4 round-1 note).
                    if r.bootstrapCopy {
                        payload["reserved_bot"] = botSecrets
                        try initialize(payload)
                    } else {
                        try initialize(["secrets": botSecrets])
                    }
                    try tx.commit {}
                    try tx.finish()   // nobody consumed the old (absent) bot
                } catch {
                    tx.abort()
                    throw error
                }
            }
            if let creation {
                creation.at("publication")
                try await AssistantChanges.pause { try transition?.verifyRuntime() }
                try creation.check()
                try pending.activate(autostart: autostart, creation: creation, basis: SettingsDigest.ofStore(main))
            } else if let transition {
                try await AssistantChanges.pause {
                    try transition.verifyRuntime()
                    try pending.activate(autostart: autostart)
                }
            } else {
                try pending.activate(autostart: autostart)
            }
        } catch {
            let cleaned = pending.rollback()
            if creation != nil { throw error }
            if let wait = error as? EnrollmentWait { throw wait }
            let outcome = cleaned ? "nothing was left behind." : "check the assistants list and private folders before retrying."
            throw ControlError("‘\(r.displayName)’ could not be set up (\(ManagedBotAPI.scrub("\(error)", token: r.botToken ?? ""))); \(outcome)")
        }
        return home
    }

    // Always computed again from the provisioning read.
    static func initialSettings(_ r: CreateRequest, main: [String: String]) throws -> [String: String] {
        let selection = r.lifecycle?.selection
        let selected = try selection?.project(main) ?? main
        if selection != nil, try ProviderAccounts.accountsChanged(main, selected) {
            throw AssistantLifecycle.Refusal(.invalid)
        }
        let inherit = r.inheritance == .inherit
        let choices = inherit ? ProfileProvisioning.copyableSecrets(from: selected, bootstrap: r.bootstrapCopy) : [:]
        var secrets = try ProviderAccounts.compact(choices, main: main, inherit: inherit, bootstrap: r.bootstrapCopy)
        // copyableSecrets resolves a shared login independently. A
        // missing or different binding must not silently win that race.
        if let expected = selection?.childDigest, SettingsDigest.of(pairs: secrets) != expected {
            throw AssistantLifecycle.Refusal(.stale)
        }
        secrets[KeychainHelper.assistantNameKey] = r.displayName
        if r.greet { secrets[KeychainHelper.assistantGreetingPendingKey] = "true" }
        return secrets
    }

    /// Test seam: runs while the record is provisional, before any init child.
    nonisolated(unsafe) static var afterProvisionalForTesting: ((String) async throws -> Void)?

    // MARK: - Start / stop

    /// An existing supervisor picks up Start. Linux keeps enabled units
    /// under systemd and uses it for a new background service when there
    /// is no runner. macOS starts a detached extras-only runner as needed,
    /// except where the Mac app looks after Briglia: its runner starts it.
    /// Returns what the user reads.
    static func start(_ profile: String, language: String = "en", registryPaths: AssistantRegistry.Paths = .live) throws -> String {
        func say(_ en: String, _ it: String) -> String { language == "it" ? it : en }
        guard profile != AssistantProfile.defaultName else {
            throw ControlError(say("The first assistant is started with `briglia menu` → Start, or `briglia`.",
                                   "Il primo assistente si avvia con `briglia menu` → Avvia, oppure con `briglia`."))
        }
        try setAutostart(profile, true, language: language, registryPaths: registryPaths)
        let starting = Self.starting(language)
        // A newly enabled first extra may precede the starter's first
        // reconciliation. Leave the runner slot free even during that gap.
        if HostContext.managesExtras { return starting }
        #if os(Linux)
        if let starter = startOverride { return try starter(profile) }
        let ownService = ExtrasBoot.serviceOwns(profile)
        if supervisorRunning(registryPaths), !ownService { return starting }
        // Without user services (a container, or a login that has none) the
        // runner starts it, unless a service of its own will.
        if !ownService, !AgentServiceSupport.systemdUserSessionAvailable() {
            try spawnSupervisor(registryPaths: registryPaths)
            return starting
        }
        guard AgentServiceSupport.installExtraService(profile) else {
            throw ControlError(say("Couldn’t start its background service. For details, type `briglia doctor` in a terminal.",
                                   "Impossibile avviare il suo servizio in background. Per i dettagli, scrivi `briglia doctor` in un terminale."))
        }
        return ([starting] + [AgentServiceSupport.lingerNote(language)].compactMap { $0 }).joined(separator: " ")
        #else
        if let starter = startOverride { return try starter(profile) }
        if supervisorRunning(registryPaths) { return starting }
        switch ExtrasBoot.app() {
        case .off: return startsWithApp(language)
        case .on: break
        case .none: try spawnSupervisor(registryPaths: registryPaths)
        }
        return starting
        #endif
    }

    static func starting(_ language: String) -> String { language == "it" ? "Avvio in corso…" : "Starting…" }

    /// Briglia is off in the Mac app, which starts every assistant itself.
    static func startsWithApp(_ language: String) -> String {
        language == "it" ? "Si avvierà quando accenderai Briglia nell’app per Mac."
            : "It will start when you turn Briglia on in the Mac app."
    }

    /// Stop an extra: autostart off (it stays off), Linux disables its unit,
    /// then the lease-validated SIGTERM of `profiles stop`. Returns what
    /// the user reads.
    static func stop(_ profile: String, language: String = "en", registryPaths: AssistantRegistry.Paths = .live,
                     wait: TimeInterval = 30) throws -> String {
        func say(_ en: String, _ it: String) -> String { language == "it" ? it : en }
        guard profile != AssistantProfile.defaultName else {
            throw ControlError(say("The first assistant is stopped from its own menu (Stop) or its window.",
                                   "Il primo assistente si ferma dal suo menu (Ferma) o dalla sua finestra."))
        }
        try setAutostart(profile, false, language: language, registryPaths: registryPaths)
        if let stopper = stopOverride { return try stopper(profile) }
        #if os(Linux)
        AgentServiceSupport.disableExtraUnitIfPresent(profile)
        #endif
        switch ProfileLifecycle.stop(name: profile, wait: wait) {
        case .notRunning, .stopped:
            return say("Turned off. It stays off until you turn it on.", "Spento. Resta spento finché non lo riaccendi.")
        case .failed(let why): throw ControlError(MenuEnvironment.oneLanguage(why, language))
        }
    }

    /// The other assistants that go on after the first one ends. On Linux
    /// its service takes a runner it started along (`service`); one with a
    /// service of its own stays.
    static func stayingOn(service: Bool) -> [String] {
        guard AssistantProfile.isDefault, !HostContext.isHosted, let doc = try? AssistantRegistry.read(.live) else { return [] }
        return doc.records.filter {
            $0.name != AssistantProfile.defaultName && (!service || ExtrasBoot.serviceOwns($0.name)) && isRunning($0)
        }.map(\.displayName)
    }

    static func stayingOnNote(_ names: [String], _ language: String) -> String? {
        guard let last = names.last else { return nil }
        let it = language == "it"
        guard names.count > 1 else {
            return it ? "\(last) è ancora acceso. Spegnilo in `briglia menu`." : "\(last) is still on. Turn it off in `briglia menu`."
        }
        let list = names.dropLast().joined(separator: ", ") + (it ? " e " : " and ") + last
        return it ? "\(list) sono ancora accesi. Spegnili in `briglia menu`." : "\(list) are still on. Turn them off in `briglia menu`."
    }

    // MARK: - Delete

    enum DeleteRefusal: Error, Equatable, CustomStringConvertible {
        case first, changed, notStopped(String), notDeleted(String), unfinished(String)

        /// What the user reads: what happened first, then the cause.
        func text(_ language: String) -> String {
            let it = language == "it"
            func cause(_ why: String) -> String { " " + MenuEnvironment.oneLanguage(why, language) }
            switch self {
            case .first:
                return it ? "Il primo assistente non può essere eliminato." : "The first assistant can’t be deleted."
            case .changed:
                return it ? "L’elenco degli assistenti è cambiato. Non è stato eliminato nulla."
                    : "The assistant list changed. Nothing was deleted."
            case .notStopped(let why):
                return (it ? "Impossibile fermare l’assistente. Non è stato eliminato nulla."
                    : "Couldn’t stop the assistant. Nothing was deleted.") + cause(why)
            case .notDeleted(let why):
                return (it ? "Non è stato eliminato nulla." : "Nothing was deleted.") + cause(why)
            case .unfinished(let why):
                return (it ? "L’eliminazione non è completa. Ripetila per finire."
                    : "The assistant wasn’t completely deleted. Delete it again to finish.") + cause(why)
            }
        }

        var description: String { text("en") }
    }

    /// Delete an extra, for Terminal and the menu page: stop it, then the
    /// existing removal (§5.7). `whileStopped` is the memory export that
    /// `profiles remove` offers. If anything fails before the removal took
    /// hold nothing is deleted, and an assistant that starts by itself is
    /// started again. Returns the user's own folders, which stay.
    static func delete(_ profile: String, generation: String, whileStopped: () throws -> Void = {}) throws -> [String] {
        guard AssistantProfile.isUsableExtraName(profile) else { throw DeleteRefusal.first }
        guard let doc = try AssistantRegistry.read(.live), let record = doc.record(profile), record.generation == generation else {
            throw DeleteRefusal.changed
        }
        // Only its two private folders are removed. Files that the user of
        // this or another assistant keeps inside one of them would go too.
        let extras = doc.records.map(\.name).filter { $0 != AssistantProfile.defaultName }
        if let home = AssistantFolders.of(profile).compactMap({ AssistantFolders.homeInside($0, of: extras) }).first {
            throw DeleteRefusal.notDeleted("The folder \(home) is inside its private folder. Move it somewhere else first. / La cartella \(home) si trova nella sua cartella privata. Prima spostala altrove.")
        }
        func startAgain() { if record.state == "active", record.autostart { _ = try? start(profile) } }
        // An addition or deletion interrupted by a crash has nothing to stop;
        // the removal still refuses while any process uses the assistant.
        if record.state == "active" {
            do { _ = try stop(profile) } catch {
                startAgain()
                throw DeleteRefusal.notStopped("\(error)")
            }
        }
        do {
            try whileStopped()
            return try ProfileLifecycle.remove(name: profile, confirmedGeneration: generation)
        } catch {
            guard let left = try? AssistantRegistry.read(.live)?.record(profile), left.state != "removing" else {
                throw DeleteRefusal.unfinished("\(error)")
            }
            startAgain()
            throw DeleteRefusal.notDeleted("\(error)")
        }
    }

    nonisolated(unsafe) static var startOverride: ((String) throws -> String)?
    nonisolated(unsafe) static var stopOverride: ((String) throws -> String)?

    /// Autostart on/off. Turning it on (Start) also bumps `startRevision`,
    /// which re-arms a stopped or parked supervisor child (§28.6 S4-P5).
    static func setAutostart(_ profile: String, _ on: Bool, language: String = "en", registryPaths: AssistantRegistry.Paths) throws {
        func say(_ en: String, _ it: String) -> String { language == "it" ? it : en }
        try AssistantRegistry.withLock(registryPaths) { doc in
            guard var d = doc, let i = d.index(profile) else { throw ControlError(missing(profile, language)) }
            guard d.records[i].state == "active" else {
                let name = d.records[i].displayName
                throw ControlError(say("‘\(name)’ is being set up or removed; try again in a moment.",
                                       "‘\(name)’ è in fase di configurazione o rimozione: riprova tra un momento."))
            }
            d.records[i].autostart = on
            if on { d.records[i].startRevision = (d.records[i].startRevision ?? 0) + 1 }
            doc = d
        }
    }

    /// Messages use the name the user gave. The commands in Terminal take the
    /// short one, so there it follows where the two differ.
    static func inTerminal(_ message: String, _ profile: String) -> String {
        let record = (try? AssistantRegistry.read(.live))??.record(profile)
        guard let name = record?.displayName, name != profile else { return message }
        return message.replacingOccurrences(of: "‘\(name)’", with: "‘\(name)’ (\(profile))")
    }

    static func missing(_ profile: String, _ language: String) -> String {
        language == "it" ? "Su questo computer non c’è un assistente ‘\(profile)’." : "There is no assistant ‘\(profile)’ on this computer."
    }

    static func supervisorRunning(_ paths: AssistantRegistry.Paths) -> Bool {
        ProfileFileLock.probe(paths.root.appendingPathComponent("supervisor.lock")) != .dead
    }

    static func supervisorLogURL(_ paths: AssistantRegistry.Paths) -> URL { paths.root.appendingPathComponent("supervisor.log") }

    /// Leaves in `supervisor.log` only what the runner says itself, and no
    /// more than the last 256 KB of it. Up to 0.2.86 the runner repeated there
    /// what the assistants printed, with messages and transcriptions, and that
    /// outlived a wipe and a deleted assistant. Those lines begin with
    /// `[Name] `, the runner's own with `[Name] · ` or without a name. The file
    /// stays the same one, because a runner has it open to append to it.
    static func tidySupervisorLog(_ paths: AssistantRegistry.Paths = .live, over limit: Int = 0) {
        let fd = open(supervisorLogURL(paths).path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              Int(info.st_size) > limit,
              // The first assistant and the runner may start at the same moment.
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        let start = max(0, Int(info.st_size) - 8 << 20)
        guard (try? file.seek(toOffset: UInt64(start))) != nil, let old = try? file.readToEnd() else { return }
        // The first line of a part may be the rest of a repeated one.
        let lines = old.split(separator: 0x0a).dropFirst(start == 0 ? 0 : 1)
        var kept: [Data] = [], bytes = 0
        for line in lines.reversed() {
            if line.first == UInt8(ascii: "[") {
                guard let name = line.range(of: Data("] ".utf8)),
                      line[name.upperBound...].starts(with: Data("· ".utf8)) else { continue }
            }
            bytes += line.count + 1
            guard bytes <= 256 << 10 else { break }
            kept.append(line + [0x0a])
        }
        let new = Data(kept.reversed().joined())
        guard start > 0 || new != old, ftruncate(fd, 0) == 0, (try? file.seek(toOffset: 0)) != nil else { return }
        try? file.write(contentsOf: new)
    }

    /// `briglia __setsid-exec -- briglia daemon --all --extras-only`, its own
    /// session, output appended to `briglia-shared/supervisor.log`. Never
    /// runs the default assistant (that one belongs to its window/menu).
    ///
    /// The supervisor's life is its own (host contract): it is started
    /// through `__detach-spawn`, which exits at once, so its parent is the
    /// system's first process and not this assistant (whose clean-up after
    /// an in-place restart ends every direct child with its tree); and it
    /// gets none of the host and instance variables of this process.
    static func spawnSupervisor(registryPaths: AssistantRegistry.Paths, launch: ExtrasRunner.Launch? = nil) throws {
        // The detached command inherits this installation's XDG roots.
        guard registryPaths.root.standardizedFileURL == AssistantRegistry.Paths.live.root.standardizedFileURL
        else { throw ExtrasRunner.Failure.stale }
        let dir = try ExtrasRunner.directory(registryPaths)
        if let launch {
            guard launch.valid, AssistantProfile.isDefault,
                  ExtrasRunner.registry(registryPaths)?.record(AssistantProfile.defaultName)?.generation == launch.mainGeneration
            else { throw ExtrasRunner.Failure.stale }
        }
        let p = Process()
        let binary = launch == nil ? executable : UpgradeService.executableURL.path
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = supervisorArguments(executable: binary)
        var env = HostContext.independentEnvironment()
        env.removeValue(forKey: AssistantProfile.environmentKey)
        env[AssistantProfile.experimentalKey] = "1"
        p.environment = env
        let log = supervisorLogURL(registryPaths)
        p.environment?.removeValue(forKey: ExtrasRunner.workerKey)
        p.environment?.removeValue(forKey: Supervisor.supervisedKey)
        if let launch {
            // The trampoline passes only this private pipe to the final
            // leader. Neither process exposes the capability in its env.
            let pipe = Pipe()
            let bytes = try JSONEncoder().encode(launch)
            guard bytes.count <= 4096 else { throw ExtrasRunner.Failure.unavailable }
            try pipe.fileHandleForWriting.write(contentsOf: bytes)
            try pipe.fileHandleForWriting.close()
            p.standardInput = pipe.fileHandleForReading
            p.environment?[ExtrasRunner.launchKey] = "stdin"
        } else {
            p.standardInput = FileHandle.nullDevice
            p.environment?[ExtrasRunner.launchKey] = "independent"
        }
        let fd = openat(dir.descriptor, log.lastPathComponent,
                        O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw ControlError("cannot open \(log.path)") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard dir.stillNamed(), fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw ExtrasRunner.Failure.unavailable }
        p.standardOutput = handle
        p.standardError = handle
        do { try p.run() } catch { throw ControlError("could not start the assistants supervisor: \(error)") }
        // The trampoline ends at once; collected here so it is no zombie.
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ControlError("could not start the assistants supervisor (see \(log.path))") }
    }

    /// How the supervisor is started (see `spawnSupervisor`).
    static func supervisorArguments(executable: String) -> [String] {
        ["__detach-spawn", "--", executable, "daemon", "--all", "--extras-only"]
    }

    // MARK: - Listing (menu Assistants cards)

    struct Card: Equatable {
        var profile: String
        var name: String
        var state: String          // active | adding | removing
        var running: Bool
        var autostart: Bool
        var botUsername: String?
        var hasBot: Bool
        var model: String?
        var isDefault: Bool
        var character: String?
        var failed = false
        var older = false
    }

    static func isRunning(_ r: AssistantRegistry.Record) -> Bool { !processes(r).isEmpty }

    private static func processes(_ r: AssistantRegistry.Record) -> [MemberLeases.Entry] {
        guard let dir = MemberLeases.directory(profile: r.name, generation: r.generation) else { return [] }
        return MemberLeases.users(dir, assistantsOnly: true)
    }

    /// It didn't change to the installed version with the last update.
    static func isOlder(_ side: MemberLease.Sidecar) -> Bool { side.releaseSequence < ReleaseSequence.compiled }

    /// It is on, and the process that runs the others can't get it started.
    /// Ask only for one that isn't running.
    static func didNotStart(_ r: AssistantRegistry.Record, registryPaths: AssistantRegistry.Paths = .live) -> Bool {
        r.state == "active" && r.autostart && r.name != AssistantProfile.defaultName
            && ExtrasRunner.NotStarted.contains(r.generation, registryPaths)
    }

    /// For `/status` and `profiles list`.
    static func stateWords(_ r: AssistantRegistry.Record, running: Bool, failed: Bool) -> String {
        switch r.state {
        case "active": return running ? "running" : failed ? "didn't start" : "stopped"
        case "adding": return "being set up"
        default: return "being deleted"
        }
    }

    /// Registry + lease probe (cheap). Bot @handle and model come from the
    /// caller's cache (`details`).
    static func cards(registryPaths: AssistantRegistry.Paths = .live,
                      details: (String) -> (botUsername: String?, model: String?) = { _ in (nil, nil) }) -> [Card] {
        guard let doc = (try? AssistantRegistry.read(registryPaths)) ?? nil else { return [] }
        let ordered = doc.records.sorted { a, b in
            if a.name == AssistantProfile.defaultName { return true }
            if b.name == AssistantProfile.defaultName { return false }
            return a.displayName.lowercased() < b.displayName.lowercased()
        }
        return ordered.map { r in
            let processes = Self.processes(r), running = !processes.isEmpty
            let d = details(r.name)
            return Card(profile: r.name, name: r.displayName, state: r.state, running: running, autostart: r.autostart,
                        botUsername: d.botUsername, hasBot: r.bot.current != nil, model: d.model,
                        isDefault: r.name == AssistantProfile.defaultName, character: r.character,
                        failed: !running && didNotStart(r, registryPaths: registryPaths),
                        older: processes.contains { $0.sidecar.map(isOlder) == true })
        }
    }

    /// `briglia --profile <n> setup-api status`, parsed (bot @handle, model).
    static func readDetails(profile: String) -> (botUsername: String?, model: String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["--profile", profile, "setup-api", "status"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: AssistantProfile.environmentKey)
        env[AssistantProfile.experimentalKey] = "1"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (nil, nil) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil) }
        let username = (json["telegram"] as? [String: Any])?["bot_username"] as? String
        let providers = json["providers"] as? [String: Any]
        var model: String?
        if let active = providers?["active"] as? String,
           let entry = (providers?["profiles"] as? [String: Any])?[active] as? [String: Any] {
            model = entry["model"] as? String
        }
        return (username, model)
    }

    /// The menu's second-process settings page for an extra: `briglia
    /// --profile <n> menu` with `BRIGLIA_MENU_CHILD=1` (no Start/Stop there; if
    /// the assistant runs, its own live menu answers). Detached, output to
    /// that profile's log folder.
    static func openSettings(_ profile: String) throws {
        guard profile != AssistantProfile.defaultName else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["__setsid-exec", "--", executable, "--profile", profile, "menu"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: AssistantProfile.environmentKey)
        env[AssistantProfile.experimentalKey] = "1"
        env[MenuChild.key] = "1"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { throw ControlError("could not open its settings: \(error)") }
    }
}

/// A menu opened by the Assistants page for another assistant.
enum MenuChild {
    static let key = "BRIGLIA_MENU_CHILD"
    static var active: Bool { ProcessInfo.processInfo.environment[key] == "1" }
    /// The page shows another assistant, whoever serves it: that menu, or the
    /// assistant itself while it runs. It is turned on and off on the first
    /// assistant's Assistants page.
    static var ofAnother: Bool { active || AssistantProfile.isExtra }
}
