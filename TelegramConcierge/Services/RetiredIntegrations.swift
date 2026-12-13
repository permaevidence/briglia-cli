import Foundation

/// One-time retirement of the gws email/calendar provider and the WhatsApp
/// bridge (owner decision, 2026-10-24; plan `DROP_GWS_WHATSAPP_PLAN.md` v2).
///
/// Runs in `startPolling`, before `configure()`, in the process that polls.
/// Silently converts settings and cleans Briglia's own leftovers. The v1
/// notice fields remain on disk for compatibility with older builds.
///
/// Never touched: any gws binary, `~/.config/gws/**`, gws keyring entries,
/// anything outside `<dataRoot>/whatsapp-bridge`.
enum RetiredIntegrations {

    // MARK: - State file

    enum Step: String, Codable { case pending, done }
    enum NoticeState: String, Codable { case none, pending, attempted, done }
    enum FolderState: String, Codable { case pending, done, absent }

    /// Historical v1 delivery metadata only.
    struct Attempt: Codable, Equatable {
        var channelKind: String?
        var chatId: String?
        var channelGeneration: UInt64
        var at: Date
    }

    struct Gws: Codable, Equatable {
        /// Only old v1 records can request conversion of an absent provider.
        var legacyUnset: Bool
        var conversion: Step
        var notice: NoticeState
        var retryAt: Date?
        var attempt: Attempt?
    }

    struct WhatsApp: Codable, Equatable {
        /// Historical v1 setting, captured before cleanup.
        var wasEnabled: Bool
        var settings: Step
        var folder: FolderState
        /// Recorded BEFORE the first destructive call, so a crash between the
        /// unlink and `done` is recognised.
        /// `link`: only the link was removed, its target untouched.
        var topKind: BridgeFolderRemover.TopKind?
        /// Why the folder step is still pending (doctor).
        var folderDetail: String?
        var notice: NoticeState
        var retryAt: Date?
        var attempt: Attempt?
    }

    struct State: Codable, Equatable {
        var version: Int
        /// Keep even a negative evaluation so older builds skip their probe.
        var evaluated: Bool
        var gws: Gws?
        var whatsapp: WhatsApp?
    }

    static let stateVersion = 1
    static let maxStateBytes = 16 * 1024

    enum Loaded: Equatable {
        case absent
        case ok(State)
        /// Unreadable, too large, undecodable or a version this build does
        /// not know: stay inert and let doctor explain.
        case unreadable(String)
    }

