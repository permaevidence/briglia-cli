import Foundation

// MARK: - The running assistant's side of the pack owner (plan §6.4–§6.7, §7.3)

/// Socket requests (`pack_request`, `pack_status`, `pack_invalidate`) from
/// launchers, `briglia-toolchain`, the terminal install and setup-api.
enum PackOwnerSocket {
    /// A request handed to another thread (JSON values only).
    struct Request: @unchecked Sendable { var type: String; var object: [String: Any] }

    static func handle(_ type: String, _ o: [String: Any], owner: PackOwner = .shared) -> [String: Any] {
        let pack = (o["pack"] as? String) ?? ""
        // M2b: a launcher found the user's Python environment on an older
        // python generation; it is rebuilt in the background.
        if type == "python_env_rebuild" {
            return ["state": PythonUserEnv.rebuildInBackground(table: owner.table) ? "rebuilding" : "ok"]
        }
        if type == "pack_invalidate" || type == "pack_cancel" {
            guard pack.isEmpty || PackPin.validID(pack) else { return ["state": "failed", "pack": pack, "error": "pack IDs only"] }
            var out: [String: Any] = ["state": "ok", "pack": pack]
            // `remove` first cancels the owner's jobs for the pack (and for
            // packs that need it), so none starts a supervisor afterwards.
            if type == "pack_cancel", !pack.isEmpty {
                let r = owner.cancelAndWait(pack)
                out["cancelled"] = r.cancelled
                out["ended"] = r.ended
            }
            owner.invalidate(pack.isEmpty ? nil : pack)
            // A repair or removal elsewhere changes what this process
            // selects: its pinned/ record follows (round-1 review, R4).
            owner.recordSelections()
            return out
        }
        guard PackPin.validID(pack) else {
            return PackOwner.Answer(state: .failed, pack: pack,
                                    report: .make(pack, step: .dependency, cause: .store_error, details: ["reason": "pack IDs only"])).json
        }
        if type == "pack_status" {
            // Release binding applies to status too (R6): another release's
            // `ready` is not this asker's install.
            if let pins = o["pins"] as? String, pins != owner.table.digest {
                return owner.request(pack, pins: pins, origin: .explicit).json      // answers release_mismatch, starts nothing
            }
            return owner.status(pack).json
        }
        let origin = PackOwner.Origin(rawValue: (o["origin"] as? String) ?? "explicit") ?? .explicit
        return owner.request(pack, pins: (o["pins"] as? String) ?? "", origin: origin,
                             retryRefusal: (o["retry_refusal"] as? Bool) == true).json
    }
}

