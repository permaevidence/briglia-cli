import Foundation
#if canImport(Glibc)
import Glibc
#endif
#if canImport(Darwin)
import Darwin
#endif

extension Notification.Name {
    static let adaLLMProviderDidChange = Notification.Name("ada.llmProviderDidChange")
}

enum LLMProvider: String, CaseIterable, Identifiable {
    case openRouter = "openrouter"
    case lmStudio = "lmstudio" // Kept as "lmstudio" for backward compatibility; represents any local provider
    case openAICompatible = "openai_compatible" // Any remote OpenAI-compatible endpoint (base URL + API key)

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .lmStudio: return "Local Inference"
        case .openAICompatible: return "OpenAI-Compatible"
        }
    }

    /// Non-OpenRouter, OpenAI-compatible `/chat/completions` endpoints (local or remote custom API).
    /// These share the same request format and provider-routing behavior; they differ only in auth.
    var isCustomEndpoint: Bool {
        switch self {
        case .lmStudio, .openAICompatible: return true
        case .openRouter: return false
        }
    }

    static var defaultProvider: LLMProvider { .lmStudio }

    static func fromStoredValue(_ value: String?) -> LLMProvider {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let provider = LLMProvider(rawValue: normalized) else {
            return .defaultProvider
        }
        return provider
    }
}

enum VoiceTranscriptionProvider: String, CaseIterable, Identifiable {
    // Order matters: allCases drives the pickers, OpenAI is shown first.
    case openAI = "openai"
    case local

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .local:
            return "Local (Whisper)"
        case .openAI:
            return "OpenAI (gpt-transcribe)"
        }
    }

    // Briglia CLI is cloud-only: the WhisperKit shim never reports a ready model,
    // so .local would break every voice message. Default to OpenAI and
    // normalize any stored "local" (older/incomplete installs, imported
    // Ada.app state) at the single read choke point.
    static var defaultProvider: VoiceTranscriptionProvider { .openAI }

    static func fromStoredValue(_ value: String?) -> VoiceTranscriptionProvider {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let provider = VoiceTranscriptionProvider(rawValue: normalized) else {
            return .defaultProvider
        }
        return provider == .local ? .openAI : provider
    }
}

enum KeychainHelper {
    
    enum KeychainError: Error {
        case duplicateItem
        case itemNotFound
        case unexpectedStatus(Int32)
    }
    
    // File-backed secret store. Briglia CLI deliberately does NOT use the macOS
    // Keychain: a from-source CLI gets a new ad-hoc code identity on every
    // rebuild, so the Keychain would pop an authorization dialog for every
    // stored item after every update — and block forever in headless runs.
    // Secrets live in ~/.config/briglia/secrets.json with 0600 permissions, the
    // same mechanism Phase 2 uses on Linux. The KeychainHelper name and the
    // save/load/delete surface are kept so the ported Ada.app services are
    // untouched.
    private static let storeURL = StoragePaths.configRoot.appendingPathComponent("secrets.json")
    /// Absolute path of the secret store, for the file-tool rules in
    /// `HarnessSecretStore` (read masking, edit/write refusals).
    static var secretStorePath: String { storeURL.path }
    // Cross-process write lock. The store file itself is replaced atomically
    // on every write (new inode), so a lock must live on a stable sidecar.
    private static let lockURL = StoragePaths.configRoot.appendingPathComponent("secrets.lock")
    private static let lock = NSLock()

    // The cache mirrors ONE specific on-disk state, identified by
    // inode + mtime(ns) + size. secrets.json has more than one writer — the
    // daemon plus every short-lived `briglia setup-api`/wizard process — and a
    // per-process forever-cache silently reverted the other writer's keys on
    // the next save (field incident 2026-08-29: keys saved from the UT app
    // were at risk of dying with the daemon's next persona write, and the
    // daemon couldn't even see them until restart). Reads revalidate the
    // stamp; writes re-read the disk under the sidecar flock.
    private struct DiskStamp: Equatable {
        var inode: UInt64
        var mtimeSec: Int
        var mtimeNSec: Int
        var size: Int64
    }
    nonisolated(unsafe) private static var cache: [String: String]?
    nonisolated(unsafe) private static var cacheStamp: DiskStamp?

    static func save(key: String, value: String) throws {
        if let capture = SettingsCapture.current { try capture.write([key: value]); return }
        try mutate { $0[key] = value }
    }

    static func load(key: String) -> String? {
        if let capture = SettingsCapture.current { return capture.load(key) }
        lock.lock()
        defer { lock.unlock() }
        return storeLocked()[key]
    }

    /// The file's value, ignoring a settings capture's overlay (the phone
    /// app switch's per-process snapshot, `PhoneAppSwitch`).
    static func loadIgnoringCapture(key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storeLocked()[key]
    }

    /// One coherent file version for an operation's provider selection. Callers
    /// must never log or persist this in-memory snapshot. Atomic store replacement
    /// gives a complete old-or-new dictionary even across another process's write.
    static func loadSnapshot() -> [String: String] {
        if let capture = SettingsCapture.current { return capture.snapshot() }
        lock.lock()
        defer { lock.unlock() }
        return storeLocked()
    }

    static func delete(key: String) throws {
        if let capture = SettingsCapture.current { try capture.write([key: nil]); return }
        try mutate { $0.removeValue(forKey: key) }
    }

    /// Read-only health check used by the identity-migration probe: nil
    /// when the store is absent or decodes; otherwise the strict reader's
    /// diagnosis. Never writes, never caches.
    static func storeReadProblem() -> String? {
        lock.lock()
        defer { lock.unlock() }
        do { _ = try readDiskStrict(); return nil } catch {
            return (error as? StoreDamagedError)?.message ?? error.localizedDescription
        }
    }

