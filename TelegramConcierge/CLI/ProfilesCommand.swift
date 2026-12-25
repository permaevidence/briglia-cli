import ArgumentParser
import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `briglia profiles …` — extra assistants on this computer
/// (MULTI_ASSISTANT_PLAN v5 §10.1). Available to everyone, also while only
/// the first assistant exists.
struct ProfilesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profiles",
        abstract: "Manage the assistants on this computer.",
        subcommands: [List.self, Add.self, Start.self, Stop.self, Rename.self, Remove.self]
    )

    static func requireDefault() throws {
        guard AssistantProfile.isDefault else {
            print("✖ Manage assistants from the default assistant: run `briglia profiles …` without --profile.")
            throw ExitCode(2)
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List the assistants on this computer.")

        func run() throws {
            let doc: AssistantRegistry.Document?
            do { doc = try AssistantRegistry.read(.live) } catch {
                print("✖ \(error)")
                throw ExitCode(1)
            }
            guard let doc else {
                print("Only the default assistant exists on this computer.")
                return
            }
            for r in doc.records.sorted(by: { ($0.name == AssistantProfile.defaultName ? "" : $0.name) < ($1.name == AssistantProfile.defaultName ? "" : $1.name) }) {
                let bot = r.bot.current == nil ? "no bot" : "bot set"
                let inbox = r.inbox.current == nil ? "no inbox" : "inbox set"
                let running = AssistantControl.isRunning(r)
                let state = AssistantControl.stateWords(r, running: running, failed: !running && AssistantControl.didNotStart(r))
                print("\(r.name)\t\(r.displayName)\t\(bot)\t\(inbox)\t\(state)")
            }
        }
    }

    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "add", abstract: "Add an assistant.")

        @Argument(help: "Profile id: lower-case letters, digits and -, up to 24 characters.")
        var name: String

        @Option(name: .customLong("name"), help: "The assistant's name (also the name it uses for itself).")
        var displayName: String

        @Option(name: .customLong("home"), help: "Home folder (default ~/Briglia/<profile>).")
        var home: String?

        @Option(name: .customLong("character"), help: "Its character: \(AssistantCharacter.allCases.map(\.rawValue).joined(separator: ", ")) (default: a free one).")
        var character: String?

        @Flag(name: .customLong("copy-keys"), help: "Copy the default assistant's API keys and model choices (never its bot, ChatGPT login, inbox or spend).")
        var copyKeys = false

        @Flag(name: .customLong("bot-token-stdin"), help: "Read the new assistant's own Telegram bot token from standard input.")
        var botTokenStdin = false

        func run() async throws {
            try ProfilesCommand.requireDefault()
            try IdentityMigration.gateMutatingEntry()
            let botToken: String? = botTokenStdin
                ? (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            if let botToken, AssistantRegistry.digest(.bot, botToken) == nil {
                print("✖ That doesn't look like a bot token (format 123456789:AA…, from @BotFather).")
                throw ExitCode(2)
            }
            let chosen = try ProfilesCommand.known(character)
            let display = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let homeFolder = home.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
                ?? LandingZone.defaultExtraHome(name)
            do {
                try await AssistantControl.create(AssistantControl.CreateRequest(
                    profile: name, displayName: display, homeFolder: homeFolder, botToken: botToken,
                    copyKeys: copyKeys, character: chosen),
                    autostart: true)
            } catch {
                print("✖ \(error)")
                throw ExitCode(1)
            }
            print("✔ Added the assistant ‘\(display)’ (profile \(name)). Home folder: \(homeFolder.path)")
            // The labs decide themselves when it runs.
            if !(adaCLIVersion.hasSuffix("-dev") && ProcessInfo.processInfo.environment["BRIGLIA_TEST_ADD_ONLY"] == "1") {
                let language = MenuEnvironment.defaultLanguage()
                do { print("  " + (try AssistantControl.start(name, language: language))) } catch {
                    print("  ⚠ \(error)")
                    print(language == "it" ? "  Non è ancora acceso. Accendilo con: briglia profiles start \(name)"
                        : "  It isn’t on yet. Turn it on with: briglia profiles start \(name)")
                }
            }
            print("  \(ManagedBots.workAreaNote)")
        }
    }

    /// The character a user typed.
    static func known(_ character: String?) throws -> AssistantCharacter? {
        guard let character else { return nil }
        guard let known = AssistantCharacter(rawValue: character.lowercased()) else {
            print("✖ Unknown character. Choose one of: \(AssistantCharacter.allCases.map(\.rawValue).joined(separator: ", ")).")
            throw ExitCode(2)
        }
        return known
    }
}