enum PackOwnerStartup {
    /// Once per assistant start: launchers, placeholders and hints of this
    /// binary; refusal notices routed to the owner; the selection record.
    @MainActor
    static func run(manager: ConversationManager, log: @escaping @Sendable (String) -> Void) {
        // The owner notice queue serves every platform: on macOS the
        // official-app installer's chat line and refusal notices use it
        // too (plan §30.9), also where this binary carries no packs.
        let outbox = PackNoticeOutbox.shared
        outbox.sender = { [weak manager] text in await manager?.sendAmbientOnce(text) ?? false }
        outbox.deliver()
        #if os(macOS)
        MacAppStatus.register()
        #else
        HTMLPDFStatus.register()             // HTML→PDF engine and Browse (plan §31.8)
        #endif
        OfficeStatus.register()     // Office conversion (plan §32.5)
        // §6.7 (M3): a skipped git checkpoint (no Apple developer tools) is
        // noted once in /status.
        PackStatusHooks.register(.init(id: "git-checkpoints", statusLines: { GitCheckpointTracker.statusLines() }, doctorLines: { [] }))
        guard PackPlatform.current != nil else { return }      // Ubuntu Touch: inert
        PackOwner.shared.launcherContext = { PackLaunchers.liveContext() }
        PackOwner.shared.refusalSink = { text in outbox.enqueue(text) }
        PythonUserEnv.noticeSink = { text in outbox.enqueue(text) }
        // Everything that touches the disk runs off the main actor: on a
        // loaded Linux host the launcher sync alone held the main actor for
        // tens of milliseconds right as the prompt appeared, and a command
        // read meanwhile (`/upgrade`) was answered before startup's own
        // main-actor work (archive recovery) could settle.
        // An agent shell started meanwhile waits for the launchers
        // (BashTools.buildProcess → waitForStartupLaunchers).
        startLauncherSync(sync: {
            let r = PackLaunchers.sync(PackLaunchers.liveContext())
            PackOwner.shared.invalidate()
            PackOwner.shared.recordSelections()
            return r
        }) { r in
            if !r.written.isEmpty || !r.removed.isEmpty {
                log("tool launchers: \(r.written.count) written, \(r.removed.count) removed")
            }
            for why in r.refused { log("tool launcher left alone: \(why)") }
            outbox.deliver()
            // §4.2: a python pack completed while this assistant was stopped
            // (a terminal install) retires the venv here.
            let retired = PythonPack.retireLegacyIfPackReady(PackOwner.shared.table)
            if retired == .retired { log("python: the venv of earlier releases is retired (kept until `briglia-toolchain remove python --old`)") }
            for pack in convergeSetupLayer(owner: .shared) { log("tool packs: installing \(pack) in the background") }
            // M2b: the user's Python environment follows a new python
            // generation (reinstalling the user's packages), in the background.
            if PythonUserEnv.rebuildInBackground(table: PackOwner.shared.table) { log("python: moving your Python environment to the new Python") }
        }
    }

    /// Runs `sync` (the launcher sync) on a background queue, then `rest`
    /// there too; agent shells wait for `sync` (waitForStartupLaunchers).
    static func startLauncherSync(sync: @escaping @Sendable () -> PackLaunchers.SyncResult,
                                  rest: @escaping @Sendable (PackLaunchers.SyncResult) -> Void) {
        launchersStarted()
        DispatchQueue.global(qos: .utility).async {
            let r: PackLaunchers.SyncResult
            do {
                defer { launchersFinished() }
                if launcherSyncDelayForTesting > 0 { Thread.sleep(forTimeInterval: launcherSyncDelayForTesting) }
                r = sync()
            }
            rest(r)
        }
    }
    /// Selftests: holds the startup sync back (a slow disk).
    nonisolated(unsafe) static var launcherSyncDelayForTesting: TimeInterval = 0

    /// Startup's launcher sync (with the owner's invalidate and selection
    /// record) is in flight. Agent shells wait for it, so a tool call at
    /// prompt+0 finds this binary's launchers on its PATH.
    private static let launcherGroup = DispatchGroup()
    /// Selftests: whether the last startup sync ran on the main thread.
    nonisolated(unsafe) static var launchersSyncedOnMainForTesting: Bool?
    private static func launchersStarted() { launcherGroup.enter() }
    private static func launchersFinished() {
        launchersSyncedOnMainForTesting = Thread.isMainThread
        launcherGroup.leave()
    }
    /// Blocks (bounded) until startup's launcher sync ended; true when it did
    /// (or none is running). Agent shells call it before they start.
    @discardableResult
    static func waitForStartupLaunchers(seconds: Double = 30) -> Bool {
        launcherGroup.wait(timeout: .now() + seconds) == .success
    }