    /// Apply several writes (nil value = delete) as ONE atomic file write.
    /// Multi-key state transitions (provider-profile activation) use this so
    /// a mid-sequence failure can't leave half the keys switched — the store
    /// either commits every change or none.
    static func saveBatch(_ changes: [String: String?]) throws {
        if let capture = SettingsCapture.current { try capture.write(changes); return }
        try mutate { store in
            for (key, value) in changes {
                if let value {
                    store[key] = value
                } else {
                    store.removeValue(forKey: key)
                }
            }
        }
    }

    /// Read-modify-write under the same in-process lock and cross-process
    /// flock as every other write: `change` sees the store as it is on disk
    /// right now and its edits commit as ONE atomic file write — or, when it
    /// throws, nothing is written. `change` must not call back into
    /// KeychainHelper (the in-process lock is not recursive).
    static func transaction(_ change: (inout [String: String]) throws -> Void) throws {
        try mutate(change)
    }

    /// Like `transaction`, but an unchanged dictionary is NOT written
    /// (no serialization, no atomic replace): a stale/duplicate/no-op
    /// decision really is "no write" at the storage boundary (Codex
    /// round 4). Returns whether it wrote.
    @discardableResult
    static func conditionalTransaction(_ change: (inout [String: String]) throws -> Void) throws -> Bool {
        var wrote = false
        try mutate(change, skipUnchanged: true, wrote: &wrote)
        return wrote
    }

    enum TryResult: Equatable {
        case wrote
        case unchanged
        /// The in-process lock or the cross-process flock was held: nothing
        /// read, nothing written; the caller retries later.
        case busy
    }

    /// Non-blocking transaction for automatic background work (the D10
    /// upgrade pass): one immediate attempt at the in-process lock and one
    /// `LOCK_NB` attempt at the sidecar flock; on contention it returns
    /// `.busy` without waiting, sleeping or holding anything (plan §13.7).
    static func tryTransaction(_ change: (inout [String: String]) throws -> Void) throws -> TryResult {
        if let capture = SettingsCapture.current {
            var wrote = false
            try capture.mutate(change, skipUnchanged: true, wrote: &wrote)
            return wrote ? .wrote : .unchanged
        }
        guard lock.try() else { return .busy }
        defer { lock.unlock() }
        try? PrivateStorage.ensureDirectory(StoragePaths.configRoot)
        let fd = open(lockURL.path, O_CREAT | O_WRONLY, 0o600)
        guard fd >= 0 else { throw KeychainError.unexpectedStatus(errno) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR { return .busy }
            throw KeychainError.unexpectedStatus(errno)
        }
        var store = try readDiskStrict().store
        let before = store
        try change(&store)
        guard store != before else { return .unchanged }
        try guardWrite(before: before, after: store)
        try writeLocked(store)
        notifyObserver(before: before, after: store)
        return .wrote
    }

    /// Run `body` (which exits the process) while holding the in-process lock
    /// and the cross-process secrets flock, so no secrets write of this or any
    /// other process is cut in half (MULTI_ASSISTANT_PLAN §6.1: a long-lived
    /// session closing itself when a barrier opens). Never returns.
    static func withSecretsLockForExit(_ body: () -> Never) -> Never {
        lock.lock()
        let fd = open(lockURL.path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        if fd >= 0 { _ = flock(fd, LOCK_EX) }
        body()
    }

    /// Non-blocking snapshot: nil when the in-process lock is held.
    static func tryLoadSnapshot() -> [String: String]? {
        if let capture = SettingsCapture.current { return capture.snapshot() }
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return storeLocked()
    }

    /// Selftest seam: every committed store write.
    nonisolated(unsafe) static var _testWriteCount = 0

    /// Selftest seam: hold the in-process store lock (call from a
    /// background thread) to exercise the non-blocking paths.
    static func _testHoldInProcessLock(seconds: Double) {
        lock.lock()
        Thread.sleep(forTimeInterval: seconds)
        lock.unlock()
    }

    /// Selftest seam: make the next committed writes fail (atomic-write
    /// failure injection); nothing reaches disk or the cache.
    nonisolated(unsafe) static var _testFailWrites = false

    private static func writeLocked(_ store: [String: String]) throws {
        if _testFailWrites { throw KeychainError.unexpectedStatus(EIO) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)
        try PrivateStorage.writeAtomically(data, to: storeURL, mode: 0o600)
        cache = store
        cacheStamp = statStore()
        _testWriteCount += 1
    }

    private static func mutate(_ change: (inout [String: String]) throws -> Void) throws {
        var wrote = false
        try mutate(change, skipUnchanged: false, wrote: &wrote)
    }

    private static func mutate(_ change: (inout [String: String]) throws -> Void, skipUnchanged: Bool, wrote: inout Bool) throws {
        // Preparing a settings change (KEYLESS_WEB_AND_LIVE_MENU plan B.4):
        // the write lands in the task's overlay, never on disk.
        if let capture = SettingsCapture.current {
            try capture.mutate(change, skipUnchanged: skipUnchanged, wrote: &wrote)
            return
        }
        // An email-provider change bumps the private-runtime lifecycle
        // generation (plan §7.8.1 step 10, review follow-up): an AgentMail
        // install staged for the old choice is then abandoned at its commit.
        // Registered first so it runs last, after both locks are released.
        var providerChanged = false
        defer { if providerChanged { RuntimeSelectionStore.bumpGeneration() } }
        lock.lock()
        defer { lock.unlock() }
        // Writes materialize the config root; reads never do (StoragePaths:
        // diagnostics must not create empty new roots that mask the
        // identity-migration detection).
        try? PrivateStorage.ensureDirectory(StoragePaths.configRoot)
        // Serialize against every OTHER Briglia process before deciding what the
        // store contains. Held across read-modify-write so two concurrent
        // writers can't both start from the same base and last-writer-wins.
        let fd = open(lockURL.path, O_CREAT | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw KeychainError.unexpectedStatus(errno)
        }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            throw KeychainError.unexpectedStatus(errno)
        }
        // Fresh read from DISK, never from the cache: the cache may predate
        // another process's write, and rewriting the whole file from a stale
        // snapshot is exactly the clobber this function must prevent.
        // STRICT read (Codex, 2026-08-29): only a genuinely absent file may
        // mean "empty store" — an unreadable or undecodable existing file
        // must fail the mutation and keep its bytes, or this write would
        // replace every stored secret with empty-plus-delta and report ok.
        var store = try readDiskStrict().store
        let before = store
        try change(&store)
        if skipUnchanged && store == before { return }
        // Disk write FIRST, cache second: if the write throws (read-only
        // config dir, full disk), in-memory reads must not pretend the value
        // was saved — that made `briglia setup` look successful and break only
        // after restart.
        // 0600 is applied to the temp file BEFORE the rename, so the store
        // never exists with a wider mode (PrivateStorage). The stamp is
        // taken still under flock, so it is ours.
        try guardWrite(before: before, after: store)
        try writeLocked(store)
        wrote = true
        providerChanged = before[emailCalendarProviderKey] != store[emailCalendarProviderKey]
        notifyObserver(before: before, after: store)
    }

