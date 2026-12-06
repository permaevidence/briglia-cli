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
// announcement. Pending requests are dropped when a valid app appears; the
// timer stops when nothing is pending.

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

    /// A skill load asks for `app` in the background.
    func request(_ app: MacAppID) async {
        guard !hooks.valid(app) else { drop(app); return }
        guard let stamp = await hooks.stamp(app) else { drop(app); return }   // an install runs: it serves this
        lock.lock()
        if pending[app] == nil { pending[app] = stamp }
        lock.unlock()
        await tick()
    }

    /// One pass: drops apps that became valid or had an attempt since their
    /// request; on a cheap network asks the owner to start the rest.
    func tick() async {
        let snapshot: [MacAppID: Int] = { lock.lock(); defer { lock.unlock() }; return pending }()
        guard !snapshot.isEmpty else { return }
        let cheap = !hooks.constrained()
        for (app, stamp) in snapshot.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if hooks.valid(app) { drop(app); continue }
            if cheap {
                drop(app)
                _ = await hooks.startIfNoAttempt(app, stamp)
            } else if await hooks.stamp(app) != stamp {
                drop(app)                       // an attempt began (or runs) since: consumed
            }
        }
        scheduleIfPending()
    }

    private func drop(_ app: MacAppID) {
        lock.lock(); pending[app] = nil; lock.unlock()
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