    /// §5.3, §9 item 2: the setup-layer packs this profile is missing are
    /// requested in the background (constrained networks wait; nothing is
    /// waited for). Only for a profile that set the tools up before (marker
    /// or a venv of earlier releases), and in development builds only when
    /// `BRIGLIA_RUNTIME_STARTUP_PACKS=1` (tests never download by accident).
    @discardableResult
    static func convergeSetupLayer(owner: PackOwner, environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard let platform = owner.table.platform else { return [] }
        if PackSeams.isDev, environment["BRIGLIA_RUNTIME_STARTUP_PACKS"] != "1" { return [] }
        guard PythonPack.setupLayerWanted() else { return [] }
        // A profile wanted through its venv of earlier releases keeps wanting
        // the layer after that venv is removed (M2 round 1, R4).
        PythonPack.markSetupLayerWanted()
        var started: [String] = []
        // Layer 1 (`infra`, the Mac ffmpeg pack, M3) converges like the setup layer.
        for pin in owner.table.pins where (pin.layer == "setup" || pin.layer == "infra") && pin.platform(platform)?.provider == .private {
            switch owner.readiness(pin.id) {
            case .ready(let sel, _) where !sel.viaPrevious: continue       // its own pin: nothing to do
            case .ready, .notInstalled: break                              // a previous pin serves meanwhile, or none
            default: continue                                              // refused, damaged, …: reported where used
            }
            let a = owner.request(pin.id, pins: owner.table.digest, origin: .background)
            if a.state == .installing { started.append(pin.id) }
        }
        return started
    }
}

// MARK: - Owner notices (§7.3): ordered, persisted until a channel took them

/// One FIFO of notices to the owner on the latest active channel, one send
/// in flight, kept in this profile's data root until delivered (a restart
/// does not lose a refusal notice). Each notice is sent once it is taken.
final class PackNoticeOutbox: @unchecked Sendable {
    static let shared = PackNoticeOutbox()

    struct Item: Codable, Equatable { var id: String; var text: String; var at: Date }

    nonisolated(unsafe) static var fileOverride: URL?
    static var file: URL { fileOverride ?? StoragePaths.dataRoot.appendingPathComponent("pack-notices.json") }

    var sender: (@Sendable (String) async -> Bool)?
    private let lock = NSLock()
    private var sending = false
    private var retryTask: Task<Void, Never>?
    /// Seconds between attempts while no channel takes a notice.
    var retrySeconds: UInt64 = 60

    func load() -> [Item] {
        guard let data = FileManager.default.contents(atPath: Self.file.path) else { return [] }
        return (try? PackNoticeCoding.decoder.decode([Item].self, from: data)) ?? []
    }

    func save(_ items: [Item]) {
        if items.isEmpty { try? FileManager.default.removeItem(at: Self.file); return }
        if let data = try? PackNoticeCoding.encoder.encode(items) { try? PrivateStorage.writeAtomically(data, to: Self.file, mode: 0o600) }
    }

    func enqueue(_ text: String) {
        _ = add(text)
        deliver()
    }

    /// Enqueues `text` and waits until a channel took it, at most `timeout`
    /// seconds (it then stays queued and is delivered later). For a step
    /// that must follow its notice: the macOS app installer downloads only
    /// after its chat line (plan §30.2).
    @discardableResult
    func enqueueAndWait(_ text: String, timeout: TimeInterval) async -> Bool {
        let id = add(text)
        deliver()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            lock.lock()
            let queued = load().contains { $0.id == id }
            lock.unlock()
            if !queued { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func add(_ text: String) -> String {
        let id = RuntimeFS.randomHex(8)
        lock.lock()
        save(load() + [Item(id: id, text: text, at: Date())])
        lock.unlock()
        return id
    }

    /// One delivery pass in a task: oldest first; on the first refusal it
    /// stops and tries again after `retrySeconds`.
    func deliver() {
        lock.lock()
        guard !sending, let sender else { lock.unlock(); return }
        sending = true
        lock.unlock()
        Task { [self] in
            while true {
                // The empty check and the end of the pass are one step, so a
                // notice enqueued meanwhile starts a new pass.
                lock.lock()
                let first = load().first
                if first == nil { sending = false }
                lock.unlock()
                guard let first else { return }
                guard await sender(first.text) else {
                    let wait = retrySeconds
                    lock.lock()
                    sending = false
                    retryTask?.cancel()
                    retryTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                        self?.deliver()
                    }
                    lock.unlock()
                    return
                }
                lock.lock(); save(load().filter { $0.id != first.id }); lock.unlock()
            }
        }
    }
}

private enum PackNoticeCoding {
    static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    static var encoder: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
}