    // MARK: - Settings writer support (KEYLESS_WEB_AND_LIVE_MENU plan B.4a, B.5)

    /// In-process write observer (the superseding observer, plan B.5): called
    /// after every successful store write with the keys whose value changed,
    /// while both store locks are still held, so it runs in write order and
    /// before the writer returns. Registered only by the settings owner.
    nonisolated(unsafe) static var writeObserver: ((Set<String>, [String: String]) -> Void)?

    /// In-process pre-write guard (the superseding guard, Codex R3-2):
    /// called inside both store locks right BEFORE a write with the keys
    /// whose value will change and the store as it will be; throwing
    /// refuses the write (nothing is written).
    nonisolated(unsafe) static var preWriteGuard: ((Set<String>, [String: String]) throws -> Void)?

    fileprivate static func guardWrite(before: [String: String], after: [String: String]) throws {
        if let guardHook = preWriteGuard {
            var changed = Set<String>()
            for (k, v) in after where before[k] != v { changed.insert(k) }
            for k in before.keys where after[k] == nil { changed.insert(k) }
            if !changed.isEmpty { try guardHook(changed, after) }
        }
        // Under the same secrets flock as the final upgrade authority read.
        // Revoke first, including across a crash between the two writes.
        if before[phoneAppEnabledKey] != after[phoneAppEnabledKey],
           PhoneAppSwitch.parse(after[phoneAppEnabledKey]) == false {
            try PhoneGrantEpoch.revoke()
        }
    }

    private static func notifyObserver(before: [String: String], after: [String: String]) {
        // The keep-awake choice saved by this process applies at once.
        if before[keepAwakeEnabledKey] != after[keepAwakeEnabledKey] {
            KeepAwake.settingChanged(toStored: after[keepAwakeEnabledKey])
        }
        guard let observer = writeObserver else { return }
        var changed = Set<String>()
        for (k, v) in after where before[k] != v { changed.insert(k) }
        for k in before.keys where after[k] == nil { changed.insert(k) }
        if !changed.isEmpty { observer(changed, after) }
    }

    /// The capability of the outer synchronous secrets-lock section
    /// (plan B.4a step 7): the current dictionary, read strictly from disk,
    /// and a non-reacquiring write. Valid only inside `withStoreLock`.
    final class StoreLockHolding {
        fileprivate(set) var store: [String: String]
        fileprivate var valid = true
        fileprivate(set) var wrote = false
        fileprivate init(store: [String: String]) { self.store = store }

        /// One atomic write of `store` with `change` applied (nil = delete).
        /// Unchanged → no write. Errors before the replacement mean nothing
        /// was written; `PrivateStorage.ReplacedButNotDurable` means the new
        /// contents are visible but durability is unconfirmed.
        func mutateHolding(_ change: [String: String?]) throws {
            precondition(valid, "StoreLockHolding used outside its section")
            var next = store
            for (k, v) in change { if let v { next[k] = v } else { next.removeValue(forKey: k) } }
            guard next != store else { return }
            let before = store
            try KeychainHelper.guardWrite(before: before, after: next)
            do {
                try KeychainHelper.writeLockedPhased(next)
            } catch let replaced as PrivateStorage.ReplacedButNotDurable {
                store = next; wrote = true
                KeychainHelper.notifyObserver(before: before, after: next)
                throw replaced
            }
            store = next
            wrote = true
            KeychainHelper.notifyObserver(before: before, after: next)
        }
    }