/// Creation and per-profile initialisation (shared by the CLI now and the
/// menu later).
enum ProfileProvisioning {
    struct ProvisioningError: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    /// The explicit allow-list copied by `--copy-keys` (plan §10.1, D2): LLM
    /// provider keys, provider profiles and servers, web-search, image and
    /// voice keys, model/effort/provider selection. Never: the Telegram bot
    /// or pairing, the ChatGPT login, the AgentMail key/inbox, the persona
    /// name, spend caps or history, the user profile.
    static let copyableSecretKeys: [String] = [
        KeychainHelper.llmProviderKey, ProviderProfiles.activeProfileKey, ProviderProfiles.runtimeProtocolKey,
        ProviderProfiles.runtimeNativeMediaKey, ProviderServers.listKey, ProviderServers.customBindingKey,
        ProviderServers.localBindingKey, OpenRouterPinMap.storageKey,
        KeychainHelper.openRouterApiKeyKey, KeychainHelper.openRouterModelKey,
        KeychainHelper.openRouterProvidersKey, KeychainHelper.openRouterReasoningEffortKey, ProviderProfiles.openrouterTextOnlyKey,
        ProviderProfiles.opencodeApiKeyKey, ProviderProfiles.opencodeModelKey, ProviderProfiles.opencodeReasoningEffortKey,
        ProviderProfiles.opencodeTextOnlyKey,
        ProviderProfiles.customBaseURLKey, ProviderProfiles.customApiKeyKey, ProviderProfiles.customModelKey,
        ProviderProfiles.customReasoningEffortKey, ProviderProfiles.customTextOnlyKey, ProviderProfiles.customProtocolKey,
        ProviderProfiles.customNativeMediaKey,
        ProviderProfiles.subscriptionModelKey, ProviderProfiles.subscriptionEffortKey, ProviderProfiles.subscriptionTextOnlyKey,
        ProviderProfiles.openaiApiKeyKey, ProviderProfiles.openaiModelKey, ProviderProfiles.openaiEffortKey,
        ProviderProfiles.openaiTextOnlyKey,
        KeychainHelper.lmStudioBaseURLKey, KeychainHelper.lmStudioModelKey, ProviderProfiles.localTextOnlyKey,
        KeychainHelper.lmStudioDescriptionModelKey, KeychainHelper.lmStudioDescriptionBaseURLKey,
        KeychainHelper.openAICompatibleBaseURLKey, KeychainHelper.openAICompatibleModelKey,
        KeychainHelper.openAICompatibleApiKeyKey, KeychainHelper.openAICompatibleReasoningEffortKey,
        KeychainHelper.textOnlyModelEnabledKey, KeychainHelper.visionPreprocessorModelKey,
        KeychainHelper.visionPreprocessorProviderKey, KeychainHelper.visionPreprocessorBackendKey,
        KeychainHelper.visionPreprocessorReasoningEffortKey,
        KeychainHelper.phoneAppEnabledKey,
        KeychainHelper.keepAwakeEnabledKey,
    ] + ProviderAccounts.serviceKeys.sorted()

    /// Keys the init child accepts: the allow-list plus the two identity
    /// values `profiles add` sets itself.
    static var initAcceptedKeys: Set<String> {
        Set(copyableSecretKeys + [ProviderAccounts.bindingKey, KeychainHelper.assistantNameKey, KeychainHelper.telegramBotTokenKey,
                                  ProviderProfiles.subscriptionGenerationKey, SubscriptionSharing.accountFingerprintKey,
                                  // Sign in with ChatGPT selection (never a token).
                                  ChatGPTRoute.routeKey, ChatGPTRoute.siwcRegistrationKey, ChatGPTRoute.siwcIdentityKey,
                                  ChatGPTRoute.siwcGenerationKey, ChatGPTRoute.siwcModelKey, ChatGPTRoute.siwcEffortKey,
                                  ChatGPTRoute.siwcTextOnlyKey,
                                  // Stage 4 (§28.3/§28.4): the owner's chat, the bot's @handle, the greeting flag.
                                  KeychainHelper.telegramChatIdKey, KeychainHelper.telegramBotUsernameKey,
                                  KeychainHelper.assistantGreetingPendingKey])
    }

