import Foundation

// MARK: - Deferred background prefetch of an official macOS app (plan §33.3 item 4)
//
// A document skill's `libreoffice@render` on macOS asks for the app in the
// background when no valid copy is detected. The request records the install
// owner's attempt stamp (`MacAppInstallOwner.prefetchStamp`): none while an
// install already runs (that install serves the request), else the number of
// attempts so far. A pending request starts an install only when the network
// is neither constrained nor expensive (re-read at each request and once a
// minute while anything is pending), and only if no attempt began since its
// stamp: the check and the start are one step of the owner actor
// (`ensureIfNoAttempt`). So an explicit conversion that started meanwhile,
// whatever its outcome, consumes the request; a failed attempt is never
// retried by the prefetch; either trigger gives one attempt and one
// announcement. A newer load keeps the newest stamp (a load after a failed
// attempt asks for a fresh one); a pass removes an entry only if it still
// holds the stamp that pass processed. A skill load records its stamp before
// it returns (`registerFromLoad`); the network check and any start run
// detached. Pending requests are dropped when a valid app appears; the timer
// stops when nothing is pending.

final class MacAppPrefetch: @unchecked Sendable {
    static let shared = MacAppPrefetch()

    struct Hooks: Sendable {
        var valid: @Sendable (MacAppID) -> Bool
        var constrained: @Sendable () -> Bool
        /// nil while an install of the app runs, else its attempt count.
        var stamp: @Sendable (MacAppID) async -> Int?
        /// Starts an install only if no attempt began since the stamp.
        var startIfNoAttempt: @Sendable (MacAppID, Int) async -> Bool
    }

    private let lock = NSLock()
    private var pending: [MacAppID: Int] = [:]
    private var timerRunning = false
    let hooks: Hooks
    /// Seconds between network re-reads while something is pending.
    var interval: TimeInterval = 60
    /// Selftests drive `tick()` themselves.
    var automaticTimer = true

    init(hooks: Hooks? = nil) {
        self.hooks = hooks ?? Hooks(
            valid: { MacAppDetector.cached($0).selected != nil },
            constrained: { PackNetwork.shared.isConstrained },
            stamp: { await MacAppInstallOwner.shared.prefetchStamp($0) },
            startIfNoAttempt: { app, stamp in
                // The install itself is awaited by the detached task only.
                await MacAppInstallOwner.shared.ensureIfNoAttempt(since: stamp, app)
            })
    }

    var pendingApps: Set<MacAppID> { lock.lock(); defer { lock.unlock() }; return Set(pending.keys) }

    /// Records the request (the newest stamp wins).
    func register(_ app: MacAppID) async {
        // A valid app, or an install already running (it serves this load):
        // nothing to record, and nothing else's entry is touched (a pass
        // removes entries only by the stamp it processed).
        guard !hooks.valid(app), let stamp = await hooks.stamp(app) else { return }
        record(app, stamp)
    }

    private func record(_ app: MacAppID, _ stamp: Int) {
        lock.lock(); pending[app] = max(pending[app] ?? stamp, stamp); lock.unlock()
    }

    /// A skill load asks for `app` in the background: registered before the
    /// load returns, the pass itself detached.
    func registerFromLoad(_ app: MacAppID) async {
        await register(app)
        Task.detached { await self.tick() }
    }

    /// Register and run one pass (selftests).
    func request(_ app: MacAppID) async {
        await register(app)
        await tick()
    }

    /// One pass: drops apps that became valid or had an attempt since their
    /// request; on a cheap network asks the owner to start the rest.
    func tick() async {
        let snapshot: [MacAppID: Int] = { lock.lock(); defer { lock.unlock() }; return pending }()
        guard !snapshot.isEmpty else { return }
        let cheap = !hooks.constrained()
        for (app, stamp) in snapshot.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if hooks.valid(app) { drop(app, ifStamp: stamp); continue }
            if cheap {
                drop(app, ifStamp: stamp)
                _ = await hooks.startIfNoAttempt(app, stamp)
            } else if await hooks.stamp(app) != stamp {
                drop(app, ifStamp: stamp)       // an attempt began (or runs) since: consumed
            }
        }
        scheduleIfPending()
    }

    /// Removes the entry only if it still holds `stamp` (a newer load's entry stays).
    private func drop(_ app: MacAppID, ifStamp stamp: Int) {
        lock.lock(); if pending[app] == stamp { pending[app] = nil }; lock.unlock()
    }

    private func scheduleIfPending() {
        lock.lock()
        guard automaticTimer, !pending.isEmpty, !timerRunning else { lock.unlock(); return }
        timerRunning = true
        let wait = interval
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.timerRunning = false; self.lock.unlock()
            Task.detached { await self.tick() }
        }
    }
}