    /// Runs `body` with the in-process lock and the cross-process flock held
    /// and the store read strictly from disk. `body` must not await and must
    /// not call back into the public KeychainHelper API (not reentrant).
    static func withStoreLock<T>(_ body: (StoreLockHolding) throws -> T) throws -> T {
        var providerChanged = false
        defer { if providerChanged { RuntimeSelectionStore.bumpGeneration() } }
        lock.lock()
        defer { lock.unlock() }
        try? PrivateStorage.ensureDirectory(StoragePaths.configRoot)
        let fd = open(lockURL.path, O_CREAT | O_WRONLY, 0o600)
        guard fd >= 0 else { throw KeychainError.unexpectedStatus(errno) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw KeychainError.unexpectedStatus(errno) }
        let holding = StoreLockHolding(store: try readDiskStrict().store)
        let before = holding.store
        defer {
            holding.valid = false
            providerChanged = before[emailCalendarProviderKey] != holding.store[emailCalendarProviderKey]
        }
        return try body(holding)
    }

    /// The strict on-disk store (for preparing a settings change): absent →
    /// empty; unreadable or undecodable → throws.
    static func strictSnapshot() throws -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return try readDiskStrict().store
    }

    private static func writeLockedPhased(_ store: [String: String]) throws {
        if _testFailWrites { throw KeychainError.unexpectedStatus(EIO) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)
        do {
            try PrivateStorage.writeAtomicallyPhased(data, to: storeURL, mode: 0o600)
        } catch let replaced as PrivateStorage.ReplacedButNotDurable {
            cache = store; cacheStamp = statStore(); _testWriteCount += 1
            throw replaced
        }
        cache = store
        cacheStamp = statStore()
        _testWriteCount += 1
    }

    /// A cheap identity of the on-disk store (inode, mtime, size), for the
    /// live-configuration stamp check (plan B.7). nil = absent.
    static func diskStampToken() -> String? {
        guard let s = statStore() else { return nil }
        return "\(s.inode):\(s.mtimeSec).\(s.mtimeNSec):\(s.size)"
    }

    /// Selftests only: the lenient read finds nothing (as when the file
    /// could not be read at that moment).
    nonisolated(unsafe) static var _testLenientReadEmpty = false

    private static func storeLocked() -> [String: String] {
        // (Development builds only: a release build never takes this.)
        if _testLenientReadEmpty, adaCLIVersion.hasSuffix("-dev") { return [:] }
        // Cache hit only while the file on disk is byte-for-byte the state
        // this cache was built from (nil == nil covers a still-absent file).
        if let cache, cacheStamp == statStore() { return cache }
        let fresh = readDisk()
        cache = fresh.store
        cacheStamp = fresh.stamp
        return fresh.store
    }

    /// Stamp BEFORE content: if a writer replaces the file between the two,
    /// we pair new content with an old stamp and merely re-read next time —
    /// the reverse order could pin stale content under a fresh stamp.
    ///
    /// Lenient variant, READS ONLY: a damaged store degrades to an empty
    /// view (keys look unset), which cannot destroy data. Writes must use
    /// readDiskStrict() instead.
    private static func readDisk() -> (store: [String: String], stamp: DiskStamp?) {
        let stamp = statStore()
        let loaded = (try? Data(contentsOf: storeURL))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        return (loaded, stamp)
    }

    struct StoreDamagedError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Strict variant for mutations: absent file → empty store; an EXISTING
    /// file that cannot be read or decoded throws, so the caller's write
    /// never replaces real (possibly recoverable) secrets with emptiness.
    private static func readDiskStrict() throws -> (store: [String: String], stamp: DiskStamp?) {
        guard let stamp = statStore() else { return ([:], nil) }
        let data: Data
        do {
            data = try Data(contentsOf: storeURL)
        } catch {
            throw StoreDamagedError(message:
                "secrets store exists but cannot be read (\(storeURL.path): "
                + "\(error.localizedDescription)) — refusing to overwrite it; "
                + "fix its permissions and retry")
        }
        do {
            return (try JSONDecoder().decode([String: String].self, from: data), stamp)
        } catch {
            throw StoreDamagedError(message:
                "secrets store is not valid JSON (\(storeURL.path)) — refusing "
                + "to overwrite it; repair or move the file aside and retry")
        }
    }

    private static func statStore() -> DiskStamp? {
        var st = stat()
        guard stat(storeURL.path, &st) == 0 else { return nil }
        #if os(Linux)
        return DiskStamp(inode: UInt64(st.st_ino),
                         mtimeSec: Int(st.st_mtim.tv_sec),
                         mtimeNSec: Int(st.st_mtim.tv_nsec),
                         size: Int64(st.st_size))
        #else
        return DiskStamp(inode: UInt64(st.st_ino),
                         mtimeSec: Int(st.st_mtimespec.tv_sec),
                         mtimeNSec: Int(st.st_mtimespec.tv_nsec),
                         size: Int64(st.st_size))
        #endif
    }
}

// MARK: - Credential Keys
extension KeychainHelper {
    static let defaultGeminiImageModel = ""
    static let defaultGeminiImageInputCostPerMillionTokensUSD = "2"
    static let defaultGeminiImageOutputTextCostPerMillionTokensUSD = "12"
    static let defaultGeminiImageOutputImageCostPerMillionTokensUSD = "120"
    static let defaultImageGenerationProvider = "gemini"
    static let defaultOpenAIImageModel = "gpt-image-2.5-flare"
    static let defaultOpenAIImagePreciseModel = "gpt-image-2.5-sunburst"
    /// Used only when OpenAI refuses a GPT Image 2.5 model because the
    /// organisation is not verified; never configurable, never a default.
    static let fallbackOpenAIImageModel = "gpt-image-2"
    static let defaultOpenAIImageQuality = "auto"
    static let defaultOpenAIImageOutputFormat = "png"
    static let defaultOpenAIImageModeration = "auto"