    /// Default's values for the allow-list (read in default's process).
    /// ChatGPT is never copied but SHARED (§25.6, D2): when default's provider
    /// is ChatGPT, the new extra is bound to the current machine login
    /// (generation + account fingerprint, from ONE validated snapshot); no
    /// token is ever copied. An unusable login binds nothing.
    static func copyableSecrets(from snapshot: [String: String], bootstrap: Bool = false) -> [String: String] {
        var out: [String: String] = [:]
        for key in copyableSecretKeys {
            // Normal provisioning needs only the bindings. Keep the phone
            // switch local and the old explicit CLI bootstrap compatible.
            if !bootstrap && (ProviderAccounts.serviceKeys.contains(key) || key == KeychainHelper.phoneAppEnabledKey) {
                continue
            }
            if let value = snapshot[key], !value.isEmpty { out[key] = value }
        }
        // A partially configured endpoint has no server binding for compact
        // to consume. Its unfinished credential must stay on the computer.
        if !bootstrap && out[ProviderServers.customBindingKey] == nil {
            out[ProviderProfiles.customApiKeyKey] = nil
        }
        // Sign in with ChatGPT (SIWC plan §3.8 "Adding an assistant"): the
        // route and the SIWC selection keys from one validated read of the
        // shared store; never a token. Unusable → bound to nothing.
        let chatGPT = snapshot[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.chatgpt.rawValue
        if chatGPT, snapshot[ChatGPTRoute.routeKey] == "siwc" {
            for key in SIWCSelection.selectionKeys { out.removeValue(forKey: key) }
            out.removeValue(forKey: KeychainHelper.openAICompatibleApiKeyKey)
            let copied = SIWCSelection.copyForNewExtra(defaultStored: snapshot,
                                                       machineStore: SIWCStore(directory: MachinePaths.defaultConfigRoot()))
            for (key, value) in copied { out[key] = value }
            return out
        }
        if chatGPT,
           let state = try? SubscriptionAuthStore(directory: MachinePaths.defaultConfigRoot()).read(),
           let credential = state.credential, state.requiresLogin != true, state.pendingLogin == nil {
            out[ProviderProfiles.subscriptionGenerationKey] = state.generation
            out[SubscriptionSharing.accountFingerprintKey] = SubscriptionSharing.fingerprint(credential.account)
            if out[KeychainHelper.openAICompatibleApiKeyKey] != nil { out[KeychainHelper.openAICompatibleApiKeyKey] = state.generation }
        } else if chatGPT {
            // No usable login to bind: the runtime slot must not carry a stale generation.
            out.removeValue(forKey: KeychainHelper.openAICompatibleApiKeyKey)
        }
        return out
    }

    static func validateDisplayName(_ name: String) throws {
        let result = AssistantName.validate(name)
        guard case .valid(let trimmed) = result else {
            throw ProvisioningError(AssistantName.invalidMessage(result))
        }
        guard trimmed.utf8.elementsEqual(name.utf8) else {
            throw ProvisioningError("the assistant's name must not start or end with whitespace")
        }
    }

    /// Create the profile (plan §5.7 `add`) and activate it at once (the
    /// original one-step behaviour; `profiles add` without stage-4 setup).
    static func add(name: String, displayName: String, homeFolder: URL, botToken: String? = nil,
                    template: String? = nil, registryPaths: AssistantRegistry.Paths = .live,
                    character: AssistantCharacter? = nil) throws {
        let pending = try beginAdd(name: name, displayName: displayName, homeFolder: homeFolder, botToken: botToken,
                                   template: template, registryPaths: registryPaths, character: character)
        do { try pending.activate(autostart: true) } catch {
            pending.rollback()
            throw error
        }
    }

    private static func releaseAdder(_ lock: ProfileFileLock) {
        defer { lock.release() }
        var held = stat(), named = stat()
        guard fstat(lock.fd, &held) == 0, lstat(lock.path, &named) == 0,
              named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1, named.st_size == 0,
              HostDir.FileIdentity(held) == HostDir.FileIdentity(named) else { return }
        unlink(lock.path)
    }

    /// A profile published PROVISIONAL (`adding`) by its operation, which
    /// holds the tx lease, `machine/identity-tx.lock` and the ChatGPT sharing
    /// lock until `activate` or `rollback` (§28.6 S4-P1). While it lasts no
    /// member may enter except this operation's `__profile-init` children
    /// (`MemberEntry`, `BRIGLIA_PROVISIONING_OP`), and the operation may
    /// reserve the profile's bot (`AssistantRegistry.begin(provisioningOp:)`).
    final class PendingAdd {
        let name: String
        let op: String
        let generation: String
        let registryPaths: AssistantRegistry.Paths
        let registryExisted: Bool
        private var adder: ProfileFileLock?
        private var identity: ProfileFileLock?
        private var share: ProfileFileLock?
        private var admission: FirstAddAdmission?
        private let firstGeneration: String
        private let migratedLegacy: Bool
        private var files: ProvisionalFiles
        private(set) var finished = false

        fileprivate init(name: String, op: String, generation: String, registryPaths: AssistantRegistry.Paths,
                         registryExisted: Bool, adder: ProfileFileLock, identity: ProfileFileLock, share: ProfileFileLock?,
                         admission: FirstAddAdmission?, firstGeneration: String,
                         migratedLegacy: Bool, files: ProvisionalFiles) {
            self.name = name; self.op = op; self.generation = generation; self.registryPaths = registryPaths
            self.registryExisted = registryExisted; self.adder = adder; self.identity = identity; self.share = share
            self.admission = admission
            self.firstGeneration = firstGeneration
            self.migratedLegacy = migratedLegacy
            self.files = files
        }

        /// The environment entry that admits this operation's init child.
        var admissionEnvironment: [String: String] { [MemberEntry.provisioningOpKey: op] }

        private func verify(_ doc: AssistantRegistry.Document) throws {
            guard !finished, let first = doc.record(AssistantProfile.defaultName), first.state == "active",
                  first.generation == firstGeneration,
                  let row = doc.record(name), row.state == "adding", row.addingOp == op, row.generation == generation,
                  ProfileFileLock.probe(registryPaths.txLease(op)) == .live else { throw EnrollmentWait.membership }
            if let admission {
                try admission.verify()
                let solo = try MachineDirectory.solo(registryPaths, name: first.displayName, initialize: false)
                guard solo.records[0].generation == firstGeneration, solo.records[0].character == first.character,
                      solo.directory == doc.directory else { throw EnrollmentWait.membership }
            }
            try files.verify()
        }

        func verify() throws {
            guard let doc = try AssistantRegistry.read(registryPaths) else { throw EnrollmentWait.membership }
            try verify(doc)
        }

        func initialize(_ payload: [String: Any], executable: String) throws {
            try AssistantChanges.wait { try verify() }
            try ProfileProvisioning.runInit(profile: name, payload: payload, executable: executable,
                                            extraEnvironment: admissionEnvironment)
            try files.initialized(main: firstGeneration, generation: generation)
        }

        /// Activate only our own provisional record (same op and generation).
        /// On failure the operation keeps its leases and its rollback (Codex
        /// stage-4 S4-R1-7), unless the record is visibly active already (the
        /// write landed but reported an error): then it counts as activated.
        func activate(autostart: Bool, creation: AssistantLifecycle.Creation? = nil, basis: String? = nil) throws {
            precondition(!finished, "provisional add already finished")
            do {
                if let hook = ProfileProvisioning.activateFaultForTesting { try hook() }
                try AssistantRegistry.withLock(registryPaths, publication: creation?.activation(basis)) { doc in
                    guard var d = doc, let i = d.index(name), d.records[i].state == "adding",
                          d.records[i].addingOp == op, d.records[i].generation == generation else {
                        throw ProvisioningError("‘\(name)’ changed while it was being added; nothing was activated")
                    }
                    try AssistantChanges.wait { try verify(d) }
                    try creation?.verifyPending(d)
                    if admission != nil {
                        let blocking = UnleasedInstances.findings(registryPaths: registryPaths)
                        if !blocking.isEmpty { throw EnrollmentWait.instances(blocking) }
                    }
                    d.records[i].state = "active"
                    d.records[i].addingOp = nil
                    d.records[i].autostart = autostart
                    try MachineDirectory.assign(&d)
                    _ = try MachineDirectory.roster(d)
                    try d.directory?.advance()
                    if let creation { d.lifecycle = creation.receipt.witness(.applied) }
                    doc = d
                }
            } catch {
                guard let landed = try? AssistantRegistry.read(registryPaths),
                      creation == nil || landed.lifecycle == creation?.receipt.witness(.applied),
                      landed.record(AssistantProfile.defaultName)?.generation == firstGeneration,
                      let r = landed.record(name), r.state == "active", r.generation == generation else { throw error }
            }
            // The registry is committed. A failed marker is retried on open.
            if !registryExisted { try? MachineDirectory.retireSolo(registryPaths) }
            release()
        }

        /// Undo our own provisional record and its roots (never an active one).
        @discardableResult
        func rollback() -> Bool {
            guard !finished else { return false }
            defer { release() }
            return ProfileProvisioning.rollbackAdd(name: name, op: op, generation: generation, registryPaths: registryPaths,
                removeRegistry: !registryExisted, migratedLegacy: migratedLegacy, firstGeneration: firstGeneration,
                files: files)
        }

        private func release() {
            finished = true
            if let adder { ProfileProvisioning.releaseAdder(adder) }
            adder = nil
            share?.release(); share = nil
            identity?.release(); identity = nil
            admission = nil
        }

        deinit { if !finished { rollback() } }
    }

    /// Publish the profile provisional (plan §5.7 `add`): refused at the
    /// assistant cap, for an invalid/reserved/existing id or a name already in
    /// use. Holds `machine/identity-tx.lock` (non-blocking) while the registry
    /// is created and default's current bot/inbox are seeded, so no default
    /// identity change started before the registry existed can commit after
    /// it.
    static func beginAdd(name: String, displayName: String, homeFolder: URL, botToken: String? = nil,
                         template: String? = nil, registryPaths: AssistantRegistry.Paths = .live,
                         admission live: FirstAddAdmission? = nil, character: AssistantCharacter? = nil,
                         creation: AssistantLifecycle.Creation? = nil) throws -> PendingAdd {
        guard AssistantProfile.isUsableExtraName(name) else {
            throw ProvisioningError("‘\(name)’ is not a valid assistant id (lower-case letters, digits and -, up to 24; not default/all/shared/profiles)")
        }
        try validateDisplayName(displayName)
        guard AssistantProfile.isDefault else { throw ProvisioningError("Add assistants from the first assistant.") }
        try registryPaths.ensureMachineDirectory()
        let identity: ProfileFileLock
        switch ProfileFileLock.take(registryPaths.identityLock, waitSeconds: AssistantChanges.lockSeconds) {
        case .acquired(let l): identity = l
        case .busy:
            if live != nil || creation != nil { throw EnrollmentWait.runtime }
            throw ProvisioningError("finish the bot or email change in your first assistant, then try again")
        case .failed(let why): throw ProvisioningError(why)
        }
        // The new extra becomes a sharer of the ChatGPT login (§25.11).
        let share: ProfileFileLock?
        do { share = try ChatGPTShare.takeLock() } catch {
            identity.release()
            if creation != nil { throw error }
            throw ProvisioningError("\(error)")
        }
        // Codex stage-2 F4: the record is published PROVISIONAL (`adding`,
        // which the entry protocol never admits) under this operation's tx
        // lease, flipped to `active` only by `activate`; a failed add removes
        // only its own still-provisional record.
        let op = creation?.receipt.transaction ?? UUID().uuidString.lowercased()
        let adder: ProfileFileLock
        do {
            try PrivateStorage.ensureDirectory(registryPaths.root, mode: 0o700)
            try PrivateStorage.ensureDirectory(registryPaths.txDir, mode: 0o700)
            guard case .acquired(let l) = ProfileFileLock.take(registryPaths.txLease(op)) else {
                throw ProvisioningError("could not create the lease for adding this assistant")
            }
            adder = l
        } catch {
            share?.release(); identity.release()
            throw error
        }
        func releaseAll() {
            releaseAdder(adder)
            share?.release()
            identity.release()
        }
        var generation = ""
        // A Briglia running without a member lease (started before any
        // registry, switch off) would sit outside every barrier (R1).
        let blocking = UnleasedInstances.findings(registryPaths: registryPaths)
        if !blocking.isEmpty { releaseAll(); throw EnrollmentWait.instances(blocking) }
        var registryExisted = false
        var admission = live
        defer { withExtendedLifetime(admission) {} }
        var firstGeneration = ""
        var migratedLegacy = false
        var files = ProvisionalFiles(name)
        do {
            try AssistantRegistry.withLock(registryPaths, publication: creation?.provisional) { doc in
                registryExisted = doc != nil
                if registryExisted && live != nil { throw EnrollmentWait.membership }
                if !registryExisted {
                    if admission == nil {
                        admission = try creation?.admission ?? AssistantChanges.wait { try FirstAddAdmission() }
                    }
                    try AssistantChanges.wait { try admission?.verify() }
                    // An unconfigured first assistant can legitimately have
                    // no file yet. Establish it before publishing the first
                    // registry. Thereafter absence is a storage error.
                    switch HostFiles.read(HostStoredState.settingsFile) {
                    case .absent: try KeychainHelper.transaction { _ in }
                    case .notKnown: throw ProviderAccounts.Failure()
                    case .value: break
                    }
                }
                // Before publication the solo reader still accepts an absent
                // store. Require the same strict account view as the child.
                var d: AssistantRegistry.Document
                if let doc {
                    _ = try KeychainHelper.strictSnapshot()
                    migratedLegacy = doc.directory == nil
                    d = doc
                } else {
                    let stored = try ProviderAccounts.view().store
                    let mainName = AssistantName.current { stored[$0] }
                    d = try MachineDirectory.solo(registryPaths, name: mainName, initialize: true)
                    if let b = stored[KeychainHelper.telegramBotTokenKey] { d.records[0].bot.current = AssistantRegistry.digest(.bot, b) }
                    if let i = stored[KeychainHelper.agentMailInboxAddressKey] { d.records[0].inbox.current = AssistantRegistry.digest(.inbox, i) }
                }
                try MachineDirectory.assign(&d)
                firstGeneration = try MachineDirectory.roster(d).members[0].generation
                try creation?.validate(d)
                // Refused while an upgrade barrier exists (§5.7, §6.3 step 3).
                if let barrier = UpgradeBarrier.current(), barrier.isActive {
                    throw ProvisioningError("Briglia is updating; try again in a minute")
                }
                guard d.record(name) == nil, !FileManager.default.fileExists(atPath: AssistantProfile.extraConfigRoot(name).path),
                      !FileManager.default.fileExists(atPath: AssistantProfile.extraDataRoot(name).path) else {
                    throw ProvisioningError("an assistant with the id ‘\(name)’ already exists")
                }
                guard d.records.count < AssistantProfile.maxProfiles else {
                    throw ProvisioningError("this computer already has \(AssistantProfile.maxProfiles) assistants, the maximum")
                }
                guard !AssistantRegistry.displayNameTaken(displayName, in: d) else {
                    throw ProvisioningError("another assistant is already called ‘\(displayName)’ — choose a different name")
                }
                let selected = try MachineDirectory.available(character, in: d)
                AssistantRegistry.cleanAll(&d, registryPaths)
                // Early refusal of a bot another assistant holds, before anything
                // is created (the reservation itself is a transaction later).
                if let botToken, let h = AssistantRegistry.digest(.bot, botToken),
                   let owner = AssistantRegistry.holder(of: h, kind: .bot, excluding: name, in: d) {
                    throw ProvisioningError(AssistantRegistry.conflictMessage(.bot, owner: owner))
                }
                if !registryExisted,
                   try AssistantRegistry.readFile(registryPaths.firstAssistant, limit: 4096) == nil {
                    try PrivateStorage.writeAtomically(try MachineDirectory.encodedSolo(d),
                                                       to: registryPaths.firstAssistant, mode: 0o600)
                }
                let meta = AssistantProfile.Metadata(version: 1, name: name, displayName: displayName,
                                                     createdAt: Date(), homeFolder: homeFolder.path, template: template)
                try files.prepare(AssistantProfile.encodeMetadata(meta), home: homeFolder)
                try FileManager.default.createDirectory(at: homeFolder, withIntermediateDirectories: true)
                try admission?.verify()
                let record = provisionalRecord(name, displayName, selected, op,
                    generation: creation?.receipt.generation ?? UUID().uuidString.lowercased())
                generation = record.generation
                d.records.append(record)
                if let creation { d.lifecycle = creation.receipt.witness(.adding) }
                doc = d
            }
        } catch {
            if files.started {
                rollbackAdd(name: name, op: op, generation: generation, registryPaths: registryPaths,
                            removeRegistry: !registryExisted, migratedLegacy: migratedLegacy,
                            firstGeneration: firstGeneration, files: files, publicationFailed: true)
            }
            releaseAll()
            throw error
        }
        let pending = PendingAdd(name: name, op: op, generation: generation, registryPaths: registryPaths,
                                 registryExisted: registryExisted, adder: adder, identity: identity, share: share,
                                 admission: admission, firstGeneration: firstGeneration,
                                 migratedLegacy: migratedLegacy, files: files)
        afterProvisionalPublish()
        // Publish, then look: an inactive Briglia that took its instance lock
        // before the registry existed either sees the registry and enrolls
        // (late enrollment) or is seen here. Give a racing enrollment a moment.
        let deadline = Date().addingTimeInterval(unleasedGraceSeconds)
        while case let late = UnleasedInstances.findings(registryPaths: registryPaths), !late.isEmpty {
            if Date() >= deadline {
                pending.rollback()
                throw EnrollmentWait.instances(late)
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return pending
    }

    static func provisionalRecord(_ name: String, _ displayName: String, _ character: AssistantCharacter,
                                  _ op: String, generation: String) -> AssistantRegistry.Record {
        var record = AssistantRegistry.newRecord(name: name, displayName: displayName, generation: generation)
        record.character = character.rawValue
        record.state = "adding"
        record.addingOp = op
        return record
    }

    static var unleasedGraceSeconds: TimeInterval = 5

    /// Selftests: fail the activation write (S4-R1-7).
    nonisolated(unsafe) static var activateFaultForTesting: (() throws -> Void)?

    /// Test seam: runs right after the provisional record was published.
    static var afterProvisionalPublish: () -> Void = {}

    /// A failed publication can mean either side of the atomic rename.
    /// Decide under registry.lock and keep it through cleanup. Once a child
    /// could have run, absence alone is never permission to unlink anything.
    @discardableResult
    static func rollbackAdd(name: String, op: String, generation: String, registryPaths: AssistantRegistry.Paths, removeRegistry: Bool,
                            migratedLegacy: Bool = false, firstGeneration: String? = nil, files: ProvisionalFiles? = nil,
                            publicationFailed: Bool = false, configRoot: URL? = nil, dataRoot: URL? = nil) -> Bool {
        guard AssistantProfile.isUsableExtraName(name) else { return false }
        return (try? AssistantRegistry.withExclusiveAccess(registryPaths) {
            guard var d = try AssistantRegistry.read(registryPaths) else {
                guard publicationFailed, removeRegistry, let files else { return false }
                return files.cleanup()
            }
            var preview = d
            try MachineDirectory.assign(&preview)
            guard let main = d.record(AssistantProfile.defaultName), main.state == "active",
                  firstGeneration == nil || main.generation == firstGeneration else { return false }
            guard let i = d.index(name) else {
                guard publicationFailed, !removeRegistry, let files else { return false }
                return files.cleanup()
            }
            guard d.records[i].state == "adding", d.records[i].addingOp == op,
                  d.records[i].generation == generation else { return false }
            if d.lifecycle?.phase == .adding && d.lifecycle?.transaction == op { d.lifecycle = nil }
            d.records.remove(at: i)
            if removeRegistry, d.records.count == 1 {
                if let firstGeneration {
                    let solo = try MachineDirectory.solo(registryPaths, name: main.displayName, initialize: false)
                    guard solo.records[0].generation == firstGeneration, solo.records[0].character == main.character,
                          solo.directory == d.directory else { return false }
                }
                guard unlink(registryPaths.registry.path) == 0 else { return false }
                try PrivateStorage.fsyncDirectory(registryPaths.root.path)
            } else {
                // Undo the provisional backfill only if no concurrent edit
                // advanced the revision. Preserve all reservation changes.
                if migratedLegacy, d.directory == MachineDirectory.Revision() {
                    d.directory = nil
                    for j in d.records.indices { d.records[j].character = nil }
                }
                try AssistantRegistry.write(d, registryPaths)
            }
            if let files { return files.cleanup() }
            // Explicit scratch roots supplied by the isolated rollback probe.
            if let configRoot { rmdir(configRoot.path) }
            if let dataRoot { rmdir(dataRoot.path) }
            return true
        }) ?? false
    }

    /// Run `briglia --profile <name> __profile-init` with `payload` (JSON) on
    /// stdin: the profile's own process writes its own secret store.
    static func runInit(profile: String, payload: [String: Any],
                        executable: String = AgentMailService.brigliaPath(),
                        extraEnvironment: [String: String] = [:]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--profile", profile, "__profile-init"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: AssistantProfile.environmentKey)
        env[AssistantProfile.experimentalKey] = "1"
        for (k, v) in extraEnvironment { env[k] = v }
        process.environment = env
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try? input.fileHandleForWriting.close()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ProvisioningError("initialising ‘\(profile)’ failed: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}

/// Hidden: write the initial settings of the SELECTED extra profile from a
/// JSON payload on stdin (allow-listed keys only). Run by `profiles add`.
struct ProfileInitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__profile-init",
        abstract: "Internal: initialise an extra assistant's settings.",
        shouldDisplay: false
    )

    func run() throws {
        guard AssistantProfile.isExtra else {
            print("✖ __profile-init runs only for an extra assistant")
            throw ExitCode(2)
        }
        // Only the add operation that is still setting this assistant up
        // (MemberEntry admitted it to its provisional record): never against
        // an active assistant (Codex stage-4 round-1 note).
        guard let record = (try? AssistantRegistry.read(.live))??.record(AssistantProfile.selectedName),
              record.generation == MemberEntry.generation,
              record.state == "adding", MemberEntry.provisioningAdmits(record, role: .session(kind: "__profile-init")) else {
            print("✖ __profile-init runs only while its assistant is being added")
            throw ExitCode(2)
        }
        try StoragePaths.ensureRootsChecked()
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let json = try? LinkJSON.parse(bytes: Array(data), maximumBytes: data.count),
              let fields = json.member("secrets")?.members else {
            print("✖ __profile-init: malformed payload")
            throw ExitCode(2)
        }
        func strings(_ fields: [LinkJSON.Member]) throws -> [String: String] {
            var values: [String: String] = [:]
            for field in fields {
                guard let value = field.value.stringValue, values[field.name] == nil else { throw ExitCode(2) }
                values[field.name] = value
            }
            return values
        }
        var secrets = try strings(fields)
        let accepted = ProfileProvisioning.initAcceptedKeys
        let refused = secrets.keys.filter { !accepted.contains($0) }
        guard refused.isEmpty else {
            print("✖ __profile-init: refusing keys outside the allow-list: \(refused.sorted().joined(separator: ", "))")
            throw ExitCode(2)
        }
        let botKeys = [KeychainHelper.telegramBotTokenKey, KeychainHelper.telegramChatIdKey, KeychainHelper.telegramBotUsernameKey]
        func requireReservation(_ bot: [String: String]) throws {
            guard bot.keys.allSatisfy(botKeys.contains), let token = bot[KeychainHelper.telegramBotTokenKey],
                  let pending = record.bot.pending, pending.value == AssistantRegistry.digest(.bot, token),
                  record.activeTx[AssistantRegistry.Kind.bot.rawValue]?.txId == pending.txId else { throw ExitCode(2) }
        }
        if let value = json.member("account_basis") {
            guard let basis = value.stringValue, basis.utf8.count == 32, LinkHex.decode(basis) != nil,
                  let binding = secrets[ProviderAccounts.bindingKey], botKeys.allSatisfy({ secrets[$0] == nil }),
                  secrets[KeychainHelper.assistantNameKey]?.utf8.elementsEqual(record.displayName.utf8) == true
            else { throw ExitCode(2) }
            if let reserved = json.member("reserved_bot") {
                guard let fields = reserved.members, try ProviderAccounts.decodeBindings(binding).bootstrap else { throw ExitCode(2) }
                let bot = try strings(fields)
                try requireReservation(bot)
                for (key, value) in bot { secrets[key] = value }
            }
            try KeychainHelper.initializeExtra(secrets, basis: basis)
            return
        }
        // Only the second child, inside the bot reservation, has no account
        // basis. It cannot change any account or persona setting.
        guard json.member("reserved_bot") == nil else { throw ExitCode(2) }
        try requireReservation(secrets)
        var changes: [String: String?] = [:]
        for (k, v) in secrets { changes[k] = v }
        try KeychainHelper.saveBatch(changes)
    }
}
