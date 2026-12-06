import Foundation

// MARK: - Deferred background prefetch of an official macOS app (plan §33.3 item 4)
//
// A document skill's `libreoffice@render` on macOS marks the app pending when
// no valid copy is detected (one entry per app, however many loads ask). A
// pending app starts its background install as soon as the network is
// neither constrained nor expensive, re-read at each request and once a minute
// while anything is pending; it is dropped once a valid app is detected. An
// explicit conversion meanwhile installs on any network through
// `macapp_request`; the prefetch then joins that install (`ensure` joins a
// running one), so either trigger gives one download and one announcement.
// A pending entry is consumed when any install of the app starts or is joined
// (`MacAppInstallOwner.ensure` calls `consume`), so a failed attempt is never
// retried by a later tick; the timer stops when nothing is pending.

final class MacAppPrefetch: @unchecked Sendable {
    static let shared = MacAppPrefetch()

    struct Hooks {
        var valid: (MacAppID) -> Bool
        var constrained: () -> Bool
        /// Starts or joins the install (never waits).
        var start: (MacAppID) -> Void
    }

    private let lock = NSLock()
    private var pending: Set<MacAppID> = []
    private var timerRunning = false
    var hooks: Hooks
    /// Seconds between network re-reads while something is pending.
    var interval: TimeInterval = 60
    /// Selftests drive `tick()` themselves.
    var automaticTimer = true

    init(hooks: Hooks? = nil) {
        self.hooks = hooks ?? Hooks(
            valid: { MacAppDetector.cached($0).selected != nil },
            constrained: { PackNetwork.shared.isConstrained },
            start: { app in Task.detached { _ = await MacAppInstallOwner.shared.ensure(app, reason: "prefetch") } })
    }

    var pendingApps: Set<MacAppID> { lock.lock(); defer { lock.unlock() }; return pending }

    /// A skill load asks for `app` in the background.
    func request(_ app: MacAppID) {
        guard !hooks.valid(app) else { drop(app); return }
        lock.lock()
        pending.insert(app)
        lock.unlock()
        tick()
    }

    /// One pass: drops apps that became valid; starts the pending ones when
    /// the network is cheap (each start removes the entry, `ensure` joins any
    /// running install).
    func tick() {
        let apps = pendingApps
        guard !apps.isEmpty else { return }
        var toStart: [MacAppID] = []
        let cheap = !hooks.constrained()
        for app in apps.sorted(by: { $0.rawValue < $1.rawValue }) {
            if hooks.valid(app) { drop(app); continue }
            if cheap { drop(app); toStart.append(app) }
        }
        for app in toStart { hooks.start(app) }
        scheduleIfPending()
    }

    /// The install owner started or joined an install of `app`: the pending
    /// request is satisfied (also when that attempt later fails; the
    /// conversion path reports failures, §32.5).
    func consume(_ app: MacAppID) { drop(app) }

    private func drop(_ app: MacAppID) {
        lock.lock(); pending.remove(app); lock.unlock()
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
            self.tick()
        }
    }
}