    static let telegramBotTokenKey = "telegram_bot_token"
    /// The assistant's private key of the phone link (experimental phone
    /// channel, plan §4.1): lower-case hex. Whoever holds it can read and
    /// impersonate the channel, as with the bot token. Written only when a
    /// first pairing offer is made, with the phone app switched on.
    static let phoneLinkKeyKey = "phone_link_key"
    static let telegramChatIdKey = "telegram_chat_id"
    /// The receipt of a pairing session (`setup-api telegram-pair`): the
    /// operation id of the attempt that saved the bot and the chat, written
    /// in the same batch as they are. Not a secret.
    static let telegramPairOperationKey = "telegram_pair_operation"
    /// The bot's @username as last seen by getMe (display only; several
    /// assistants: the menu's Assistants cards and `/status`).
    static let telegramBotUsernameKey = "telegram_bot_username"
    /// Set by `/newassistant` (MULTI_ASSISTANT_PLAN §28.4): the new
    /// assistant says hello in its own chat at its first start, then clears it.
    static let assistantGreetingPendingKey = "assistant_greeting_pending"
    /// Retired with the WhatsApp bridge (2026-10-24): read and deleted only by
    /// RetiredIntegrations' one-time migration.
    static let retiredWhatsappOwnerPhoneKey = "whatsapp_owner_phone"
    static let openRouterApiKeyKey = "openrouter_api_key"
    
    // Web Search Tool Keys
    static let serperApiKeyKey = "serper_api_key"
    static let jinaApiKeyKey = "jina_api_key"
    /// Free (keyless) web search switch: "true" / "false"; absent = the
    /// build default (KeylessSearchSwitch). A search switch only: page
    /// reading without a Jina key is unaffected.
    static let keylessSearchKey = "ada.web.keylessSearch"
    /// The phone app switch: "true" / "false"; absent = the build default
    /// (ON). Read once per process (`PhoneAppSwitch`).
    static let phoneAppEnabledKey = "ada.phoneApp.enabled"
    /// "Keep this computer awake while Briglia runs": "true" / "false";
    /// absent = on. Followed while running (`KeepAwake.follow`).
    static let keepAwakeEnabledKey = "ada.keepAwake.enabled"

    // Low-balance warning thresholds (BalanceMonitor). Empty/unset → built-in
    // defaults ($5 / 200 credits / 1M tokens, settled 2026-07-07).
    static let balanceThresholdOpenRouterUSDKey = "balance_threshold_openrouter_usd"
    static let balanceThresholdSerperCreditsKey = "balance_threshold_serper_credits"
    static let balanceThresholdJinaTokensKey = "balance_threshold_jina_tokens"
    
    // Retired with the gws provider (2026-10-24): Briglia's own copy of the
    // user-provided Google OAuth client. Only deleted (one-time migration,
    // /deleteuserdata); never read for use. gws's own files are never touched.
    static let retiredGwsOAuthClientIDKey = "gws_oauth_client_id"
    static let retiredGwsOAuthClientSecretKey = "gws_oauth_client_secret"

    // Email/calendar provider selection: "none" (default) or "agentmail"
    // (a stored "gws" from before 2026-10-24 reads as "none").
    // Read through EmailCalendarProvider.current — never directly.
    static let emailCalendarProviderKey = "email_calendar_provider"
    // AgentMail: dedicated agent inbox (api.agentmail.to). The inbox address
    // is captured at wizard time from the live key probe so prompt text can
    // name it without a network call.
    static let agentMailApiKeyKey = "agentmail_api_key"
    static let agentMailInboxAddressKey = "agentmail_inbox_address"

    // Google Gemini API Key
    static let geminiApiKeyKey = "gemini_api_key"
    static let imageGenerationProviderKey = "image_generation_provider"
    static let geminiImageModelKey = "gemini_image_model"
    static let geminiImageInputCostPerMillionTokensUSDKey = "gemini_image_input_cost_per_million_tokens_usd"
    static let geminiImageOutputTextCostPerMillionTokensUSDKey = "gemini_image_output_text_cost_per_million_tokens_usd"
    static let geminiImageOutputImageCostPerMillionTokensUSDKey = "gemini_image_output_image_cost_per_million_tokens_usd"
    static let openAIImageApiKeyKey = "openai_image_api_key"
    static let openAIImageModelKey = "openai_image_model"
    static let openAIImagePreciseModelKey = "openai_image_precise_model"
    static let openAIImageQualityKey = "openai_image_quality"
    static let openAIImageOutputFormatKey = "openai_image_output_format"
    static let openAIImageModerationKey = "openai_image_moderation"
    
    // Persona Settings Keys
    static let assistantNameKey = "assistant_name"
    static let userNameKey = "user_name"
    static let userContextKey = "user_context"
    static let structuredUserContextKey = "structured_user_context"
    