    static func load(_ url: URL) -> Loaded {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            return errno == ENOENT ? .absent : .unreadable("cannot stat (\(String(cString: strerror(errno))))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .unreadable("not a regular file") }
        guard Int(st.st_size) <= maxStateBytes else { return .unreadable("larger than \(maxStateBytes) bytes") }
        guard let data = FileManager.default.contents(atPath: url.path) else { return .unreadable("cannot read") }
        guard let state = try? JSONDecoder.retired.decode(State.self, from: data) else { return .unreadable("not valid retirement state") }
        guard state.version == stateVersion else { return .unreadable("unknown version \(state.version)") }
        return .ok(state)
    }

    /// Selftest seam: return true to make this save fail (fault injection).
    nonisolated(unsafe) static var saveFaultForTesting: ((State) -> Bool)?

    struct SaveFault: Error {}

    static func save(_ state: State, to url: URL) throws {
        if saveFaultForTesting?(state) == true { throw SaveFault() }
        let data = try JSONEncoder.retired.encode(state)
        try PrivateStorage.ensureDirectory(url.deletingLastPathComponent())
        try PrivateStorage.writeAtomically(data, to: url)
    }

    // MARK: - Environment (every path and process seam injectable)

    struct Env {
        var dataRoot: URL
        var stateURL: URL
        var defaults: UserDefaults
        var gwsConfigDirectory: URL
        var userBinGws: String
        var bridge: BridgeScanner
        var remover: BridgeFolderRemover.Seams

        static var live: Env {
            let home = NSHomeDirectory()
            let root = StoragePaths.dataRoot
            return Env(
                dataRoot: root,
                stateURL: root.appendingPathComponent("retired-integrations.json"),
                defaults: Prefs.store,
                gwsConfigDirectory: URL(fileURLWithPath: home).appendingPathComponent(".config/gws", isDirectory: true),
                userBinGws: home + "/.local/bin/gws",
                bridge: .live,
                remover: .live)
        }
    }

    /// Selftest seam for the live environment (doctor, the wipe warning).
    nonisolated(unsafe) static var envOverrideForTesting: Env?
    static var env: Env { envOverrideForTesting ?? .live }

    static let lastUserChannelDefaultsKey = "last_user_channel_address"
    static let whatsappEnabledDefaultsKey = "whatsapp_enabled"

    // MARK: - Migration

    struct Report: Equatable {
        var inert: String?
        var stateWriteFailed = false
        var conversionFailed: String?
        var cleanupFailed: String?
        var settingsFailed: String?
        /// Replacement for an in-memory WhatsApp `lastUserChannel` (nil = none).
        var lastUserChannelReplacement: ChannelAddress?
        var lastUserChannelWasWhatsApp = false
        var bridge: BridgeOutcome?
        var folder: FolderOutcome?
    }

    /// The whole startup pass. Idempotent; every failure leaves retryable work.
    @discardableResult
    static func migrate(_ env: Env = env) -> Report {
        var report = Report()
        // Routing hygiene for the already-loaded ambient fallback: computed
        // from the STORED pairing (configure() has not run yet), and applied
        // by the caller even when the durable steps below stay inert.
        report.lastUserChannelReplacement = pairedTelegramAddress()
        var state: State
        switch load(env.stateURL) {
        case .unreadable(let why):
            report.inert = why
            return report
        case .absent:
            // An unreadable store cannot establish which settings need cleanup.
            if let problem = KeychainHelper.storeReadProblem() {
                report.inert = "secret store unreadable (\(problem)); retirement steps wait for it"
                return report
            }
            state = evaluate(env)
            do { try save(state, to: env.stateURL) } catch {
                report.stateWriteFailed = true
                return report   // nothing changes until the record exists
            }
        case .ok(let loaded):
            state = loaded
            // Cancel old deliveries even for a subsequent downgrade. Failure
            // to save this bookkeeping must not hold up the actual cleanup.
            if state.gws?.notice == .pending || state.gws?.notice == .attempted {
                state.gws?.notice = .none
            }
            if state.whatsapp?.notice == .pending || state.whatsapp?.notice == .attempted {
                state.whatsapp?.notice = .none
            }
            if state != loaded { _ = persist(state, env, &report) }
        }

        // gws step 1: conversion (one conditional transaction; an explicit
        // agentmail/none written meanwhile by setup-api or the menu wins).
        if var gws = state.gws, gws.conversion == .pending {
            do {
                try KeychainHelper.conditionalTransaction { store in
                    let raw = store[KeychainHelper.emailCalendarProviderKey]
                    if raw == "gws" || (raw == nil && gws.legacyUnset) {
                        store[KeychainHelper.emailCalendarProviderKey] = EmailCalendarProvider.none.rawValue
                    }
                    store.removeValue(forKey: KeychainHelper.retiredGwsOAuthClientIDKey)
                    store.removeValue(forKey: KeychainHelper.retiredGwsOAuthClientSecretKey)
                }
                gws.conversion = .done
                state.gws = gws
                if !persist(state, env, &report) { return report }
            } catch {
                report.conversionFailed = error.localizedDescription
            }
        }

        // gws step 2: unconditional silent cleanup (stale copies with any
        // provider selected, a provider restored to "gws" by hand/backup).
        do {
            try KeychainHelper.conditionalTransaction { store in
                store.removeValue(forKey: KeychainHelper.retiredGwsOAuthClientIDKey)
                store.removeValue(forKey: KeychainHelper.retiredGwsOAuthClientSecretKey)
                if store[KeychainHelper.emailCalendarProviderKey] == "gws" {
                    store[KeychainHelper.emailCalendarProviderKey] = EmailCalendarProvider.none.rawValue
                }
            }
        } catch {
            report.cleanupFailed = error.localizedDescription
        }

        // WhatsApp step 1: settings (every start, silent).
        do {
            let telegram = report.lastUserChannelReplacement
            if let data = env.defaults.data(forKey: lastUserChannelDefaultsKey),
               let address = try? JSONDecoder().decode(ChannelAddress.self, from: data),
               address.kind == .whatsapp {
                report.lastUserChannelWasWhatsApp = true
                if let telegram, let encoded = try? JSONEncoder().encode(telegram) {
                    env.defaults.set(encoded, forKey: lastUserChannelDefaultsKey)
                } else {
                    env.defaults.removeObject(forKey: lastUserChannelDefaultsKey)
                }
            }
            if env.defaults.object(forKey: whatsappEnabledDefaultsKey) != nil {
                env.defaults.removeObject(forKey: whatsappEnabledDefaultsKey)
            }
            try KeychainHelper.conditionalTransaction { store in
                store.removeValue(forKey: KeychainHelper.retiredWhatsappOwnerPhoneKey)
            }
            if var wa = state.whatsapp, wa.settings == .pending {
                wa.settings = .done
                state.whatsapp = wa
                if !persist(state, env, &report) { return report }
            }
        } catch {
            report.settingsFailed = error.localizedDescription
        }

        // WhatsApp steps 2–3: stop any bridge of this install — also when its
        // folder is gone (a running Node need not keep its script on disk) —
        // then remove the folder. Every start while a WhatsApp record exists
        // or the folder is present; a folder that reappears reopens the work.
        let bridgeDir = env.dataRoot.appendingPathComponent("whatsapp-bridge")
        var lst = stat()
        var present = false
        var lstatProblem: String?
        if lstat(bridgeDir.path, &lst) == 0 {
            present = true
        } else if errno != ENOENT {
            present = true
            lstatProblem = String(cString: strerror(errno))
        }
        if present || state.whatsapp != nil {
            if present, var wa = state.whatsapp, wa.folder != .pending {
                wa.folder = .pending; wa.topKind = nil; wa.folderDetail = nil
                state.whatsapp = wa
                if !persist(state, env, &report) { return report }
            }
            let index = bridgeDir.appendingPathComponent("index.js").path
            let stop = env.bridge.stopBridges(target: BridgeScanner.Target(configured: index, canonical: env.bridge.resolve(index)))
            report.bridge = stop
            let outcome: FolderOutcome
            if case .unknown(let why) = stop {
                outcome = .deferred("a WhatsApp bridge process may still be running: \(why)")
            } else if let problem = lstatProblem {
                outcome = .failed("cannot inspect \(bridgeDir.path) (\(problem))")
            } else if present {
                outcome = BridgeFolderRemover.remove(name: "whatsapp-bridge", under: env.dataRoot, seams: env.remover) { kind in
                    guard var wa = state.whatsapp else { return true }   // untracked leftover: silent clean
                    wa.topKind = kind
                    state.whatsapp = wa
                    return persist(state, env, &report)
                }
            } else {
                outcome = .absent
            }
            report.folder = outcome
            if var wa = state.whatsapp {
                switch outcome {
                case .removed:
                    wa.folder = .done; wa.folderDetail = nil
                case .absent:
                    if wa.folder == .pending {
                        // ENOENT after a recorded removal = a crash between the
                        // unlink and `done`; without a record Briglia deleted nothing.
                        wa.folder = wa.topKind == nil ? .absent : .done
                    }
                    wa.folderDetail = nil
                case .deferred(let why), .failed(let why):
                    // Unfinished cleanup is always visible, also when it was
                    // complete before (an orphan bridge found later).
                    wa.folder = .pending; wa.folderDetail = why
                }
                if wa != state.whatsapp {
                    state.whatsapp = wa
                    if !persist(state, env, &report) { return report }
                }
            }
        }
        return report
    }

    private static func persist(_ state: State, _ env: Env, _ report: inout Report) -> Bool {
        do { try save(state, to: env.stateURL); return true }
        catch { report.stateWriteFailed = true; return false }
    }

    /// First run of this build: detect both integrations once.
    static func evaluate(_ env: Env) -> State {
        var state = State(version: stateVersion, evaluated: true, gws: nil, whatsapp: nil)
        let raw = KeychainHelper.load(key: KeychainHelper.emailCalendarProviderKey)
        if raw == "gws" {
            state.gws = Gws(legacyUnset: false, conversion: .pending, notice: .none)
        }
        let enabledKeyPresent = env.defaults.object(forKey: whatsappEnabledDefaultsKey) != nil
        let enabled = env.defaults.bool(forKey: whatsappEnabledDefaultsKey)
        let phone = (KeychainHelper.load(key: KeychainHelper.retiredWhatsappOwnerPhoneKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var lst = stat()
        let folderPresent = lstat(env.dataRoot.appendingPathComponent("whatsapp-bridge").path, &lst) == 0
        var lastIsWhatsApp = false
        if let data = env.defaults.data(forKey: lastUserChannelDefaultsKey),
           let address = try? JSONDecoder().decode(ChannelAddress.self, from: data) {
            lastIsWhatsApp = address.kind == .whatsapp
        }
        if enabledKeyPresent || !phone.isEmpty || folderPresent || lastIsWhatsApp {
            let wasEnabled = enabled && !phone.isEmpty
            state.whatsapp = WhatsApp(wasEnabled: wasEnabled, settings: .pending,
                                      folder: folderPresent ? .pending : .absent, topKind: nil,
                                      folderDetail: nil, notice: .none)
        }
        return state
    }

    /// The paired Telegram address, derived the same way
    /// `updateTelegramChannelRegistration` does.
    static func pairedTelegramAddress() -> ChannelAddress? {
        let token = (KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let chat = (KeychainHelper.load(key: KeychainHelper.telegramChatIdKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, let id = Int(chat) else { return nil }
        return ChannelAddress(kind: .telegram, chatId: String(id))
    }

    // MARK: - Doctor and the wipe warning

    static func gwsConfigDirectoryExists(_ env: Env = env) -> Bool {
        var st = stat()
        return lstat(env.gwsConfigDirectory.path, &st) == 0
    }

    static func doctorLines(_ env: Env = env) -> [String] {
        var lines: [String] = []
        switch load(env.stateURL) {
        case .absent:
            break
        case .unreadable(let why):
            lines.append("retired integrations: state file \(env.stateURL.path) is unreadable (\(why)) — the gws/WhatsApp retirement steps are paused; move the file aside to let Briglia redo them")
        case .ok(let state):
            if state.gws?.conversion == .pending {
                lines.append("gws settings conversion pending — Briglia retries at each start")
            }
            if state.whatsapp?.settings == .pending {
                lines.append("WhatsApp settings cleanup pending — Briglia retries at each start")
            }
            if let w = state.whatsapp, w.folder == .pending {
                lines.append("WhatsApp cleanup of its private bridge (folder \(env.dataRoot.appendingPathComponent("whatsapp-bridge").path)) is not finished\(w.folderDetail.map { " (\($0))" } ?? ""); Briglia retries at each start")
            }
        }
        var st = stat()
        if lstat(env.userBinGws, &st) == 0 {
            lines.append("a gws program is at \(env.userBinGws) (an earlier Briglia may have installed it); Briglia no longer uses or updates it — remove it if you don't use it yourself")
        }
        return lines
    }
}

extension ConversationManager {

    /// Startup pass (before `configure()`): run the migration and fix the
    /// in-memory last channel when it pointed at WhatsApp.
    func applyRetiredIntegrationsMigration() {
        let report = RetiredIntegrations.migrate()
        if let inert = report.inert {
            print("[RetiredIntegrations] state file unreadable (\(inert)); retirement steps paused — see `briglia doctor`")
        }
        if report.stateWriteFailed { print("[RetiredIntegrations] could not write the retirement state; retried at the next start") }
        if let e = report.conversionFailed { print("[RetiredIntegrations] gws settings conversion failed (\(e)); retried at the next start") }
        if let e = report.cleanupFailed { print("[RetiredIntegrations] gws leftover cleanup failed (\(e)); retried at the next start") }
        if let e = report.settingsFailed { print("[RetiredIntegrations] WhatsApp settings cleanup failed (\(e)); retried at the next start") }
        if case .deferred(let why)? = report.folder { print("[RetiredIntegrations] WhatsApp bridge folder kept for now: \(why)") }
        if case .failed(let why)? = report.folder { print("[RetiredIntegrations] WhatsApp bridge folder not fully removed: \(why)") }
        // Routing hygiene, independent of the durable steps' success.
        if lastUserChannelAddress?.kind == .whatsapp {
            lastUserChannelAddress = report.lastUserChannelReplacement
        }
    }
}

extension JSONEncoder {
    static var retired: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var retired: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
