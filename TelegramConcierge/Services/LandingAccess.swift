import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Whether the landing folder (`LandingZone.root`, ~/Documents/Briglia for
/// the default assistant) can be used, decided away from the main thread.
///
/// macOS guards ~/Documents (see `ProtectedFolders`): the first touch by a
/// program macOS has no answer for waits until the user answers its prompt.
/// So the folder is created and opened by a thread of its own, started at
/// launch and never waited for: the assistant answers at once. A check that
/// has not come back within `ProtectedFolders.bound` seconds reads "waiting";
/// it finishes whenever macOS's answer comes, and that answer is used without
/// a restart. A refused or failed folder is checked again every
/// `retryInterval` seconds.
///
/// The folder's one working use is the assistant's scratch folder for git
/// clones (received and generated files live in the data root). While the
/// folder is not available, that scratch folder is a private one in the data
/// root, and the system prompt names it.
final class LandingAccess: @unchecked Sendable {
    enum State: Equatable, Sendable {
        /// Not started, or the first check has not come back yet (within the bound).
        case checking
        case available
        /// A check has not come back within the bound: macOS is asking.
        case waiting
        /// EPERM: macOS refused.
        case notAllowed
        /// Any other failure, in words.
        case failed(String)
    }

    static let shared = LandingAccess()

    /// Seconds between checks of a folder that was refused or failed
    /// (`BRIGLIA_TEST_LANDING_RETRY_MS` in development builds).
    static var retryInterval: TimeInterval {
        if adaCLIVersion.hasSuffix("-dev"), let raw = ProcessInfo.processInfo.environment["BRIGLIA_TEST_LANDING_RETRY_MS"],
           let ms = Double(raw), ms > 0 {
            return ms / 1000
        }
        return 60
    }

    /// The private scratch folder used while the landing folder is not available.
    static var fallbackScratchReposRoot: URL {
        StoragePaths.dataRoot.appendingPathComponent("scratch", isDirectory: true)
            .appendingPathComponent("repos", isDirectory: true)
    }

    private let lock = NSLock()
    private var state: State = .checking
    private var started = false
    private var checkRunning = false
    private var checkNumber = 0

    var current: State {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    /// The scratch folder for git clones that the system prompt names: the
    /// landing folder's while it is, or may still turn out, usable.
    var scratchReposRoot: URL {
        switch current {
        case .checking, .available: return LandingZone.scratchReposRoot
        case .waiting, .notAllowed, .failed: return Self.fallbackScratchReposRoot
        }
    }

    /// The scratch folder the disk-pressure check may walk now; nil while the
    /// first check has not come back (walking the landing folder then could
    /// be held by macOS).
    var measurableScratchRoot: URL? {
        switch current {
        case .checking: return nil
        case .available: return LandingZone.scratchReposRoot
        case .waiting, .notAllowed, .failed: return Self.fallbackScratchReposRoot
        }
    }

    /// host_status's `landing` (the Mac app reads it): available, waiting,
    /// not_allowed, or not_known (not back yet, or another failure).
    var hostValue: String {
        switch current {
        case .available: return "available"
        case .waiting: return "waiting"
        case .notAllowed: return "not_allowed"
        case .checking, .failed: return "not_known"
        }
    }

    /// host_status's `landing_reason`: the failure in words, else nil.
    var failureReason: String? {
        if case .failed(let reason) = current { return reason }
        return nil
    }

    /// Starts the first check. Returns at once; idempotent.
    func start() {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        if first { check() }
    }

    /// One check at a time: a check macOS is holding is the retry itself.
    private func check() {
        lock.lock()
        guard !checkRunning else { lock.unlock(); return }
        checkRunning = true
        checkNumber += 1
        let number = checkNumber
        lock.unlock()
        let thread = Thread { [self] in
            let outcome = Self.probe(quiet: number > 1)
            self.finish(number, outcome)
        }
        thread.name = "briglia.landing-check"
        thread.start()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ProtectedFolders.bound) { [self] in
            self.boundPassed(number)
        }
    }

    private func boundPassed(_ number: Int) {
        lock.lock()
        guard checkRunning, checkNumber == number, state != .waiting else { lock.unlock(); return }
        let previous = state
        state = .waiting
        lock.unlock()
        changed(from: previous, to: .waiting)
    }

    private func finish(_ number: Int, _ outcome: State) {
        lock.lock()
        checkRunning = false
        let previous = state
        state = outcome
        lock.unlock()
        if outcome != previous { changed(from: previous, to: outcome) }
        if outcome != .available {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.retryInterval) { [self] in self.check() }
        }
    }

    /// Creates the landing folder and its subfolders when missing (the
    /// release's bootstrap), then opens it. Runs on the check's own thread.
    /// `quiet`: a retry, whose failure was printed already.
    static func probe(quiet: Bool = false) -> State {
        if let error = LandingZone.bootstrap(reportFailure: !quiet) { return classify(error) }
        let fd = open(LandingZone.root.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { return classify(code: errno) }
        close(fd)
        return .available
    }

    static func classify(code: Int32) -> State {
        code == EPERM ? .notAllowed : .failed(String(cString: strerror(code)))
    }

    static func classify(_ error: Error) -> State {
        if let posix = error as? POSIXError { return classify(code: posix.code.rawValue) }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return classify(code: Int32(ns.code)) }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return classify(code: Int32(underlying.code))
        }
        return .failed(ns.localizedDescription)
    }

    /// The log line of a change (none for the ordinary first check that
    /// finds the folder usable), and the fallback folder while needed.
    private func changed(from previous: State, to now: State) {
        let folder = Self.display(LandingZone.root.path)
        let fallback = Self.display(Self.fallbackScratchReposRoot.path)
        switch now {
        case .checking:
            return
        case .available:
            if previous != .checking { print("[LandingZone] \(folder) is available now; scratch work goes there again.") }
            return
        case .waiting:
            print("[LandingZone] \(folder) is not available yet: macOS is waiting for an answer to its prompt. Scratch work goes to \(fallback) until it is.")
        case .notAllowed:
            print("[LandingZone] macOS did not allow Briglia to use \(folder). Scratch work goes to \(fallback); Briglia checks again every \(Int(Self.retryInterval)) s.")
        case .failed(let reason):
            print("[LandingZone] \(folder) can't be used (\(reason)). Scratch work goes to \(fallback); Briglia checks again every \(Int(Self.retryInterval)) s.")
        }
        do {
            try PrivateStorage.ensureDirectory(Self.fallbackScratchReposRoot)
        } catch {
            print("[LandingZone] could not create \(fallback): \(error)")
        }
    }

    /// The /status line while the folder is not available; none otherwise.
    func statusLines() -> [String] {
        let folder = Self.display(LandingZone.root.path)
        let fallback = Self.display(Self.fallbackScratchReposRoot.path)
        switch current {
        case .checking, .available:
            return []
        case .waiting:
            return ["📁 \(folder): macOS is still asking whether Briglia may use it (answer its prompt on this computer). Scratch work goes to \(fallback) meanwhile."]
        case .notAllowed:
            return ["📁 macOS did not allow Briglia to use \(folder). Scratch work goes to \(fallback). To allow it: System Settings › Privacy & Security › Files and Folders."]
        case .failed(let reason):
            return ["📁 \(folder) can't be used (\(reason)). Scratch work goes to \(fallback)."]
        }
    }

    /// Doctor's line from the running owner's `host_status` reply; nil when
    /// the folder is available, or the owner did not say.
    static func doctorLine(hostStatus reply: [String: Any]) -> String? {
        let folder = Self.display(LandingZone.root.path)
        let fallback = Self.display(fallbackScratchReposRoot.path)
        switch reply["landing"] as? String {
        case "waiting":
            return "\(folder): macOS is still asking whether Briglia may use it — answer its prompt on this computer (scratch work goes to \(fallback) meanwhile)"
        case "not_allowed":
            return "macOS did not allow Briglia to use \(folder) — System Settings › Privacy & Security › Files and Folders (scratch work goes to \(fallback))"
        case "not_known":
            guard let reason = reply["landing_reason"] as? String else { return nil }
            return "\(folder) can't be used (\(reason)) — scratch work goes to \(fallback)"
        default:
            return nil
        }
    }

    /// A path with the home folder shown as `~`.
    static func display(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: - Tests

    /// Selftests only: a state set by hand, without a check.
    func setForTesting(_ new: State) {
        lock.lock()
        state = new
        lock.unlock()
    }
}