    // Model Settings
    static let openRouterModelKey = "openrouter_model"
    static let openRouterWebSearchModelKey = "openrouter_websearch_model"
    // GPT-6 Luna (2026-09-23, was GPT-5.6 Luna): $0.10/$0.50 per M tokens,
    // half of 5.6 Luna, 1M context, served by the OpenAI API, OpenRouter and
    // the ChatGPT subscription. Effort comes from openrouter_reasoning_effort
    // (defaults to high). Since 2026-09-25 the Web researcher and the legacy
    // loop's agent rounds run the MAIN model instead; this default (and the
    // openrouter_websearch_model setting) now only picks the legacy loop's
    // model in harnesses without a service and the backend resolver's
    // fallback; page extraction has its own pins (ORModel).
    static let defaultWebSearchModel = "openai/gpt-6-luna"
    static let openRouterProvidersKey = "openrouter_providers"
    static let openRouterReasoningEffortKey = "openrouter_reasoning_effort"
    // Dedicated key slots for the alternative web-search backends (see
    // WebSearchBackend). Empty today: the resolver in WebOrchestrator falls
    // back to keys the user already provided for other features.
    static let webSearchOpenAIApiKeyKey = "web_search_openai_api_key"
    static let webSearchOpenCodeApiKeyKey = "web_search_opencode_api_key"
    /// One-shot gate for the pre-v0.1.28 reasoning-provenance migration —
    /// see OpenRouterService.legacyMigrationPermitted.
    static let legacyReasoningMigrationDoneKey = "legacy_reasoning_migration_done"
    static let openRouterToolSpendLimitPerTurnUSDKey = "openrouter_tool_spend_limit_per_turn_usd"
    static let openRouterToolSpendLimitDailyUSDKey = "openrouter_tool_spend_limit_daily_usd"
    static let openRouterToolSpendLimitMonthlyUSDKey = "openrouter_tool_spend_limit_monthly_usd"

    // Voice Transcription Settings
    static let voiceTranscriptionProviderKey = "voice_transcription_provider"
    static let openAITranscriptionApiKeyKey = "openai_transcription_api_key"
    
    // LLM Provider Selection
    static let llmProviderKey = "llm_provider"  // "openrouter", "lmstudio", or "openai_compatible"
    static let lmStudioBaseURLKey = "lmstudio_base_url"
    static let lmStudioModelKey = "lmstudio_model"
    static let defaultLMStudioBaseURL = "http://localhost:1234/v1"
    static let lmStudioDescriptionModelKey = "lmstudio_description_model"
    static let lmStudioDescriptionBaseURLKey = "lmstudio_description_base_url"

    // OpenAI-Compatible Provider (remote endpoint + API key; behaves like Local for the main model)
    static let openAICompatibleBaseURLKey = "openai_compatible_base_url"
    static let openAICompatibleModelKey = "openai_compatible_model"
    static let openAICompatibleApiKeyKey = "openai_compatible_api_key"
    static let openAICompatibleReasoningEffortKey = "openai_compatible_reasoning_effort"

    // Text-Only Model Settings
    static let textOnlyModelEnabledKey = "text_only_model_enabled"  // "true" or absent
    static let visionPreprocessorModelKey = "vision_preprocessor_model"
    static let visionPreprocessorProviderKey = "vision_preprocessor_provider"
    static let visionPreprocessorBackendKey = "vision_preprocessor_backend"  // "openai" (default when an OpenAI key exists) or "openrouter"
    static let visionPreprocessorReasoningEffortKey = "vision_preprocessor_reasoning_effort"
    // GPT-6 Luna (2026-09-23, was GPT-5.6 Luna): verified to OCR correctly on
    // the OpenAI key and with zdr-only OpenRouter routing (lands on Azure's
    // ZDR endpoint; OpenAI first-party is not ZDR-eligible).
    static let defaultVisionPreprocessorModel = "openai/gpt-6-luna"

    // Archive Settings
    static let archiveChunkSizeKey = "archive_chunk_size"

    // Context Budget Settings (tool interaction pruning)
    static let maxContextTokensKey = "max_context_tokens"
    static let targetContextTokensKey = "target_context_tokens"

    // Subagent per-turn context budget (prompt_tokens ceiling during a single run)
    static let subagentTurnTokenBudgetKey = "subagent_turn_token_budget"
    static let defaultSubagentTurnTokenBudget = 250000
}

// MARK: - User-defined Service Keys

/// A user-defined API key for an external service (Vercel, Supabase, etc.).
///
/// - `label`: the user-friendly name they typed ("Vercel Token", "Supabase", …).
/// - `name`:  normalized internal key derived from label at creation time
///            ("VERCEL_TOKEN", "SUPABASE"). Used for Keychain storage and fallback
///            global env vars (`BRIGLIA_KEY_VERCEL_TOKEN`).
/// - `description`: optional extra context.
struct ServiceKey: Identifiable, Equatable, Codable {
    var id: String { name }
    let name: String        // normalized key, e.g. "VERCEL_TOKEN"
    let label: String       // user-friendly name, e.g. "Vercel Token"
    var description: String // optional description

    init(name: String, label: String, description: String) {
        self.name = name
        self.label = label
        self.description = description
    }

    // Backward-compatible decoding: keys saved before the `label` field
    // was added only have `name` + `description`. Fall back to `name`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? name
        description = try container.decode(String.self, forKey: .description)
    }

    /// Derive a safe env-var-style key from an arbitrary user label.
    static func normalizeName(from label: String) -> String {
        label
            .uppercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
            .unicodeScalars.filter { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 48 && $0.value <= 57) || $0.value == 95 }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }
}

extension KeychainHelper {
    static let serviceKeyEnvironmentPrefix = "BRIGLIA_KEY_"

    // The legacy "ada." UserDefaults name is deliberate: the key is internal,
    // never user-visible, and survived the Ada→Briglia migration untouched.
    // Renaming it would need a two-process verification protocol for no
    // user-visible gain (hardening plan 2026-09, §H8.3).
    static let serviceKeysMetadataDefaultsKey = "ada.service_keys_metadata"
    static let serviceKeyPrefix = "servicekey_"

    static func serviceKeyEnvironmentName(for name: String) -> String {
        serviceKeyEnvironmentPrefix + name
    }

