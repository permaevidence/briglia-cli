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
/// root, and the system prompt names it, once it is established as a real
/// folder of this user (`preparedFallback`): a leftover link there could
/// point at real work, which the disk check would then offer for deletion.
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

    /// `scratch` and `scratch/repos` under the data root are each a real
    /// directory of this user: no link (`lstat`), the right owner, no group
    /// or other bits. Nothing is made or changed.
    static func isPrivateFallback() -> Bool {
        var path = StoragePaths.dataRoot
        for name in ["scratch", "repos"] {
            path = path.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0 else { return false }
        }
        return true
    }

    /// The fallback scratch folder, made when missing (0700) and checked by
    /// `isPrivateFallback`; group and other bits are taken off. nil when it
    /// cannot be established: then no clone folder of Briglia's is named and
    /// nothing is walked for cleanup.
    static func preparedFallback() -> URL? {
        var path = StoragePaths.dataRoot
        for name in ["scratch", "repos"] {
            path = path.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            if lstat(path.path, &info) != 0 {
                guard errno == ENOENT, (try? PrivateStorage.ensureDirectory(path)) != nil, lstat(path.path, &info) == 0 else { return nil }
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return nil }
            if info.st_mode & 0o077 != 0, chmod(path.path, info.st_mode & 0o7700) != 0 { return nil }
        }
        return isPrivateFallback() ? path : nil
    }

    private let lock = NSLock()
    private var state: State = .checking
    private var started = false
    private var checkRunning = false
    private var checkNumber = 0
    /// Set once the fallback was established for a state that needs it.
    private var fallbackReady = false
    /// The reports of changes, in order.
    private let reports = DispatchQueue(label: "briglia.landing-reports")
    /// A retry of the fallback's preparation is scheduled (read and written
    /// on `reports` only).
    private var preparationRetryPending = false

    var current: State {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    private var snapshot: (state: State, fallbackReady: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (state, fallbackReady)
    }

    /// The scratch folder for git clones that the system prompt names: the
    /// landing folder's while it is, or may still turn out, usable, and while
    /// no private fallback is established (as the release named it).
    var scratchReposRoot: URL {
        let now = snapshot
        switch now.state {
        case .checking, .available: return LandingZone.scratchReposRoot
        case .waiting, .notAllowed, .failed:
            return now.fallbackReady && Self.isPrivateFallback() ? Self.fallbackScratchReposRoot : LandingZone.scratchReposRoot
        }
    }

    /// The scratch folder the disk-pressure check may walk now; nil while the
    /// first check has not come back (walking the landing folder then could
    /// be held by macOS), and while the fallback is not a private folder.
    var measurableScratchRoot: URL? {
        let now = snapshot
        switch now.state {
        case .checking: return nil
        case .available: return LandingZone.scratchReposRoot
        case .waiting, .notAllowed, .failed:
            return now.fallbackReady && Self.isPrivateFallback() ? Self.fallbackScratchReposRoot : nil
        }
    }

    /// host_status's `landing` (the Mac app reads it): available, waiting,
    /// not_allowed, or not_known (not back yet, or another failure); and
    /// `landing_reason`, the other failure in words, else nil. One reading.
    var hostReply: (value: String, reason: String?) {
        switch current {
        case .available: return ("available", nil)
        case .waiting: return ("waiting", nil)
        case .notAllowed: return ("not_allowed", nil)
        case .checking: return ("not_known", nil)
        case .failed(let reason): return ("not_known", reason)
        }
    }

    var hostValue: String { hostReply.value }

    var failureReason: String? { hostReply.reason }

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
        report(from: previous, to: .waiting)
    }

    private func finish(_ number: Int, _ outcome: State) {
        lock.lock()
        checkRunning = false
        let previous = state
        state = outcome
        lock.unlock()
        if outcome != previous { report(from: previous, to: outcome) }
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

    /// One change, reported in order: the fallback established when a state
    /// needs it, and the log line (none for the ordinary first check that
    /// finds the folder usable). A change already overtaken by a newer one
    /// reports nothing: the newer one reports itself.
    private func report(from previous: State, to now: State) {
        reports.async { [self] in
            guard current == now else { return }
            let folder = Self.display(LandingZone.root.path)
            if now == .available {
                if previous != .checking { print("[LandingZone] \(folder) is available now; scratch work goes there again.") }
                return
            }
            let ready = Self.preparedFallback() != nil
            lock.lock(); fallbackReady = ready; lock.unlock()
            if !ready { retryPreparation() }
            let scratch = ready ? "Scratch work goes to \(Self.display(Self.fallbackScratchReposRoot.path))"
                                : "\(Self.display(Self.fallbackScratchReposRoot.path)) is not a private folder of Briglia's either, so scratch work has no folder of its own"
            switch now {
            case .checking, .available:
                return
            case .waiting:
                print("[LandingZone] \(folder) is not available yet: macOS is waiting for an answer to its prompt. \(scratch) until it is.")
            case .notAllowed:
                print("[LandingZone] macOS did not allow Briglia to use \(folder). \(scratch); Briglia checks again every \(Int(Self.retryInterval)) s.")
            case .failed(let reason):
                print("[LandingZone] \(folder) can't be used (\(reason)). \(scratch); Briglia checks again every \(Int(Self.retryInterval)) s.")
            }
        }
    }

    /// A fallback that could not be established is tried again every
    /// `retryInterval` seconds while a state needs it, whether or not the
    /// landing state changes meanwhile (a folder repaired by hand is taken).
    private func retryPreparation() {
        guard !preparationRetryPending else { return }
        preparationRetryPending = true
        reports.asyncAfter(deadline: .now() + Self.retryInterval) { [self] in
            preparationRetryPending = false
            let now = snapshot
            guard now.state != .available, now.state != .checking, !now.fallbackReady else { return }
            guard Self.preparedFallback() != nil else { return retryPreparation() }
            lock.lock(); fallbackReady = true; lock.unlock()
            print("[LandingZone] Scratch work goes to \(Self.display(Self.fallbackScratchReposRoot.path)) now.")
        }
    }

    /// Where scratch work goes while the folder is not available, in words.
    static func scratchWords(ready: Bool) -> String {
        ready ? "Scratch work goes to \(display(fallbackScratchReposRoot.path))"
              : "No scratch folder of Briglia's is usable (\(display(fallbackScratchReposRoot.path)) is not a private folder of Briglia's)"
    }

    /// The /status line while the folder is not available; none otherwise.
    func statusLines() -> [String] {
        let folder = Self.display(LandingZone.root.path)
        let now = snapshot
        let scratch = Self.scratchWords(ready: now.fallbackReady && Self.isPrivateFallback())
        switch now.state {
        case .checking, .available:
            return []
        case .waiting:
            return ["📁 \(folder): macOS is still asking whether Briglia may use it (answer its prompt on this computer). \(scratch) meanwhile."]
        case .notAllowed:
            return ["📁 macOS did not allow Briglia to use \(folder). \(scratch). To allow it: System Settings › Privacy & Security › Files and Folders."]
        case .failed(let reason):
            return ["📁 \(folder) can't be used (\(reason)). \(scratch)."]
        }
    }

    /// Doctor's line from the running owner's `host_status` reply; nil when
    /// the folder is available, or the owner did not say. The fallback is
    /// looked at (`lstat`, nothing made), never the landing folder.
    static func doctorLine(hostStatus reply: [String: Any]) -> String? {
        let folder = Self.display(LandingZone.root.path)
        let scratch = scratchWords(ready: isPrivateFallback())
        switch reply["landing"] as? String {
        case "waiting":
            return "\(folder): macOS is still asking whether Briglia may use it — answer its prompt on this computer (\(scratch) meanwhile)"
        case "not_allowed":
            return "macOS did not allow Briglia to use \(folder) — System Settings › Privacy & Security › Files and Folders (\(scratch))"
        case "not_known":
            guard let reason = reply["landing_reason"] as? String else { return nil }
            return "\(folder) can't be used (\(reason)) — \(scratch)"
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

    /// Selftests only: a state set by hand, without a check (and whether
    /// the fallback counts as established).
    func setForTesting(_ new: State, fallbackReady ready: Bool = true) {
        lock.lock()
        state = new
        fallbackReady = ready
        lock.unlock()
    }
}
