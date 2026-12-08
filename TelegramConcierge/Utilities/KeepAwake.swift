import Foundation
#if os(macOS)
import IOKit.pwr_mgt
#endif

/// Process-held keep-awake (macOS). A Mac sleeps by default; system sleep is
/// the ONE thing that stops a terminal-run `briglia` (App Nap never applies
/// to a terminal process, and display sleep is harmless). The chat, the
/// daemon and `briglia quicksetup` hold an idle-sleep assertion for their
/// lifetime — what `caffeinate -i` does — so no Energy Settings step is
/// needed. A closed lid or a manual sleep still sleeps the machine; the
/// wizard, doctor and the quick-setup page say so.
///
/// Linux: nothing to hold. Base Linux never auto-suspends by itself; the
/// evidence rule in `PermissionsService.autoSuspendVerdict()` covers the
/// desktop power managers (owner decision 2026-09-04: no inhibitor).
enum KeepAwake {
    /// The assertion name macOS shows in `pmset -g assertions`.
    static let defaultReason = "Briglia is running"

    nonisolated(unsafe) private static var activity: NSObjectProtocol?
    private static let lock = NSLock()

    /// Hold the idle-system-sleep assertion until `release()` or process exit.
    /// Idempotent.
    static func holdForProcessLifetime(reason: String = defaultReason) {
        #if os(macOS)
        lock.lock(); defer { lock.unlock() }
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated], reason: reason)
        #endif
    }

    /// Whether this process currently holds the assertion.
    static var isHeld: Bool {
        lock.lock(); defer { lock.unlock() }
        return activity != nil
    }

    /// Release the assertion (tests, and the quick-setup "don't start the
    /// chat" path is fine to leave it — process exit releases it anyway).
    static func release() {
        #if os(macOS)
        lock.lock(); defer { lock.unlock() }
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        #endif
    }

    // MARK: Following the saved choice (host contract, "keep this Mac awake")

    /// What the saved value means: on unless it says "false".
    static func choice(fromStored raw: String?) -> Bool { raw != "false" }

    /// The saved choice as the file has it now (never a settings capture's
    /// overlay). On when absent.
    static func savedChoice() -> Bool {
        if let reader = savedChoiceForTesting { return reader() }
        return choice(fromStored: KeychainHelper.loadIgnoringCapture(key: KeychainHelper.keepAwakeEnabledKey))
    }

    /// Selftests only: the saved choice, instead of the store.
    nonisolated(unsafe) static var savedChoiceForTesting: (() -> Bool)?
    /// Selftests only: the timer's period (5 s).
    nonisolated(unsafe) static var followIntervalSeconds: Double = 5

    private static let followQueue = DispatchQueue(label: "com.permaevidence.briglia.keep-awake")
    nonisolated(unsafe) private static var followTimer: DispatchSourceTimer?
    nonisolated(unsafe) private static var followReason = defaultReason

    /// Whether this process follows the saved choice.
    static var isFollowing: Bool { lock.lock(); defer { lock.unlock() }; return followTimer != nil }

    /// Take the request if `wanted` and this process does not hold it;
    /// release it if not wanted and it does. Safe to call any number of
    /// times.
    static func reconcile(_ wanted: Bool, reason: String = defaultReason) {
        if wanted { holdForProcessLifetime(reason: reason) } else { release() }
    }

    /// Hold the keep-awake request exactly while the saved choice is on:
    /// reconciled now, then by a timer of this helper's own (it does not
    /// depend on the caller's loop, so a setup that waits at a prompt and a
    /// menu page left open both follow a switch that was turned off), and at
    /// once when the choice is saved by this process. A process that already
    /// follows keeps its one timer and its one request.
    static func follow(reason: String = defaultReason) {
        lock.lock()
        let already = followTimer != nil
        if !already {
            followReason = reason
            let timer = DispatchSource.makeTimerSource(queue: followQueue)
            timer.schedule(deadline: .now() + followIntervalSeconds, repeating: followIntervalSeconds)
            timer.setEventHandler {
                guard isFollowing else { return }
                reconcile(savedChoice(), reason: followReason)
            }
            followTimer = timer
            timer.resume()
        }
        let reason = followReason
        lock.unlock()
        reconcile(savedChoice(), reason: reason)
    }

    /// Stop following and release (the offline menu, once the Briglia that
    /// started answers: that one holds from then on).
    static func stopFollowing() {
        lock.lock()
        let timer = followTimer
        followTimer = nil
        lock.unlock()
        timer?.cancel()
        // After a handler that was already running (it may still take the
        // request): the release is the queue's last word.
        followQueue.sync { release() }
    }

    /// The choice was just saved by this process (the store's write hook):
    /// reconciled at once, off the caller's locks.
    static func settingChanged(toStored raw: String?) {
        guard isFollowing else { return }
        let wanted = choice(fromStored: raw)
        followQueue.async {
            guard isFollowing else { return }
            reconcile(wanted, reason: followReason)
        }
    }

    // MARK: The read-back

    enum Confirmation: String { case yes, no, unknown }

    /// Selftests only: the system's answer for this PID (nil: the query
    /// failed), instead of asking.
    nonisolated(unsafe) static var ownAssertionsForTesting: (() -> [[String: Any]]?)?

    /// The system's power requests of THIS process: nil when the system
    /// could not be asked.
    static func ownAssertions() -> [[String: Any]]? {
        if let fake = ownAssertionsForTesting { return fake() }
        return assertions(ofPid: getpid())
    }

    /// The system's power requests of one process: nil when the system
    /// could not be asked.
    static func assertions(ofPid wanted: Int32) -> [[String: Any]]? {
        #if os(macOS)
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess else { return nil }
        // No process holds any request: the call succeeds with nothing.
        guard let table = unmanaged?.takeRetainedValue() as NSDictionary? else { return [] }
        var mine: [[String: Any]] = []
        for (key, value) in table {
            guard let pid = (key as? NSNumber)?.int32Value, pid == wanted, let list = value as? [[String: Any]] else { continue }
            mine += list
        }
        return mine
        #else
        return nil
        #endif
    }

    /// Does the system list an idle-sleep request of this process with this
    /// name, in one record? `no` only when the system was asked and it is
    /// not there; a failed query is `unknown`, never "not held".
    static func confirmation(reason: String? = nil) -> Confirmation {
        guard let records = ownAssertions() else { return .unknown }
        let name = reason ?? { lock.lock(); defer { lock.unlock() }; return followReason }()
        return listed(records, reason: name) ? .yes : .no
    }

    /// One record with both the idle-sleep type and this name.
    static func listed(_ records: [[String: Any]], reason: String = defaultReason) -> Bool {
        records.contains { record in
            (record["AssertType"] as? String) == "PreventUserIdleSystemSleep" && (record["AssertName"] as? String) == reason
        }
    }

    /// `host_status.keep_awake`, computed by the process about itself.
    /// `wanted` is the saved choice as `settings` shows it: settings that
    /// cannot be read give `not_known`, never the default.
    static func statusBlock(settings: HostStored<[String: String]> = HostStoredState.settings()) -> [String: Any] {
        let wanted: Any
        if let reader = savedChoiceForTesting {
            wanted = reader()
        } else if let store = settings.value {
            wanted = choice(fromStored: store[KeychainHelper.keepAwakeEnabledKey])
        } else {
            wanted = HostStoredState.notKnown
        }
        return ["wanted": wanted, "held": isHeld, "confirmed": confirmation().rawValue]
    }

    /// Evidence for the quick-setup keep-awake row and doctor: is an
    /// assertion with our reason listed by `pmset -g assertions` right now?
    /// nil on Linux (not applicable).
    static func assertionListedBySystem(reason: String = defaultReason) -> Bool? {
        #if os(macOS)
        guard let r = QuickSetupEvidence.quietRun("/usr/bin/pmset", ["-g", "assertions"], timeoutSeconds: 10), r.status == 0 else { return false }
        return r.stdout.contains("PreventUserIdleSystemSleep") && r.stdout.contains(reason)
        #else
        return nil
        #endif
    }
}