    /// Load the list of registered service keys (metadata only, no secrets).
    static func loadServiceKeys() -> [ServiceKey] {
        guard let data = Prefs.store.data(forKey: serviceKeysMetadataDefaultsKey),
              let keys = try? JSONDecoder().decode([ServiceKey].self, from: data) else {
            return []
        }
        return keys
    }

    /// Persist the metadata list (names + descriptions) to UserDefaults.
    static func saveServiceKeys(_ keys: [ServiceKey]) {
        guard let data = try? JSONEncoder().encode(keys) else { return }
        Prefs.store.set(data, forKey: serviceKeysMetadataDefaultsKey)
    }

    /// Read a service key's secret value from the Keychain.
    static func loadServiceKeyValue(name: String) -> String? {
        load(key: serviceKeyPrefix + name)
    }

    /// Store a service key's secret value in the Keychain.
    static func saveServiceKeyValue(name: String, value: String) throws {
        try save(key: serviceKeyPrefix + name, value: value)
    }

    /// Delete a service key's secret from the Keychain.
    static func deleteServiceKeyValue(name: String) {
        try? delete(key: serviceKeyPrefix + name)
    }

    /// Returns all service keys as a dictionary:
    /// `["BRIGLIA_KEY_VERCEL_TOKEN": "sk-...", ...]`.
    /// NOT injected into subprocess environments (only per-command
    /// `service_key_env` mappings are) — this seeds the SecretRedactor so
    /// every stored secret gets scrubbed from tool output.
    static func serviceKeyEnvironment() -> [String: String] {
        var env: [String: String] = [:]
        for key in loadServiceKeys() {
            if let value = loadServiceKeyValue(name: key.name), !value.isEmpty {
                env[serviceKeyEnvironmentName(for: key.name)] = value
            }
        }
        return env
    }

    /// Resolve a per-command `service_key_env` mapping.
    ///
    /// Input:  `{"VERCEL_TOKEN": "Vercel Token"}` — maps desired env-var name
    ///         to the friendly label the user gave the key.
    /// Output: `{"VERCEL_TOKEN": "sk-real-secret-..."}` — resolved secrets.
    ///
    /// Unrecognised labels are silently skipped (the agent gets an error in
    /// the tool result via BashTools).
    static func resolveServiceKeyEnv(_ mapping: [String: String]) -> (resolved: [String: String], missing: [String]) {
        let allKeys = loadServiceKeys()
        var resolved: [String: String] = [:]
        var missing: [String] = []
        for (envVar, label) in mapping {
            // Match by label (case-insensitive) first, fall back to internal name.
            let match = allKeys.first { $0.label.lowercased() == label.lowercased() }
                     ?? allKeys.first { $0.name.lowercased() == label.lowercased() }
            if let key = match, let value = loadServiceKeyValue(name: key.name), !value.isEmpty {
                resolved[envVar] = value
            } else {
                missing.append(label)
            }
        }
        return (resolved, missing)
    }

    /// Seed environment for SecretRedactor: label → secret value for every
    /// stored credential tagged `.redact` in `CredentialCatalog` — the service
    /// keys (as BRIGLIA_KEY_<NAME>) and the Telegram bot token. Values shorter
    /// than `HarnessSecretStore.minimumSecretLength` are skipped (they would
    /// match ordinary text) and a value stored under two labels is emitted
    /// once. The provider, search, image, transcription and AgentMail keys are
    /// deliberately NOT here (owner decision, 2026-09-02): the redactor is
    /// hygiene against accidental echo of the token, not a boundary against
    /// the model. NOT an injection map — redaction only.
    static func redactionEnvironment() -> [String: String] {
        var candidates = serviceKeyEnvironment()
        candidates.merge(CredentialCatalog.subscriptionRedactionValues()) { _, oauth in oauth }
        for key in CredentialCatalog.redactedKeys {
            if let value = load(key: key), !value.isEmpty {
                candidates[key] = value
            }
        }
        var seen = Set<String>()
        var env: [String: String] = [:]
        for (label, value) in candidates.sorted(by: { $0.key < $1.key }) {
            guard value.count >= HarnessSecretStore.minimumSecretLength,
                  !seen.contains(value) else { continue }
            seen.insert(value)
            env[label] = value
        }
        return env
    }

    /// All secret values currently stored, for redaction purposes.
    static func allServiceKeySecrets() -> [String: String] {
        var secrets: [String: String] = [:]
        for key in loadServiceKeys() {
            if let value = loadServiceKeyValue(name: key.name), !value.isEmpty {
                secrets[key.name] = value
            }
        }
        return secrets
    }
}

// MARK: - OpenRouter Spend Ledger (UserDefaults-backed)
extension KeychainHelper {
    static let openRouterSpendLedgerDefaultsKey = "openrouter_spend_ledger_v1"
    private static let openRouterSpendLedgerRetentionDays = 500
    static let openRouterSpendLimitBoostDefaultsKey = "openrouter_spend_limit_boost_v1"
    private static let openRouterSpendLimitBoostRetentionMonths = 24

    private struct OpenRouterSpendLedger: Codable {
        var byDay: [String: Double]
    }

    private struct OpenRouterSpendLimitBoostLedger: Codable {
        var dailyByDay: [String: Double]
        var monthlyByMonth: [String: Double]
    }

    static func recordOpenRouterSpend(_ amountUSD: Double, at date: Date = Date()) {
        guard amountUSD.isFinite, amountUSD > 0 else { return }
        var ledger = loadOpenRouterSpendLedger()
        pruneOldSpendEntries(&ledger, referenceDate: date)
        let key = dayKey(for: date)
        ledger.byDay[key, default: 0] += amountUSD
        saveOpenRouterSpendLedger(ledger)
    }

    static func openRouterSpendSnapshot(referenceDate: Date = Date()) -> (today: Double, month: Double) {
        var ledger = loadOpenRouterSpendLedger()
        pruneOldSpendEntries(&ledger, referenceDate: referenceDate)
        saveOpenRouterSpendLedger(ledger)

        let todayKey = dayKey(for: referenceDate)
        let monthPrefix = monthPrefixKey(for: referenceDate)

        let today = ledger.byDay[todayKey] ?? 0
        let month = ledger.byDay
            .filter { $0.key.hasPrefix(monthPrefix) }
            .reduce(0) { $0 + $1.value }

        return (today: max(0, today), month: max(0, month))
    }

    static func addOpenRouterSpendLimitIncrease(
        _ amountUSD: Double,
        applyToDaily: Bool,
        applyToMonthly: Bool,
        at date: Date = Date()
    ) {
        guard amountUSD.isFinite,
              amountUSD > 0,
              applyToDaily || applyToMonthly else { return }

        var ledger = loadOpenRouterSpendLimitBoostLedger()
        pruneOldSpendLimitBoostEntries(&ledger, referenceDate: date)

        if applyToDaily {
            let key = dayKey(for: date)
            ledger.dailyByDay[key, default: 0] += amountUSD
        }

        if applyToMonthly {
            let key = monthKey(for: date)
            ledger.monthlyByMonth[key, default: 0] += amountUSD
        }

        saveOpenRouterSpendLimitBoostLedger(ledger)
    }

    static func openRouterSpendLimitIncreaseSnapshot(referenceDate: Date = Date()) -> (daily: Double, monthly: Double) {
        var ledger = loadOpenRouterSpendLimitBoostLedger()
        pruneOldSpendLimitBoostEntries(&ledger, referenceDate: referenceDate)
        saveOpenRouterSpendLimitBoostLedger(ledger)

        let daily = ledger.dailyByDay[dayKey(for: referenceDate)] ?? 0
        let monthly = ledger.monthlyByMonth[monthKey(for: referenceDate)] ?? 0

        return (daily: max(0, daily), monthly: max(0, monthly))
    }

    private static func loadOpenRouterSpendLedger() -> OpenRouterSpendLedger {
        guard let data = Prefs.store.data(forKey: openRouterSpendLedgerDefaultsKey),
              let ledger = try? JSONDecoder().decode(OpenRouterSpendLedger.self, from: data) else {
            return OpenRouterSpendLedger(byDay: [:])
        }
        return ledger
    }

    private static func saveOpenRouterSpendLedger(_ ledger: OpenRouterSpendLedger) {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        Prefs.store.set(data, forKey: openRouterSpendLedgerDefaultsKey)
    }

    private static func loadOpenRouterSpendLimitBoostLedger() -> OpenRouterSpendLimitBoostLedger {
        guard let data = Prefs.store.data(forKey: openRouterSpendLimitBoostDefaultsKey),
              let ledger = try? JSONDecoder().decode(OpenRouterSpendLimitBoostLedger.self, from: data) else {
            return OpenRouterSpendLimitBoostLedger(dailyByDay: [:], monthlyByMonth: [:])
        }
        return ledger
    }

    private static func saveOpenRouterSpendLimitBoostLedger(_ ledger: OpenRouterSpendLimitBoostLedger) {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        Prefs.store.set(data, forKey: openRouterSpendLimitBoostDefaultsKey)
    }

    private static func pruneOldSpendEntries(_ ledger: inout OpenRouterSpendLedger, referenceDate: Date) {
        guard !ledger.byDay.isEmpty else { return }

        let calendar = Calendar.current
        let cutoffDate = calendar.date(byAdding: .day, value: -openRouterSpendLedgerRetentionDays, to: referenceDate) ?? referenceDate
        let cutoffKey = dayKey(for: cutoffDate)

        ledger.byDay = ledger.byDay.filter { day, value in
            day >= cutoffKey && value.isFinite && value > 0
        }
    }

    private static func pruneOldSpendLimitBoostEntries(_ ledger: inout OpenRouterSpendLimitBoostLedger, referenceDate: Date) {
        let calendar = Calendar.current

        if !ledger.dailyByDay.isEmpty {
            let dailyCutoffDate = calendar.date(byAdding: .day, value: -openRouterSpendLedgerRetentionDays, to: referenceDate) ?? referenceDate
            let dailyCutoffKey = dayKey(for: dailyCutoffDate)
            ledger.dailyByDay = ledger.dailyByDay.filter { day, value in
                day >= dailyCutoffKey && value.isFinite && value > 0
            }
        }

        if !ledger.monthlyByMonth.isEmpty {
            let monthlyCutoffDate = calendar.date(byAdding: .month, value: -openRouterSpendLimitBoostRetentionMonths, to: referenceDate) ?? referenceDate
            let monthlyCutoffKey = monthKey(for: monthlyCutoffDate)
            ledger.monthlyByMonth = ledger.monthlyByMonth.filter { month, value in
                month >= monthlyCutoffKey && value.isFinite && value > 0
            }
        }
    }

    private static func dayKey(for date: Date) -> String {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func monthPrefixKey(for date: Date) -> String {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        return String(format: "%04d-%02d-", year, month)
    }

    private static func monthKey(for date: Date) -> String {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        return String(format: "%04d-%02d", year, month)
    }
}
